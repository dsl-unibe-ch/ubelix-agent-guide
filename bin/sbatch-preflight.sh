#!/usr/bin/env bash
# sbatch-preflight.sh — validate a Slurm job script against live UBELIX state before submit.
#
# Every check here corresponds to a mistake that has actually shipped on this cluster.
# Run it and fix the ✗ lines; sbatch will reject them anyway, but slower and with worse
# messages, and some of them (wrong --mem, missing log dir) do not fail until the job dies.
#
#   sbatch-preflight.sh myjob.sh
#   sbatch-preflight.sh myjob.sh -- --partition=gpu --time=02:00:00   # CLI overrides win
#
# Exit 0 = clean or warnings only.  Exit 1 = at least one hard failure.
#
set -uo pipefail

# Resolve through symlinks so this works when installed into ~/.local/bin.
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
    _t=$(readlink "$SELF")
    case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname -- "$SELF")/$_t" ;; esac
done
HERE=$(cd -- "$(dirname -- "$SELF")" && pwd)
# shellcheck source=_ubelix_lib.sh
. "$HERE/_ubelix_lib.sh"

usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

SCRIPT=""
declare -a OVERRIDES=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --) shift; OVERRIDES=("$@"); break ;;
        -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *)  if [ -n "$SCRIPT" ]; then echo "only one script, please" >&2; exit 2; fi
            SCRIPT="$1" ;;
    esac
    shift
done

[ -n "$SCRIPT" ] || { usage >&2; exit 2; }
[ -r "$SCRIPT" ] || { echo "cannot read: $SCRIPT" >&2; exit 2; }
have sinfo   || { echo "no Slurm client here — run this on UBELIX." >&2; exit 2; }

# ------------------------------------------------------------------- reporting

FAILS=0; WARNS=0
fail() { printf '%s✗%s %-11s %s\n' "$C_RED" "$C_OFF" "FAIL" "$1"; FAILS=$((FAILS+1))
         [ $# -gt 1 ] && printf '              %s→ %s%s\n' "$C_DIM" "$2" "$C_OFF"; return 0; }
warn() { printf '%s!%s %-11s %s\n' "$C_YEL" "$C_OFF" "WARN" "$1"; WARNS=$((WARNS+1))
         [ $# -gt 1 ] && printf '              %s→ %s%s\n' "$C_DIM" "$2" "$C_OFF"; return 0; }
ok()   { [ -n "${VERBOSE:-}" ] && printf '%s✓%s %-11s %s\n' "$C_GRN" "$C_OFF" "ok" "$1"; return 0; }

# ---------------------------------------------------------- directive parsing

# Emits "key<TAB>value" for every #SBATCH option, long-form key, in file order.
parse_directives() {
    awk '
        function emit(k, v) { sub(/^--?/, "", k); print k "\t" v }
        function longify(k) {
            if (k == "p") return "partition";  if (k == "t") return "time"
            if (k == "A") return "account";    if (k == "c") return "cpus-per-task"
            if (k == "n") return "ntasks";     if (k == "N") return "nodes"
            if (k == "o") return "output";     if (k == "e") return "error"
            if (k == "J") return "job-name";   if (k == "a") return "array"
            if (k == "q") return "qos";        if (k == "G") return "gpus"
            if (k == "w") return "nodelist";   if (k == "d") return "dependency"
            return k
        }
        /^[[:space:]]*#SBATCH([[:space:]]|$)/ {
            sub(/^[[:space:]]*#SBATCH[[:space:]]*/, "")
            n = split($0, tok, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                t = tok[i]
                if (t == "") continue
                if (t ~ /^--[^=]+=/) {                     # --key=value
                    k = t; sub(/=.*/, "", k); v = t; sub(/^[^=]*=/, "", v)
                    emit(longify(substr(k, 3)), v)
                } else if (t ~ /^--/) {                    # --key [value]
                    k = substr(t, 3)
                    if (i < n && tok[i+1] !~ /^-/) { emit(longify(k), tok[++i]) }
                    else emit(longify(k), "true")
                } else if (t ~ /^-[^-]/) {                 # -k value  or  -kvalue
                    k = substr(t, 2, 1); rest = substr(t, 3)
                    if (rest != "") emit(longify(k), rest)
                    else if (i < n && tok[i+1] !~ /^-/) emit(longify(k), tok[++i])
                    else emit(longify(k), "true")
                }
            }
            next
        }
        /^[[:space:]]*#/  { next }     # shebang and comments
        /^[[:space:]]*$/  { next }
        { exit }                       # first real command ends the directive block
    ' "$1"
}

declare -A D=()
while IFS=$'\t' read -r k v; do [ -n "$k" ] && D["$k"]="$v"; done < <(parse_directives "$SCRIPT")

# CLI overrides parsed the same way, and they win (that is how sbatch behaves).
if [ ${#OVERRIDES[@]} -gt 0 ]; then
    ov=$(printf '#SBATCH %s\n' "${OVERRIDES[*]}")
    while IFS=$'\t' read -r k v; do [ -n "$k" ] && D["$k"]="$v"; done \
        < <(printf '%s\n' "$ov" | parse_directives /dev/stdin)
fi

g() { printf '%s' "${D[$1]:-}"; }

# Nearest known name, for typo suggestions.
nearest() {
    local target="$1"; shift
    printf '%s\n' "$@" | awk -v t="$target" '
        function lev(a, b,   la, lb, i, j, cost, m, prev, cur) {
            la = length(a); lb = length(b)
            for (j = 0; j <= lb; j++) prev[j] = j
            for (i = 1; i <= la; i++) {
                cur[0] = i
                for (j = 1; j <= lb; j++) {
                    cost = (substr(a, i, 1) == substr(b, j, 1)) ? 0 : 1
                    m = prev[j] + 1
                    if (cur[j-1] + 1 < m)      m = cur[j-1] + 1
                    if (prev[j-1] + cost < m)  m = prev[j-1] + cost
                    cur[j] = m
                }
                for (j = 0; j <= lb; j++) prev[j] = cur[j]
            }
            return prev[lb]
        }
        { d = lev(tolower(t), tolower($0)); if (best == "" || d < bd) { bd = d; best = $0 } }
        END { if (bd <= 3) print best }'
}

printf '%spreflight%s %s\n' "$C_BLD" "$C_OFF" "$SCRIPT"

# ------------------------------------------------------------------ 0. syntax

case "$(head -n1 "$SCRIPT")" in
    '#!'*sh*) if bash -n "$SCRIPT" 2>/dev/null; then ok "shell syntax"
              else fail "shell syntax error" "$(bash -n "$SCRIPT" 2>&1 | head -n1)"; fi ;;
    '#!'*)    ok "non-shell interpreter, syntax check skipped" ;;
    *)        warn "no shebang" "add #!/bin/bash — Slurm falls back to your login shell" ;;
esac

# --------------------------------------------------------------- 1. partition

PART=$(g partition)
if [ -z "$PART" ]; then
    PART=$(part_lines | sed -n 's/.*PartitionName=\([^ ]*\).*Default=YES.*/\1/p' | head -n1)
    PART=${PART:-epyc2}
    warn "no --partition, defaulting to '$PART'" "state it explicitly"
fi
if partition_exists "$PART"; then
    ok "partition $PART exists"
else
    # shellcheck disable=SC2046
    fail "partition '$PART' does not exist" \
         "$(s=$(nearest "$PART" $(all_partitions)); [ -n "$s" ] && echo "did you mean '$s'?" \
            || echo "see: sinfo -o '%P'")"
    PART=""
fi

# --------------------------------------------------------------------- 2. qos

QOS=$(g qos)
ACCT=$(g account)

if [ -z "$QOS" ]; then
    warn "no --qos" "Slurm picks your account default; state it so the caps are predictable"
elif ! qos_exists "$QOS"; then
    # shellcheck disable=SC2046
    fail "qos '$QOS' does not exist" \
         "$(s=$(nearest "$QOS" $(user_qos)); [ -n "$s" ] && echo "did you mean '$s'?" || echo "run: sqos")"
    QOS=""
else
    ok "qos $QOS exists"
    if [ -n "$PART" ]; then
        allow=$(part_field "$PART" AllowQos)
        if [ "$allow" = "ALL" ] || printf '%s\n' "$allow" | tr ',' '\n' | grep -qx "$QOS"; then
            ok "qos $QOS allowed on $PART"
        else
            fail "qos '$QOS' is not allowed on partition '$PART'" "allowed there: $allow"
        fi
    fi
    if user_qos | grep -qx "$QOS"; then
        ok "you hold qos $QOS"
    else
        fail "your accounts do not grant qos '$QOS'" "you have: $(user_qos | tr '\n' ' ')"
    fi
fi

# ----------------------------------------------------------------- 3. account

if [ -n "$ACCT" ]; then
    if user_accounts | grep -qx "$ACCT"; then
        ok "account $ACCT"
        if [ -n "$QOS" ] && ! accounts_for_qos "$QOS" | grep -qx "$ACCT"; then
            fail "account '$ACCT' does not grant qos '$QOS'" \
                 "grants it: $(accounts_for_qos "$QOS" | tr '\n' ' ')"
        fi
    else
        fail "account '$ACCT' is not one of yours" "you have: $(user_accounts | tr '\n' ' ')"
    fi
    if [ "$ACCT" = paygo ] && [ -z "$(g wckey)" ]; then
        fail "--account=paygo requires --wckey=<PROJECT>" "billing cannot be attributed without it"
    fi
else
    warn "no --account" "state it; the default decides whether the job is free or billed"
fi

# -------------------------------------------------------------------- 4. time

TIME=$(g time)
if [ -z "$TIME" ]; then
    fail "no --time" "Slurm defaults to the partition DefaultTime (1h) and kills the job there"
else
    ts=$(slurm_time_secs "$TIME")
    if [ "$ts" -eq 0 ]; then
        fail "--time=$TIME parses as zero" "use HH:MM:SS or D-HH:MM:SS"
    else
        lim=-1; src=""
        if [ -n "$PART" ]; then
            pl=$(slurm_time_secs "$(part_field "$PART" MaxTime)")
            [ "$pl" -ge 0 ] && { lim=$pl; src="partition $PART"; }
        fi
        if [ -n "$QOS" ]; then
            ql=$(slurm_time_secs "$(qos_field "$QOS" 2)")
            if [ "$ql" -ge 0 ] && { [ "$lim" -lt 0 ] || [ "$ql" -lt "$lim" ]; }; then
                lim=$ql; src="qos $QOS"
            fi
        fi
        if [ "$lim" -ge 0 ] && [ "$ts" -gt "$lim" ]; then
            fail "--time=$TIME exceeds the effective limit $(secs_to_human "$lim") (from $src)" \
                 "effective limit = min(partition MaxTime, QoS MaxWall)"
        else
            ok "--time=$TIME within $( [ "$lim" -ge 0 ] && secs_to_human "$lim" || echo unlimited )"
        fi
    fi
fi

# -------------------------------------------------------------------- 5. gres

GRES=$(g gres)
GPU_TYPES=""
[ -n "$PART" ] && GPU_TYPES=$(partition_gpu_types "$PART")

if [ -n "$GRES" ]; then
    case "$GRES" in
        gpu:*) : ;;
        *) warn "--gres=$GRES is not a gpu request" "unrecognised by this check" ;;
    esac
    gtype=$(printf '%s' "$GRES" | awk -F: '{ if (NF >= 3) print $2 }')
    gnum=$(printf '%s'  "$GRES" | awk -F: '{ print (NF >= 3 ? $3 : $2) + 0 }')

    if [ -z "$PART" ]; then
        note "              (gpu type not checked: the partition above is invalid)"
    elif [ -z "$GPU_TYPES" ]; then
        fail "partition '$PART' has no GPUs, but --gres=$GRES was requested" \
             "use gpu or gpu-invest"
    elif [ -z "$gtype" ]; then
        warn "--gres=gpu:$gnum has no type" \
             "you get whatever type is free; pin it, e.g. gpu:rtx4090:$gnum"
    elif printf '%s\n' "$GPU_TYPES" | grep -qx "$gtype"; then
        ok "gpu type $gtype exists on $PART"
        pernode=$(partition_gpu_per_node "$PART" "$gtype")
        if [ "$pernode" -gt 0 ] && [ "$gnum" -gt "$pernode" ] && [ "$(g nodes)" != "" ]; then
            : # multi-node request, --gres is per node; leave it
        elif [ "$pernode" -gt 0 ] && [ "$gnum" -gt "$pernode" ]; then
            fail "--gres asks for $gnum x $gtype but a node has at most $pernode" \
                 "no single node can satisfy this"
        fi
    else
        # shellcheck disable=SC2046
        fail "gpu type '$gtype' does not exist on partition '$PART'" \
             "available: $(printf '%s' "$GPU_TYPES" | tr '\n' ' ')"
    fi

    if [ -n "$QOS" ] && [ -n "$gtype" ]; then
        cap=$(qos_gpu_cap "$QOS" "$gtype")
        if [ -z "$cap" ]; then
            ok "qos $QOS sets no per-user cap on $gtype"
        elif [ "$cap" -eq 0 ]; then
            fail "qos '$QOS' gives you 0 x $gtype" \
                 "sbatch will reject this as QOSMaxGRESPerUser; pick another qos or gpu type"
        elif [ "$gnum" -gt "$cap" ]; then
            fail "--gres asks for $gnum x $gtype but qos '$QOS' caps you at $cap" \
                 "sbatch will reject this as QOSMaxGRESPerUser"
        else
            ok "$gnum x $gtype within the qos cap of $cap"
        fi
        tot=$(qos_gpu_cap_total "$QOS")
        if [ -n "$tot" ] && [ "$gnum" -gt "$tot" ]; then
            fail "qos '$QOS' caps total GPUs per user at $tot" "requested $gnum"
        fi
    fi
elif [ -n "$GPU_TYPES" ]; then
    if [ -n "$(g gpus)" ] || [ -n "$(g gpus-per-node)" ]; then
        warn "using --gpus rather than --gres" "--gres=gpu:<type>:<n> is what UBELIX documents"
    else
        warn "GPU partition '$PART' but no --gres" "the job will run with no GPU allocated"
    fi
fi

# --------------------------------------------------------------------- 6. mem

MEM=$(g mem); MPC=$(g mem-per-cpu)
if [ -n "$MEM" ] && [ -n "$MPC" ]; then
    fail "both --mem and --mem-per-cpu set" "Slurm rejects this combination"
elif [ -z "$MEM" ] && [ -z "$MPC" ] && [ -n "$PART" ]; then
    dm=$(part_field "$PART" DefMemPerCPU)
    if [ -n "$dm" ]; then
        cpus=$(g cpus-per-task); cpus=${cpus:-1}
        warn "no --mem; partition '$PART' defaults to ${dm}M per cpu" \
             "with --cpus-per-task=$cpus that is only $(( dm * cpus ))M for the whole job"
    else
        warn "no --mem or --mem-per-cpu" "state it so the job does not get an implicit default"
    fi
else
    ok "memory requested (${MEM:-}${MPC:+$MPC/cpu})"
fi

# --------------------------------------------------------------- 7. log paths

for k in output error; do
    v=$(g "$k"); [ -n "$v" ] || continue
    # Strip Slurm filename patterns before taking the dirname.
    d=$(dirname -- "$(printf '%s' "$v" | sed 's/%[A-Za-z]/X/g')")
    case "$d" in
        .|/dev/*) continue ;;
    esac
    if [ -d "$d" ]; then
        ok "--$k directory $d exists"
    else
        fail "--$k directory '$d' does not exist" \
             "Slurm does not create it; the job dies immediately. mkdir -p $d"
    fi
done

# ------------------------------------------------- 7b. shared vs node-local

# A job runs on some other node. Anything it reads or writes must live on a filesystem
# that node can see. Submitting from /tmp is the classic version of this: Slurm reports
# COMPLETED and the output silently goes nowhere.
SDIR=$(cd -- "$(dirname -- "$SCRIPT")" && pwd)
if [ "$(path_scope "$SDIR")" = local ]; then
    fail "the script lives on a node-local filesystem ($SDIR)" \
         "the compute node cannot see it; move it under /storage or /scratch/network/users/\$USER"
else
    ok "script is on shared storage"
fi

for k in output error; do
    v=$(g "$k"); [ -n "$v" ] || continue
    case "$v" in
        /*) vd=$(dirname -- "$(printf '%s' "$v" | sed 's/%[A-Za-z]/X/g')") ;;
        *)  vd="$SDIR" ;;                     # relative paths resolve against the submit dir
    esac
    if [ "$(path_scope "$vd")" = local ]; then
        fail "--$k writes to node-local storage ($vd)" \
             "the log is lost and the job still reports COMPLETED"
    fi
done

# ------------------------------------------------------------------- 8. shape

CPT=$(g cpus-per-task)
if [ -n "$CPT" ] && [ -n "$PART" ]; then
    minc=$(partition_min_cpus "$PART")
    if [ "$minc" -gt 0 ] && [ "$CPT" -gt "$minc" ]; then
        warn "--cpus-per-task=$CPT exceeds the smallest node in '$PART' ($minc cpus)" \
             "the job can only land on the larger nodes, so it queues longer"
    else
        ok "--cpus-per-task=$CPT fits"
    fi
fi

ARR=$(g array)
if [ -n "$ARR" ]; then
    maxarr=$(cached slurmconf scontrol show config | awk -F= '/^MaxArraySize/ { print $2+0 }')
    hi=$(printf '%s' "$ARR" | tr ',' '\n' | tr '-' '\n' | sed 's/%.*//' |
         awk '{ if ($1+0 > m) m = $1+0 } END { print m+0 }')
    if [ -n "$maxarr" ] && [ "$maxarr" -gt 0 ] && [ "$hi" -ge "$maxarr" ]; then
        fail "--array index $hi reaches MaxArraySize ($maxarr)" "split the array"
    else
        ok "--array=$ARR within MaxArraySize"
    fi
    case "$ARR" in
        *%*) ok "array throttled with %" ;;
        *)   warn "--array has no % throttle" "e.g. --array=0-999%20 to limit concurrency" ;;
    esac
fi

# ------------------------------------------------------------------- 9. body

if grep -qE '^[[:space:]]*srun\b[^|]*--gres' "$SCRIPT"; then
    fail "an inner 'srun --gres=...' re-requests GPUs the allocation already holds" \
         "drop --gres from srun (or use --gres=none); this raises 'Invalid generic resource (gres) specification'"
else
    ok "no inner srun --gres"
fi

if [ -n "$QOS" ]; then
    case "$QOS" in
        *preemptable*)
            if grep -q -- '--\(no-\)\?requeue' "$SCRIPT"; then
                ok "preemptable qos, requeue behaviour stated"
            else
                warn "qos '$QOS' is preemptable and will be requeued from the start on preemption" \
                     "add --requeue or --no-requeue deliberately, and checkpoint"
            fi ;;
    esac
fi

if grep -qE '^[[:space:]]*(conda|pip|python -m venv|uv venv)\b' "$SCRIPT" &&
   ! grep -qE '(scratch|/storage/(research|workspaces)|\$WORK)' "$SCRIPT"; then
    warn "creates a python environment with no scratch/workspace path in sight" \
         "envs in \$HOME burn the 1M file quota"
fi

# ------------------------------------------------------------------- summary

echo
if [ "$FAILS" -gt 0 ]; then
    printf '%s%d failure(s), %d warning(s) — do not submit yet.%s\n' "$C_RED" "$FAILS" "$WARNS" "$C_OFF"
    exit 1
elif [ "$WARNS" -gt 0 ]; then
    printf '%s%d warning(s), no failures — safe to submit if the warnings are intended.%s\n' \
        "$C_YEL" "$WARNS" "$C_OFF"
else
    printf '%sclean.%s\n' "$C_GRN" "$C_OFF"
fi
exit 0

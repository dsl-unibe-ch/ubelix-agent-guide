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
            if (k == "D") return "chdir"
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
# --partition accepts a comma-separated list; Slurm places the job in whichever member
# can run it soonest. Validate each name, then reason about the first that exists —
# limits differ per partition, so a list makes exact prediction impossible.
PART_LIST=$PART
PART=""
_bad=0
for _p in $(printf '%s' "$PART_LIST" | tr ',' ' '); do
    if partition_exists "$_p"; then
        [ -n "$PART" ] || PART="$_p"
        ok "partition $_p exists"
    else
        # shellcheck disable=SC2046
        fail "partition '$_p' does not exist" \
             "$(s=$(nearest "$_p" $(all_partitions)); [ -n "$s" ] && echo "did you mean '$s'?" \
                || echo "see: sinfo -o '%P'")"
        _bad=1
    fi
done
case "$PART_LIST" in
    *,*) [ "$_bad" = 0 ] && warn "--partition lists several partitions" \
             "limits below are checked against '$PART' only; the others may differ" ;;
esac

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
        # Slurm's handling of a QoS that only some list members accept is inconsistent:
        # gpu-invest,gpu with job_gpu_preemptable is accepted, gpu,gpu-invest with
        # job_gratis is not. Too irregular to predict, so flag it rather than guess.
        for _p in $(printf '%s' "$PART_LIST" | tr ',' ' '); do
            [ "$_p" = "$PART" ] && continue
            partition_exists "$_p" || continue
            _a=$(part_field "$_p" AllowQos)
            [ "$_a" = ALL ] && continue
            printf '%s\n' "$_a" | tr ',' '\n' | grep -qx "$QOS" || \
                warn "qos '$QOS' is not allowed on listed partition '$_p'" \
                     "Slurm may reject the whole list; drop '$_p' or pick a qos both accept"
        done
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
    if [ "$ts" = "-2" ]; then
        fail "--time=$TIME is not a valid Slurm time" \
             "use M | M:S | H:M:S | D-H | D-H:M | D-H:M:S"
    elif [ "$ts" -eq 0 ]; then
        fail "--time=$TIME parses as zero" "use HH:MM:SS or D-HH:MM:SS"
    else
        lim=$(effective_time_limit "$PART" "$QOS")
        if [ "$lim" -ge 0 ] && [ "$ts" -gt "$lim" ]; then
            fail "--time=$TIME exceeds the effective limit $(secs_to_human "$lim")" \
                 "from $(effective_time_source "$PART" "$QOS")"
        else
            ok "--time=$TIME within $( [ "$lim" -ge 0 ] && secs_to_human "$lim" || echo unlimited )"
        fi
    fi
fi

# -------------------------------------------------------------------- 5. gres

GRES=$(g gres)
GPU_TYPES=""
[ -n "$PART" ] && GPU_TYPES=$(partition_gpu_types "$PART")

gtype=""; gnum=""
if [ -n "$GRES" ]; then
    case "$GRES" in
        gpu:*) : ;;
        *) warn "--gres=$GRES is not a gpu request" "unrecognised by this check" ;;
    esac

    # Parse strictly before validating anything: a count that silently coerces to zero
    # makes every downstream cap check pass.
    if parsed=$(gres_gpu_parse "$GRES"); then
        gtype=${parsed%%$'\t'*}
        gnum=${parsed##*$'\t'}
        ok "--gres parses as $gnum x $gtype"
    else
        fail "--gres=$GRES is not a valid GPU request" \
             "expected gpu:<type> or gpu:<type>:<positive integer>"
    fi

    if [ -z "$gtype" ]; then
        :                                       # already failed above
    elif [ -z "$PART" ]; then
        note "              (gpu type not checked: the partition above is invalid)"
    elif [ -z "$GPU_TYPES" ]; then
        fail "partition '$PART' has no GPUs, but --gres=$GRES was requested" \
             "use gpu or gpu-invest"
    elif printf '%s\n' "$GPU_TYPES" | grep -qx "$gtype"; then
        ok "gpu type $gtype exists on $PART"
        pernode=$(partition_gpu_per_node "$PART" "$gtype")
        # --gres is PER NODE, so more nodes never make an oversized per-node ask fit.
        if [ "$pernode" -gt 0 ] && [ "$gnum" -gt "$pernode" ]; then
            fail "--gres asks for $gnum x $gtype per node, but a node has at most $pernode" \
                 "--gres is per node; adding nodes does not help"
        fi
    else
        # shellcheck disable=SC2046
        fail "gpu type '$gtype' does not exist on partition '$PART'" \
             "available: $(printf '%s' "$GPU_TYPES" | tr '\n' ' ')"
    fi

elif [ -n "$(g gpus)" ] || [ -n "$(g gpus-per-node)" ]; then
    warn "using --gpus rather than --gres" "--gres=gpu:<type>:<n> is what UBELIX documents"
else
    # The submit filter rejects any GPU partition without a typed GPU request ("You must
    # request a GPU type to run in the gpu partition"), and that holds for every member of
    # a --partition list, not just the first.
    _gp=""
    for _p in $(printf '%s' "$PART_LIST" | tr ',' ' '); do
        partition_exists "$_p" || continue
        [ -n "$(partition_gpu_types "$_p")" ] && _gp="$_gp $_p"
    done
    if [ -n "$_gp" ]; then
        fail "GPU partition(s)${_gp} but no GPU request" \
             "Slurm rejects this: add --gres=gpu:<type>:<n>, or use a CPU partition"
    fi
fi

# --------------------------------------------------------------------- 6. mem

MEM=$(g mem); MPC=$(g mem-per-cpu); MPG=$(g mem-per-gpu)

# Validate before any arithmetic. "80GB" silently read as 80M would make the cap check
# below disagree with Slurm in the dangerous direction.
MEM_MB=-1; MPC_MB=-1; MEM_ALL=0
for _k in mem mem-per-cpu; do
    _v=$(g "$_k"); [ -n "$_v" ] || continue
    _mb=$(mem_to_mb "$_v")
    case "$_mb" in
        -2) fail "--$_k=$_v is invalid" "$(mem_why -2)" ;;
        -3) MEM_ALL=1
            [ "$_k" = mem ] && ok "--mem=0 requests all memory on the node" \
                            || fail "--mem-per-cpu=0 is not meaningful" "$(mem_why -3)" ;;
        *)  [ "$_k" = mem ] && MEM_MB=$_mb || MPC_MB=$_mb ;;
    esac
done

if [ -n "$MEM" ] && [ -n "$MPC" ]; then
    fail "both --mem and --mem-per-cpu set" "Slurm rejects this combination"
elif [ -n "$MPG" ] && [ -z "$MEM" ] && [ -z "$MPC" ]; then
    # Accepted by Slurm; the total depends on the GPU count, so the caps below skip it.
    ok "memory requested ($MPG/gpu)"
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

# This cluster's submit filter rejects --mem without --nodes.
if [ -n "$MEM" ] && [ -z "$(g nodes)" ]; then
    fail "--mem is set but --nodes is not" \
         "this cluster rejects that: 'You must request --nodes with --mem!'"
fi

# ------------------------------------------------- 6b. total QoS TRES caps
#
# QoS MaxTRESPU caps are PER USER and apply to TOTAL allocated resources, not per node.
# --gres and --mem are per-node quantities, so they must be multiplied out first.

NODES=$(g nodes);          NODES=${NODES:-1}
NTASKS=$(g ntasks)
NTPN=$(g ntasks-per-node)
CPT=$(g cpus-per-task);    CPT=${CPT:-1}

# Malformed counts are a hard failure — Slurm rejects them — but a legal range like
# --nodes=2-4 is fine and merely makes the exact total unknowable.
TRES_OK=1; RANGE=0
for _f in "nodes=$NODES" "ntasks=$NTASKS" "ntasks-per-node=$NTPN" "cpus-per-task=$CPT"; do
    _k=${_f%%=*}; _v=${_f#*=}
    [ -n "$_v" ] || continue
    case "$_v" in
        *[!0-9]*)
            if [ "$_k" = nodes ] && printf '%s' "$_v" | grep -qE '^[0-9]+-[0-9]+$'; then
                RANGE=1; TRES_OK=0
            else
                fail "--$_k=$_v is not a valid count" "Slurm rejects this"
                TRES_OK=0
            fi ;;
    esac
done
[ "$RANGE" = 1 ] && ok "--nodes is a range; exact totals cannot be computed"

# --mem=0 asks for every byte on each allocated node. Against a QoS with a memory cap that
# is almost always a rejection, so it must be proven to fit rather than skipped. Slurm
# treats 0, 00, 0M, 0G and 0GB identically here.
if [ "$MEM_ALL" = 1 ] && [ -n "$QOS" ]; then
    _cap=$(qos_cap "$QOS" mem)
    if [ -z "$_cap" ]; then
        ok "--mem=0 (all node memory); qos $QOS sets no memory cap"
    else
        _capmb=$(mem_to_mb "$_cap")
        _minnode=0
        [ -n "$PART" ] && _minnode=$(partition_min_mem "$PART")
        if [ "$TRES_OK" != 1 ] || [ "${_minnode:-0}" -le 0 ] || [ "$_capmb" -lt 0 ]; then
            # Cannot bound it — fail rather than exit 0 on an unproven request.
            fail "--mem=0 takes all memory on each node, and qos '$QOS' caps you at $_cap" \
                 "cannot prove it fits (node memory or node count unknown); request an explicit --mem"
        else
            _lb=$(( _minnode * NODES ))
            if [ "$_lb" -gt "$_capmb" ]; then
                fail "--mem=0 takes at least ${_lb}M (smallest $PART node is ${_minnode}M, x$NODES) but qos '$QOS' caps you at $_cap" \
                     "Slurm rejects this as QOSMaxMemoryPerUser; request an explicit --mem"
            else
                ok "--mem=0 lower bound ${_lb}M is within the qos cap of $_cap"
            fi
        fi
    fi
fi

if [ "$TRES_OK" = 1 ] && [ -n "$QOS" ]; then
    if   [ -n "$NTPN" ];   then TASKS=$(( NODES * NTPN ))
    elif [ -n "$NTASKS" ]; then TASKS=$NTASKS
    else                        TASKS=$NODES
    fi
    TOT_CPUS=$(( TASKS * CPT ))

    # --mem=0 means "all memory on the node", an amount this cannot know, so the memory
    # cap is left unverified rather than compared against a literal zero.
    TOT_MEM=-1
    if   [ "$MEM_ALL" = 1 ];   then TOT_MEM=-1
    elif [ "$MEM_MB" -ge 0 ];  then TOT_MEM=$(( MEM_MB * NODES ))
    elif [ "$MPC_MB" -ge 0 ];  then TOT_MEM=$(( MPC_MB * TOT_CPUS ))
    fi

    cap_cpu=$(qos_cap  "$QOS" cpu)
    cap_mem=$(qos_cap  "$QOS" mem)
    cap_node=$(qos_cap "$QOS" node)

    if [ -n "$cap_cpu" ] && [ "$TOT_CPUS" -gt "$cap_cpu" ]; then
        fail "$TOT_CPUS cpus requested but qos '$QOS' caps you at $cap_cpu" \
             "Slurm rejects this as QOSMaxCpuPerUserLimit"
    elif [ -n "$cap_cpu" ]; then
        ok "$TOT_CPUS cpus within the qos cap of $cap_cpu"
    fi

    if [ -n "$cap_mem" ] && [ "$TOT_MEM" -ge 0 ]; then
        cap_mem_mb=$(mem_to_mb "$cap_mem")
        if [ "$cap_mem_mb" -lt 0 ]; then
            warn "could not read the qos memory cap ('$cap_mem'), so it was not verified"
        elif [ "$TOT_MEM" -gt "$cap_mem_mb" ]; then
            fail "${TOT_MEM}M total memory requested but qos '$QOS' caps you at $cap_mem" \
                 "Slurm rejects this as QOSMaxMemoryPerUser"
        else
            ok "${TOT_MEM}M within the qos memory cap of $cap_mem"
        fi
    fi

    if [ -n "$cap_node" ] && [ "$NODES" -gt "$cap_node" ]; then
        fail "--nodes=$NODES but qos '$QOS' caps you at $cap_node node(s)" \
             "Slurm rejects this as QOSMaxNodePerUserLimit"
    fi

    # GPUs: --gres is per node, so the total is gnum x NODES.
    if [ -n "${gtype:-}" ] && [ -n "${gnum:-}" ]; then
        TOT_GPU=$(( gnum * NODES ))
        cap=$(qos_gpu_cap "$QOS" "$gtype")
        if [ -z "$cap" ]; then
            ok "qos $QOS sets no per-user cap on $gtype"
        elif [ "$cap" -eq 0 ]; then
            fail "qos '$QOS' gives you 0 x $gtype" \
                 "Slurm rejects this as QOSMaxGRESPerUser; pick another qos or gpu type"
        elif [ "$TOT_GPU" -gt "$cap" ]; then
            fail "$TOT_GPU x $gtype requested ($gnum/node x $NODES nodes) but qos '$QOS' caps you at $cap" \
                 "Slurm rejects this as QOSMaxGRESPerUser"
        else
            ok "$TOT_GPU x $gtype within the qos cap of $cap"
        fi
        tot=$(qos_gpu_cap_total "$QOS")
        if [ -n "$tot" ] && [ "$TOT_GPU" -gt "$tot" ]; then
            fail "qos '$QOS' caps total GPUs per user at $tot" "requested $TOT_GPU"
        fi
    fi

    # MaxTRESRunMinsPU budgets resource x TIME, so a request can sit inside every
    # instantaneous cap and still be rejected for being long. This is the most common
    # rejection on the free CPU tier, and it used to pass as "clean".
    _tmin=-1
    if [ -n "$TIME" ]; then
        _ts=$(slurm_time_secs "$TIME")
        [ "$_ts" -gt 0 ] && _tmin=$(( _ts / 60 ))
    fi
    if [ "$_tmin" -gt 0 ]; then
        rm_cpu=$(qos_runmins "$QOS" cpu)
        if [ -n "$rm_cpu" ]; then
            used=$(( TOT_CPUS * _tmin ))
            if [ "$used" -gt "$rm_cpu" ]; then
                fail "$TOT_CPUS cpus x ${_tmin} min = ${used} cpu-minutes, over qos '$QOS' budget of $rm_cpu" \
                     "MaxTRESRunMinsPU limits resource x time; shorten --time or ask for fewer cpus"
            else
                ok "${used} cpu-minutes within the qos budget of $rm_cpu"
            fi
        fi
        rm_mem=$(qos_runmins "$QOS" mem)
        if [ -n "$rm_mem" ] && [ "$TOT_MEM" -ge 0 ]; then
            rm_mem_mb=$(mem_to_mb "$rm_mem")
            if [ "$rm_mem_mb" -gt 0 ]; then
                used=$(( TOT_MEM * _tmin ))
                if [ "$used" -gt "$rm_mem_mb" ]; then
                    fail "${TOT_MEM}M x ${_tmin} min = ${used} MB-minutes, over qos '$QOS' budget of $rm_mem" \
                         "MaxTRESRunMinsPU limits memory x time; shorten --time or ask for less memory"
                else
                    ok "${used} MB-minutes within the qos budget of $rm_mem"
                fi
            fi
        fi
    fi

    note "              (caps are per user and count your other running jobs too, which"
    note "               this cannot see — passing here is necessary, not sufficient)"
elif [ -n "$QOS" ]; then
    warn "could not compute total resources, so QoS caps were NOT verified" \
         "--nodes/--ntasks/--cpus-per-task must be plain integers for that check"
fi

# --------------------------------------------------------------- 7. log paths

# (log paths are validated together with the working directory, above)

# ------------------------------------------------- 7b. shared vs node-local

# The batch script itself is transferred to the controller at submit time (man sbatch:
# "sbatch exits immediately after the script is successfully transferred"), so where the
# script FILE lives does not matter. What matters is the job's working directory, because
# every relative path the job touches — including the default --output — resolves there on
# the compute node.
#
# Working directory = --chdir if given, otherwise the directory sbatch is invoked from
# (man sbatch: "Current working directory is the calling process working directory unless
# the --chdir argument is passed"). Submitting from /tmp is the classic failure: Slurm
# reports COMPLETED and the output silently goes nowhere.

CHDIR=$(g chdir)
if [ -n "$CHDIR" ]; then
    case "$CHDIR" in /*) WDIR="$CHDIR" ;; *) WDIR="$PWD/$CHDIR" ;; esac
    if [ ! -d "$WDIR" ]; then
        fail "--chdir='$CHDIR' does not exist" "the job cannot start without it"
    elif [ "$(path_scope "$WDIR")" = local ]; then
        fail "--chdir='$CHDIR' is on node-local storage" \
             "the compute node has a different one; use /storage or /scratch/network/users/\$USER"
    else
        ok "--chdir $CHDIR is on shared storage"
    fi
else
    WDIR="$PWD"
    if [ "$(path_scope "$WDIR")" = local ]; then
        fail "you are submitting from node-local storage ($WDIR)" \
             "relative paths resolve there ON THE COMPUTE NODE, where it is a different directory; cd to /storage or pass --chdir"
    else
        ok "working directory is on shared storage"
    fi
fi

# Relative --output/--error resolve against the working directory, not the script's.
for k in output error; do
    v=$(g "$k"); [ -n "$v" ] || continue
    clean=$(printf '%s' "$v" | sed 's/%[A-Za-z]/X/g')
    case "$clean" in
        /*) vd=$(dirname -- "$clean") ;;
        *)  vd=$(dirname -- "$WDIR/$clean") ;;
    esac
    case "$vd" in /dev/*) continue ;; esac
    if [ "$(path_scope "$vd")" = local ]; then
        fail "--$k resolves to node-local storage ($vd)" \
             "the log is lost and the job still reports COMPLETED"
    elif [ ! -d "$vd" ]; then
        fail "--$k directory '$vd' does not exist" \
             "Slurm does not create it; the job dies immediately. mkdir -p $vd"
    else
        ok "--$k directory $vd is usable"
    fi
done

# ------------------------------------------------------------------- 8. shape

# Exceeding the SMALLEST node just narrows where the job can land. Exceeding the LARGEST
# means no node can hold it at all, and Slurm rejects with "Requested node configuration
# is not available" — a failure, not a warning.
CPT=$(g cpus-per-task)
case "$CPT" in *[!0-9]*) CPT="" ;; esac      # already reported above; do not compare it
if [ -n "$CPT" ] && [ -n "$PART" ]; then
    minc=$(partition_min_cpus "$PART"); maxc=$(partition_max_cpus "$PART")
    if [ "$maxc" -gt 0 ] && [ "$CPT" -gt "$maxc" ]; then
        fail "--cpus-per-task=$CPT but the largest node in '$PART' has $maxc cpus" \
             "no node can satisfy this: Requested node configuration is not available"
    elif [ "$minc" -gt 0 ] && [ "$CPT" -gt "$minc" ]; then
        warn "--cpus-per-task=$CPT exceeds the smallest node in '$PART' ($minc cpus)" \
             "the job can only land on the larger nodes, so it queues longer"
    else
        ok "--cpus-per-task=$CPT fits"
    fi
fi

# Same for memory: --mem is per node, so it must fit on one node.
if [ "$MEM_MB" -ge 0 ] && [ -n "$PART" ]; then
    maxm=$(partition_max_mem "$PART"); minm=$(partition_min_mem "$PART")
    if [ "$maxm" -gt 0 ] && [ "$MEM_MB" -gt "$maxm" ]; then
        fail "--mem=$MEM asks ${MEM_MB}M per node but the largest node in '$PART' has ${maxm}M" \
             "no node can satisfy this: Requested node configuration is not available"
    elif [ "$minm" -gt 0 ] && [ "$MEM_MB" -gt "$minm" ]; then
        warn "--mem=$MEM exceeds the smallest node in '$PART' (${minm}M)" \
             "the job can only land on the larger nodes, so it queues longer"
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

if grep -E '^[[:space:]]*srun\b[^|]*--gres' "$SCRIPT" | grep -qvE -- '--gres[= ]none\b'; then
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

# ----------------------------------------------------------- 10. notifications

MAILTYPE=$(g mail-type); MAILUSER=$(g mail-user)
HOOKED=0
grep -qE '(^|[;&|[:space:]])(source|\.)[[:space:]]+[^#]*notify-hook\.sh' "$SCRIPT" && HOOKED=1

if [ -n "$MAILTYPE" ] && [ -z "$MAILUSER" ]; then
    # Slurm falls back to <user>@<MailDomain>, and MailDomain is unset on this cluster,
    # so the mail is generated and then goes nowhere.
    warn "--mail-type is set but --mail-user is not" \
         "MailDomain is unset here, so there is no default address — add --mail-user=you@example.org"
fi

case ",$MAILTYPE," in
    *,ALL,*|*,all,*)
        if [ -n "$ARR" ]; then
            warn "--mail-type=ALL on an array sends one mail per task" \
                 "that is $(printf '%s' "$ARR" | sed 's/%.*//') mails; use END,FAIL or ARRAY_TASKS deliberately"
        fi ;;
esac

if [ "$HOOKED" = 1 ]; then
    ok "notify-hook.sh sourced"
    # The hook's exit trap covers a normal exit. It cannot cover SIGKILL, which is how a
    # preemptable job actually dies — so on those QoS the warning signal is what turns a
    # silent disappearance into a message.
    if grep -qE '^[[:space:]]*#SBATCH[[:space:]].*--signal=B:' "$SCRIPT"; then
        ok "warning signal requested with the B: prefix"
    elif grep -qE '^[[:space:]]*#SBATCH[[:space:]].*--signal=' "$SCRIPT"; then
        # Present but wrong, which is worse than absent: it looks handled and is not.
        fail "--signal has no B: prefix, so the batch shell never receives it" \
             "write --signal=B:TERM@60; without B: the signal goes only to job steps and no bash trap runs"
    else
        case "$QOS" in
            *preemptable*)
                warn "notify-hook on a preemptable qos with no --signal=B:" \
                     "add '#SBATCH --signal=B:TERM@60' or preemption arrives as SIGKILL and the hook never fires" ;;
        esac
    fi
    if [ ! -f "${UBELIX_NOTIFY_CONF:-$HOME/.config/ubelix-agent/notify.conf}" ]; then
        warn "notify-hook is sourced but no notification config exists" \
             "run: ubelix-notify.sh setup"
    fi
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

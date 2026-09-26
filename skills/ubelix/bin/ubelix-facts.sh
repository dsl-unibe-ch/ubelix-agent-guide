#!/usr/bin/env bash
# ubelix-facts.sh — print the live cluster facts an agent needs before writing a job script.
#
# Everything here is read from Slurm at run time. Do not transcribe this output into a
# document and treat it as durable: partitions, QoS caps and GPU types change.
#
#   ubelix-facts.sh            one-screen summary (default)
#   ubelix-facts.sh --full     also lists investor partitions and per-node GPU detail
#   ubelix-facts.sh --json     machine-readable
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

MODE=brief
case "${1:-}" in
    --full) MODE=full ;;
    --json) MODE=json ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    "") ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
esac

if ! have sinfo; then
    echo "error: no Slurm client here — this is not a UBELIX node." >&2
    exit 1
fi

ME="${USER:-$(id -un)}"

# Partitions the user can realistically use: the general ones, plus any investor
# partition whose QoS they actually hold.
general_partitions() { printf '%s\n' epyc2 gpu gpu-invest cpu-invest teaching; }

my_partitions() {
    local p qos
    for p in $(all_partitions); do
        for qos in $(printf '%s\n' "$(part_field "$p" AllowQos)" | tr ',' ' '); do
            if user_qos | grep -qx "$qos"; then echo "$p"; break; fi
        done
    done
}

# ------------------------------------------------------------------ json mode

if [ "$MODE" = json ]; then
    printf '{\n'
    printf '  "user": "%s",\n' "$ME"
    printf '  "host": "%s",\n' "$(hostname -s 2>/dev/null || hostname)"
    printf '  "node_role": "%s",\n' "$(node_role)"
    printf '  "in_job": %s,\n' "$([ -n "${SLURM_JOB_ID:-}" ] && echo true || echo false)"
    printf '  "accounts": ['
    first=1; for a in $(user_accounts); do
        [ $first -eq 1 ] || printf ', '; printf '"%s"' "$a"; first=0
    done; printf '],\n'
    printf '  "qos": {\n'
    first=1
    for q in $(user_qos); do
        [ $first -eq 1 ] || printf ',\n'
        printf '    "%s": {"max_wall": "%s", "max_tres_pu": "%s", "flags": "%s"}' \
            "$q" "$(qos_field "$q" 2)" "$(qos_field "$q" 3)" "$(qos_field "$q" 8)"
        first=0
    done
    printf '\n  },\n'
    printf '  "partitions": {\n'
    first=1
    for p in $(my_partitions); do
        [ $first -eq 1 ] || printf ',\n'
        printf '    "%s": {"allow_qos": "%s", "max_time": "%s", "def_mem_per_cpu": "%s", "gpu_types": "%s"}' \
            "$p" "$(part_field "$p" AllowQos)" "$(part_field "$p" MaxTime)" \
            "$(part_field "$p" DefMemPerCPU)" "$(partition_gpu_types "$p" | tr '\n' ' ' | sed 's/ $//')"
        first=0
    done
    printf '\n  }\n}\n'
    exit 0
fi

# ----------------------------------------------------------------- where am I

section "WHERE AM I"
printf 'user           %s\n' "$ME"
printf 'host           %s   (role: %s)\n' "$(hostname -s 2>/dev/null || hostname)" "$(node_role)"
printf 'groups         %s\n' "$(id -Gn 2>/dev/null)"
if [ -n "${SLURM_JOB_ID:-}" ]; then
    printf 'inside job     %s  partition=%s  qos=%s  cpus=%s  gpus=%s\n' \
        "$SLURM_JOB_ID" "${SLURM_JOB_PARTITION:-?}" "${SLURM_JOB_QOS:-?}" \
        "${SLURM_CPUS_ON_NODE:-?}" "${SLURM_GPUS_ON_NODE:-0}"
    if [ -n "${SLURM_JOB_END_TIME:-}" ]; then
        left=$(( SLURM_JOB_END_TIME - $(date +%s) ))
        printf 'time left      %s\n' "$(secs_to_human $(( left > 0 ? left : 0 )))"
    fi
    note 'You are inside a Slurm allocation, NOT on a submit node. It has its own wall clock.'
elif [ "$(node_role)" = compute ]; then
    # Hostname says compute node, but no SLURM_JOB_ID reached this shell. Common inside a
    # code-tunnel or a nested shell that did not inherit the job environment. Telling the
    # user they are on a submit node here would be simply wrong.
    note 'On a compute node, but this shell has no SLURM_JOB_* environment — probably a'
    note 'tunnel or nested shell. You are inside somebody'"'"'s allocation; find it with'
    note '`squeue --me` before assuming resources are free.'
else
    note 'No SLURM_JOB_ID: you are on a submit node. Do not run compute here — submit it.'
fi

# ------------------------------------------------------------- accounts / qos

section "MY ACCOUNTS -> QOS"
assoc_lines | awk -F'|' '{ printf "%-12s %s\n", $1, ($2 == "" ? "(none)" : $2) }'
note 'Use --account=<account> with a --qos from that account'"'"'s list. paygo also needs --wckey.'

section "QOS LIMITS  (per-user caps; DenyOnLimit means over-limit submits are REJECTED)"
printf '%-22s %-12s %s\n' 'QOS' 'MAX WALL' 'PER-USER CAPS'
for q in $(user_qos); do
    wall=$(qos_field "$q" 2); [ -n "$wall" ] || wall='(partition)'
    qos_has_flag "$q" PartitionTimeLimit && wall="$wall*"
    caps=$(qos_field "$q" 3 | tr ',' ' ' | sed 's|gres/gpu:||g; s|gres/gpu=|gpu-total=|')
    [ -n "$caps" ] || caps='(none)'
    printf '%-22s %-12s %s\n' "$q" "$wall" "$caps"
done
note 'A cap of 0 means that GPU type is unavailable to you under that QoS.'
note '* = PartitionTimeLimit: this MAX WALL may exceed the partition MAX TIME.'

section "QOS RESOURCE x TIME BUDGETS  (MaxTRESRunMinsPU)"
printf '%-22s %s\n' 'QOS' 'BUDGET'
_any=0
for q in $(user_qos); do
    rm=$(qos_field "$q" 9)
    [ -n "$rm" ] || continue
    printf '%-22s %s\n' "$q" "$(printf '%s' "$rm" | tr ',' ' ')"
    _any=1
done
[ "$_any" = 1 ] || printf '%s\n' '(none of your QoS set one)'
note 'These budget resource MULTIPLIED BY time across your running jobs, so a request can'
note 'sit inside every cap above and still be rejected purely for being long. Divide the'
note 'budget by your --time in minutes to get the most you may ask for.'

# ------------------------------------------------------------------ partitions

section "PARTITIONS I CAN USE"
printf '%-14s %-12s %-10s %s\n' 'PARTITION' 'MAX TIME' 'DEFMEM/CPU' 'ALLOWED QOS'
for p in $(my_partitions); do
    if [ "$MODE" = brief ] && ! general_partitions | grep -qx "$p"; then continue; fi
    dm=$(part_field "$p" DefMemPerCPU); [ -n "$dm" ] && dm="${dm}M" || dm='-'
    printf '%-14s %-12s %-10s %s\n' \
        "$p" "$(part_field "$p" MaxTime)" "$dm" "$(part_field "$p" AllowQos)"
done
[ "$MODE" = brief ] && note 'Investor partitions hidden; use --full to list them.'
note 'Effective wall time = min(partition MAX TIME, QoS MAX WALL), unless the QoS has the'
note 'PartitionTimeLimit flag (marked * above): then only the QoS MAX WALL applies.'
note 'DEFMEM/CPU is what you silently get when --mem is omitted.'

# --------------------------------------------------------------------- gpus

section "GPU TYPES"
printf '%-14s %-52s %s\n' 'PARTITION' 'TYPE' 'PER NODE'
for p in gpu gpu-invest; do
    partition_exists "$p" || continue
    for t in $(partition_gpu_types "$p"); do
        printf '%-14s %-52s %s\n' "$p" "$t" "$(partition_gpu_per_node "$p" "$t")"
    done
done
note 'Request as --gres=gpu:<type>:<n>. The type string must match exactly.'

# ------------------------------------------------------------------ capacity

section "FREE RIGHT NOW"
printf '%-14s %s\n' 'PARTITION' 'IDLE / MIX / ALLOC / DOWN nodes'
for p in epyc2 cpu-invest gpu gpu-invest; do
    partition_exists "$p" || continue
    counts=$(sinfo -h -p "$p" -o '%t %D' 2>/dev/null | awk '
        { st = $1; sub(/[*~#$@+-]$/, "", st); n[st] += $2 }
        END { printf "%d / %d / %d / %d", n["idle"], n["mix"], n["alloc"], n["down"]+n["drain"]+n["drng"] }')
    printf '%-14s %s\n' "$p" "$counts"
done
if [ "$MODE" = full ]; then
    printf '\npending jobs of mine: %s\n' "$(squeue --me -h -t PD 2>/dev/null | wc -l)"
    printf 'running jobs of mine: %s\n' "$(squeue --me -h -t R  2>/dev/null | wc -l)"
fi

# --------------------------------------------------------------- my toolchain

section "TOOLING PRESENT"
for t in uv conda mamba micromamba pip pipx poetry apptainer nvidia-smi git gh; do
    p=$(command -v "$t" 2>/dev/null)
    if [ -n "$p" ]; then printf '%-12s %s\n' "$t" "$p"
    else                 printf '%-12s %s\n' "$t" "-- not on PATH"; fi
done
note 'A dash does not always mean absent — some tools come from a module (e.g. conda via'
note 'Anaconda3). Check with: module spider <name>'

PREFS="$HOME/.config/ubelix-agent/preferences.md"
if [ -f "$PREFS" ]; then
    note "Personal preferences: $PREFS"
else
    note "No preferences file yet — create one with: install.sh (writes $PREFS)"
fi

section "STORAGE"
if have quota; then
    quota 2>/dev/null || note '(quota reported nothing)'
else
    note 'quota command unavailable'
fi
cat <<EOF

  \$HOME               /storage/homefs/$ME
                      snapshotted; 1 TB AND a ~1M file limit
  workspace           /storage/research/<project>  /storage/workspaces/<project>
                      snapshotted; per-project quota
  network scratch     /scratch/network/users/$ME
                      no backup; purged after 30 days idle
  node-local scratch  /scratch/local
                      fastest; wiped when the job ends
EOF
note 'The FILE COUNT quota on $HOME usually breaks before the size quota does.'
note 'Never put datasets, model weights, conda envs or node_modules in $HOME.'

section "NEXT"
cat <<'EOF'
  Start from a template, then validate before submitting:
      sbatch-preflight.sh myjob.sh   # catches partition/QoS/GRES/time errors
      sbatch --comment=ubelix-agent myjob.sh   # success = "Submitted batch job <N>"
      agent-scancel.sh <N>                     # cancel it (tagged jobs only)
EOF

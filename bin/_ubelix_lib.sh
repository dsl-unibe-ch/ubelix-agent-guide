# shellcheck shell=bash
# Shared helpers for ubelix-facts.sh and sbatch-preflight.sh.
# Sourced, never executed directly.

# ---------------------------------------------------------------- formatting

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[31m'; C_YEL=$'\033[33m'; C_GRN=$'\033[32m'
    C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=''; C_YEL=''; C_GRN=''; C_DIM=''; C_BLD=''; C_OFF=''
fi

section() { printf '\n%s== %s ==%s\n' "$C_BLD" "$1" "$C_OFF"; }
note()    { printf '%s%s%s\n' "$C_DIM" "$1" "$C_OFF"; }

# ---------------------------------------------------------------- slurm probes

have() { command -v "$1" >/dev/null 2>&1; }

# Cache scontrol/sacctmgr output; these scripts call them repeatedly.
_CACHE_DIR="${TMPDIR:-/tmp}/.ubelix-facts-cache.$$"
mkdir -p "$_CACHE_DIR" 2>/dev/null || _CACHE_DIR=""
# shellcheck disable=SC2317
_cleanup_cache() { [ -n "$_CACHE_DIR" ] && rm -rf "$_CACHE_DIR"; }
trap _cleanup_cache EXIT

# cached <key> <command...>
cached() {
    local key="$1"; shift
    if [ -z "$_CACHE_DIR" ]; then "$@"; return; fi
    local f="$_CACHE_DIR/$key"
    [ -f "$f" ] || "$@" >"$f" 2>/dev/null
    cat "$f"
}

# All partitions, one line each, from `scontrol show partition -o`.
part_lines() { cached partitions scontrol show partition -o; }

# part_field <partition> <Key>  ->  value of Key= on that partition's line
part_field() {
    part_lines | awk -v p="$1" -v k="$2" '
        $0 ~ "PartitionName="p" " {
            for (i = 1; i <= NF; i++) {
                split($i, kv, "=")
                if (kv[1] == k) { sub(/^[^=]*=/, "", $i); print $i; exit }
            }
        }'
}

partition_exists() { [ -n "$(part_field "$1" PartitionName)" ]; }

all_partitions() {
    part_lines | sed -n 's/^PartitionName=\([^ ]*\).*/\1/p'
}

# QoS table: Name|MaxWall|MaxTRESPU|MaxJobsPU|MaxSubmitPU|GrpTRES|Priority|Flags
qos_lines() {
    cached qos sacctmgr -nP show qos \
        format=Name,MaxWall,MaxTRESPU,MaxJobsPU,MaxSubmitPU,GrpTRES,Priority,Flags
}

# qos_field <qos> <1-based column index>
qos_field() {
    qos_lines | awk -F'|' -v q="$1" -v c="$2" '$1 == q { print $c; exit }'
}

qos_exists() { [ -n "$(qos_field "$1" 1)" ]; }

# Account|QOSlist for the current user.
assoc_lines() {
    cached assoc sacctmgr -nP show assoc user="${USER:-$(id -un)}" format=Account,QOS
}

user_accounts() { assoc_lines | cut -d'|' -f1 | sort -u; }

# Every QoS this user can reach, via any of their accounts.
user_qos() { assoc_lines | cut -d'|' -f2 | tr ',' '\n' | sed '/^$/d' | sort -u; }

# Accounts that grant a given QoS.
accounts_for_qos() {
    assoc_lines | awk -F'|' -v q="$1" '{
        n = split($2, a, ",")
        for (i = 1; i <= n; i++) if (a[i] == q) { print $1; break }
    }'
}

# ---------------------------------------------------------------- unit parsing

# Slurm walltime -> seconds. -1 means unlimited/unset.
# Accepts: MM | MM:SS | HH:MM:SS | D-HH | D-HH:MM | D-HH:MM:SS | UNLIMITED
slurm_time_secs() {
    awk -v t="$1" 'BEGIN {
        if (t == "" || t ~ /^(UNLIMITED|INFINITE|Infinite|infinite|NONE)$/) { print -1; exit }
        d = 0
        if (t ~ /-/) { i = index(t, "-"); d = substr(t, 1, i-1) + 0; t = substr(t, i+1) }
        n = split(t, p, ":")
        if (d > 0) {
            h = (n >= 1 ? p[1] + 0 : 0); m = (n >= 2 ? p[2] + 0 : 0); s = (n >= 3 ? p[3] + 0 : 0)
        } else if (n == 1) {                      # bare number = minutes
            h = 0; m = p[1] + 0; s = 0
        } else if (n == 2) {                      # MM:SS
            h = 0; m = p[1] + 0; s = p[2] + 0
        } else {                                  # HH:MM:SS
            h = p[1] + 0; m = p[2] + 0; s = p[3] + 0
        }
        print d*86400 + h*3600 + m*60 + s
    }'
}

secs_to_human() {
    awk -v s="$1" 'BEGIN {
        if (s < 0) { print "unlimited"; exit }
        d = int(s/86400); s -= d*86400
        h = int(s/3600);  s -= h*3600
        m = int(s/60);    s -= m*60
        if (d > 0) printf "%d-%02d:%02d:%02d\n", d, h, m, s
        else       printf "%02d:%02d:%02d\n", h, m, s
    }'
}

# Memory string (512, 4G, 8000M, 2T) -> MB.
mem_to_mb() {
    awk -v v="$1" 'BEGIN {
        if (v == "") { print -1; exit }
        u = toupper(substr(v, length(v), 1))
        n = v + 0
        if (u == "K")      print int(n/1024)
        else if (u == "M") print int(n)
        else if (u == "G") print int(n*1024)
        else if (u == "T") print int(n*1024*1024)
        else               print int(n)   # bare number = MB
    }'
}

# ---------------------------------------------------------------- gres helpers

# Per-user cap for a GPU type under a QoS, from MaxTRESPU (col 3).
# Echoes the number, or "" when the QoS sets no cap for that type.
qos_gpu_cap() {
    local qos="$1" gputype="$2"
    qos_field "$qos" 3 | tr ',' '\n' |
        awk -F'=' -v k="gres/gpu:$gputype" '$1 == k { print $2; exit }'
}

qos_gpu_cap_total() {
    qos_field "$1" 3 | tr ',' '\n' | awk -F'=' '$1 == "gres/gpu" { print $2; exit }'
}

# GPU types present on a partition, from its TRES= field.
partition_gpu_types() {
    part_field "$1" TRES | tr ',' '\n' |
        sed -n 's|^gres/gpu:\([^=]*\)=.*|\1|p' | sort -u
}

# Largest count of one GPU type on a single node of a partition.
partition_gpu_per_node() {
    cached "gres_$1" sinfo -h -p "$1" -O "Gres:200" |
        tr ',' '\n' | sed 's/(.*//' |
        awk -F: -v t="$2" '$1 == "gpu" && $2 == t && $3+0 > m { m = $3+0 } END { print m+0 }'
}

# Smallest CPU count among a partition's nodes.
partition_min_cpus() {
    cached "cpus_$1" sinfo -h -p "$1" -O "CPUs:10" |
        awk '{ c = $1+0; if (c > 0 && (m == 0 || c < m)) m = c } END { print m+0 }'
}

# ---------------------------------------------------------------- filesystems

# Is a path on a cluster-wide filesystem, or is it local to this node?
# The shared filesystems here are GPFS (rs_gpfs, rs_scratch) and report a non-device
# source; node-local ones (/tmp, /scratch/local, /var) sit on a /dev/* block device.
# Prints: shared | local | unknown
path_scope() {
    local p="$1" src
    while [ ! -e "$p" ] && [ "$p" != "/" ]; do p=$(dirname -- "$p"); done
    src=$(df --output=source -- "$p" 2>/dev/null | tail -n1)
    [ -n "$src" ] || { echo unknown; return; }
    case "$src" in
        /dev/*|tmpfs|devtmpfs|overlay) echo local ;;
        *) echo shared ;;
    esac
}

# ---------------------------------------------------------------- node role

# Prints: submit | compute | ondemand | unknown
node_role() {
    local h; h=$(hostname -s 2>/dev/null || hostname)
    if [ -n "${SLURM_JOB_ID:-}" ]; then
        # An OnDemand / interactive session is itself a job.
        case "${SLURM_JOB_NAME:-}" in
            sys/dashboard/*|ondemand*|*ood*) echo ondemand; return ;;
        esac
        echo compute; return
    fi
    case "$h" in
        submit*|login*) echo submit; return ;;
        [abcg]node*)    echo compute; return ;;
    esac
    echo unknown
}

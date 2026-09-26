#!/usr/bin/env bash
# ubelix-cleanup.sh — find what is eating your $HOME quota, and how to stop it.
#
# This script MOVES AND DELETES NOTHING. It reports, and prints commands for you to run.
# Purge first, redirect second: every tool's `cache purge` acts on wherever that tool
# currently points, so exporting the new path first empties the new directory and leaves
# the old one just as full.
#
#   ubelix-cleanup.sh              report on caches, project dirs + quota    (default)
#   ubelix-cleanup.sh --relocate   print only the export lines
#   ubelix-cleanup.sh --submit     submit a full inode census as a Slurm job
#   ubelix-cleanup.sh --budget N   seconds to spend sizing each directory (default 6)
#
# Why it does not just run `du --inodes ~`: on this GPFS filesystem a full tree walk of a
# home with ~1M files took 53 minutes on a dedicated compute node — measured, not guessed.
# So known locations are stat'd directly, the full census is a batch job, and once a census
# exists this report reuses its exact counts for free.
#
set -uo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
    _t=$(readlink "$SELF")
    case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname -- "$SELF")/$_t" ;; esac
done
HERE=$(cd -- "$(dirname -- "$SELF")" && pwd)
# shellcheck source=_ubelix_lib.sh
. "$HERE/_ubelix_lib.sh"

MODE=report
BUDGET=6
while [ $# -gt 0 ]; do
    case "$1" in
        --relocate) MODE=relocate ;;
        --submit)   MODE=submit ;;
        --budget)   BUDGET="${2:-6}"; shift ;;
        -h|--help)  sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

ME="${USER:-$(id -un)}"
SCRATCH="/scratch/network/users/$ME"

# name | path | env var | reclaim command | target dir name | policy
#
# policy=scratch   regenerable cache; safe to point at scratch even though it is purged
# policy=workspace real data; must go to /storage, never to purgeable scratch
# policy=keep      belongs in $HOME; report it but do not move it
CACHES=$(cat <<'EOF'
uv (cache)|.cache/uv|UV_CACHE_DIR|uv cache clean|uv|scratch
conda (pkgs)|.conda/pkgs|CONDA_PKGS_DIRS|conda clean --all|conda-pkgs|scratch
pip|.cache/pip|PIP_CACHE_DIR|pip cache purge|pip|scratch
huggingface|.cache/huggingface|HF_HUB_CACHE|huggingface-cli delete-cache|huggingface|scratch
torch|.cache/torch|TORCH_HOME|rm -rf ~/.cache/torch|torch|scratch
apptainer|.apptainer/cache|APPTAINER_CACHEDIR|apptainer cache clean|apptainer|scratch
apptainer (xdg)|.cache/apptainer|APPTAINER_CACHEDIR|apptainer cache clean|apptainer|scratch
npm|.npm|npm_config_cache|npm cache clean --force|npm|scratch
codex tmp|.codex/.tmp||rm -rf ~/.codex/.tmp||scratch
cuda jit|.nv/ComputeCache|CUDA_CACHE_PATH|rm -rf ~/.nv/ComputeCache|nv|scratch
triton|.triton/cache|TRITON_CACHE_DIR|rm -rf ~/.triton/cache|triton|scratch
numba|.cache/numba|NUMBA_CACHE_DIR|rm -rf ~/.cache/numba|numba|scratch
vllm|.cache/vllm|VLLM_CACHE_ROOT|rm -rf ~/.cache/vllm|vllm|scratch
matplotlib|.cache/matplotlib|MPLCONFIGDIR||matplotlib|scratch
conda (envs)|.conda/envs|||;|workspace
pip --user libs|.local/lib|||;|workspace
venvs|venvs|||;|workspace
uv (pythons)|.local/share/uv|||;|keep
jupyter (kernels)|.local/share/jupyter|||;|keep
vscode server|.vscode-server|||;|keep
EOF
)

# A previous `--submit` census gives exact file counts for free. Walking the tree live
# costs ~an hour on this filesystem, so reuse it when it exists.
declare -A CENSUS=()
CENSUS_FILE=""
CENSUS_AGE=""
if [ "${USE_CENSUS:-1}" = 1 ]; then
    CENSUS_FILE=$(ls -t "$HOME"/ubelix-inode-census-*.txt 2>/dev/null | head -n1)
    if [ -n "$CENSUS_FILE" ] && grep -q 'directories by file count' "$CENSUS_FILE" 2>/dev/null; then
        while read -r n p; do
            case "$p" in "$HOME"*) CENSUS["$p"]="$n" ;; esac
        done < <(awk '/directories by file count/,0' "$CENSUS_FILE" |
                 awk 'NF == 2 && $1 ~ /^[0-9]+$/ { print $1, $2 }')
        CENSUS_AGE=$(( ( $(date +%s) - $(stat -c %Y "$CENSUS_FILE" 2>/dev/null || echo 0) ) / 86400 ))
    else
        CENSUS_FILE=""
    fi
fi

# Measure a directory. Echoes "files<TAB>size".
# File count comes from the census when available (exact, instant); otherwise from a
# time-budgeted du, which may not finish.
measure() {
    local d="$1" f s
    f="${CENSUS[$d]:-}"
    [ -n "$f" ] || f=$(timeout "$BUDGET" du -s --inodes -- "$d" 2>/dev/null | awk '{print $1}')
    s=$(timeout "$BUDGET" du -sh -- "$d" 2>/dev/null | awk '{print $1}')
    printf '%s\t%s' "${f:-?}" "${s:-?}"
}

# Top-level project directories in $HOME. These are invisible to a cache-only view, and
# on a real account they are often the largest single consumer.
project_dirs() {
    if [ -n "$CENSUS_FILE" ]; then
        for p in "${!CENSUS[@]}"; do
            case "${p#$HOME/}" in
                .*|*/*) continue ;;                 # dotfiles and anything nested
                "$p")   continue ;;
            esac
            [ -d "$p" ] || continue
            printf '%s\t%s\n' "${CENSUS[$p]}" "$p"
        done | sort -rn
    else
        for p in "$HOME"/*/; do
            p="${p%/}"; [ -d "$p" ] || continue
            printf '%s\t%s\n' "$(timeout "$BUDGET" du -s --inodes -- "$p" 2>/dev/null | awk '{print $1+0}')" "$p"
        done | sort -rn
    fi
}

human_int() { awk -v n="$1" 'BEGIN { if (n == "?") { print "?" } else printf "%'"'"'d", n }' 2>/dev/null || echo "$1"; }

# --------------------------------------------------------------------- submit

# A free account/partition/QoS for the census, read from live state rather than written
# down (AGENTS.md rule 2). The default partition, a free account (gratis first; never
# paygo, which bills), and a QoS that partition accepts and that allows two hours.
pick_census_triple() {
    local part acct q
    have sinfo || return 1
    part=$(part_lines | sed -n 's/.*PartitionName=\([^ ]*\).*Default=YES.*/\1/p' | head -n1)
    [ -n "$part" ] || return 1
    for acct in gratis $(user_accounts | grep -vx gratis); do
        [ "$acct" = paygo ] && continue
        for q in $(assoc_lines | awk -F'|' -v a="$acct" '$1 == a { print $2 }' | tr ',' ' '); do
            printf '%s\n' "$(part_field "$part" AllowQos)" | tr ',' '\n' | grep -qx "$q" || continue
            local lim; lim=$(effective_time_limit "$part" "$q")
            [ "$lim" -lt 0 ] || [ "$lim" -ge 7200 ] || continue
            printf '%s %s %s\n' "$acct" "$part" "$q"; return 0
        done
    done
    return 1
}

if [ "$MODE" = submit ]; then
    read -r C_ACCT C_PART C_QOS <<< "$(pick_census_triple)"
    if [ -z "${C_QOS:-}" ]; then
        echo "no free account/QoS on the default partition allows a 2-hour job;" >&2
        echo "run ubelix-facts.sh and submit the census by hand." >&2
        exit 1
    fi
    echo "census job: account=$C_ACCT partition=$C_PART qos=$C_QOS"
    JOB="$HOME/.ubelix-inode-scan.sh"
    cat > "$JOB" <<EOF
#!/bin/bash
#SBATCH --job-name=inode-census
#SBATCH --account=$C_ACCT
#SBATCH --partition=$C_PART
#SBATCH --qos=$C_QOS
#SBATCH --time=02:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=2G
#SBATCH --output=$HOME/ubelix-inode-census-%j.txt
#SBATCH --error=$HOME/ubelix-inode-census-%j.err

# A full inode census of \$HOME. Too slow for a login node, ordinary for a batch job.
set -uo pipefail
echo "inode census of \$HOME  —  \$(date -Is)"
echo
quota 2>/dev/null
echo
echo "=== directories by file count (depth 3) ==="
# sed, not head: head closes the pipe after N lines, sort dies on SIGPIPE, and with
# pipefail the whole job exits 141 despite having produced a perfectly good report.
du --inodes -d3 "\$HOME" 2>/dev/null | sort -rn | sed -n '1,120p'
EOF
    chmod +x "$JOB"
    echo "wrote $JOB"
    if [ -x "$HERE/sbatch-preflight.sh" ]; then
        "$HERE/sbatch-preflight.sh" "$JOB" || { echo "preflight failed; not submitting." >&2; exit 1; }
    fi
    sbatch --comment=ubelix-agent "$JOB"
    echo
    echo "Results land in $HOME/ubelix-inode-census-<jobid>.txt"
    echo "Check with: squeue --me"
    exit 0
fi

# ------------------------------------------------------------------- relocate

emit_relocations() {
    local name rel var reclaim target policy d seen=""
    echo "# Regenerable caches only. Add to ~/.bashrc, then open a new shell."
    echo "mkdir -p $SCRATCH/.cache"
    while IFS='|' read -r name rel var reclaim target policy; do
        [ "$policy" = scratch ] || continue
        [ -n "$var" ] || continue
        d="$HOME/$rel"
        [ -e "$d" ] || continue
        # Already pointed somewhere other than $HOME? Nothing to do.
        [ -n "${!var:-}" ] && [ "${!var#$HOME}" = "${!var}" ] && continue
        case " $seen " in *" $var "*) continue ;; esac
        seen="$seen $var"
        printf 'export %s=%s\n' "$var" "$SCRATCH/.cache/$target"
    done <<< "$CACHES"
    cat <<'EOF'

# Scratch is purged after 30 days idle. That is fine for caches — they regenerate.
# It is NOT fine for environments or data: never point CONDA_ENVS_DIRS, a venv, or
# anything you cannot rebuild at scratch. Those belong in /storage/research/<project>.
EOF
}

if [ "$MODE" = relocate ]; then
    emit_relocations
    exit 0
fi

# --------------------------------------------------------------------- report

section "QUOTA"
if have quota; then quota 2>/dev/null; else note 'quota command unavailable'; fi
note 'The FILE COUNT column is usually the one that runs out first.'
if [ -n "$CENSUS_FILE" ]; then
    note "File counts below are exact, from ${CENSUS_FILE/#$HOME/\~} (${CENSUS_AGE}d old)."
else
    note 'No census found — file counts are time-budgeted and may read "?".'
    note 'Run: ubelix-cleanup.sh --submit   (a full walk takes ~1h, hence the batch job)'
fi

section "REGENERABLE CACHES  (safe to purge and to relocate)"
printf '%-18s %-26s %10s %8s  %s\n' 'WHAT' 'PATH' 'FILES' 'SIZE' 'RECLAIM WITH'
slow=0
while IFS='|' read -r name rel var reclaim target policy; do
    [ "$policy" = scratch ] || continue
    d="$HOME/$rel"; [ -e "$d" ] || continue
    IFS=$'\t' read -r files size <<< "$(measure "$d")"
    [ "$files" = "?" ] && slow=1
    printf '%-18s %-26s %10s %8s  %s\n' \
        "$name" "~/$rel" "$(human_int "$files")" "$size" "${reclaim:-—}"
done <<< "$CACHES"

section "NOT CACHE  (real data — move it, never purge it, never point it at scratch)"
printf '%-18s %-26s %10s %8s  %s\n' 'WHAT' 'PATH' 'FILES' 'SIZE' 'WHERE IT BELONGS'
while IFS='|' read -r name rel var reclaim target policy; do
    case "$policy" in scratch) continue ;; esac
    d="$HOME/$rel"; [ -e "$d" ] || continue
    IFS=$'\t' read -r files size <<< "$(measure "$d")"
    [ "$files" = "?" ] && slow=1
    case "$policy" in
        workspace) where='/storage/research/<project>' ;;
        *)         where='leave in $HOME' ;;
    esac
    printf '%-18s %-26s %10s %8s  %s\n' \
        "$name" "~/$rel" "$(human_int "$files")" "$size" "$where"
done <<< "$CACHES"

section "PROJECT DIRECTORIES IN \$HOME  (often the real problem)"
printf '%10s  %s\n' 'FILES' 'PATH'
pd=$(project_dirs | head -12)
if [ -n "$pd" ]; then
    while IFS=$'\t' read -r n p; do
        [ "${n:-0}" -gt 0 ] || continue
        printf '%10s  %s\n' "$(human_int "$n")" "~/$(basename -- "$p")"
    done <<< "$pd"
    note 'Code, data and checkpoints under $HOME count against the same 1M file quota.'
    note 'Move active projects to /storage/research/<project> and symlink if you like.'
else
    note 'none found'
fi

if [ "$slow" = 1 ]; then
    echo
    if [ -n "$CENSUS_FILE" ]; then
        note "'?' in SIZE means du exceeded ${BUDGET}s; file counts above are exact."
    else
        note "'?' means the measurement exceeded ${BUDGET}s — GPFS is slow at tree walks."
        note "Raise it with --budget 30, or get exact counts with --submit."
    fi
fi

section "HOW TO FIX IT — this script changes nothing, you run these"

cat <<'EOF'
The order matters. Purging AFTER redirecting empties the new location and leaves the old
one exactly as full as it was.

STEP 1 — purge, while the tools still point at $HOME
EOF
cat <<'EOF'
  pip cache purge
  uv cache clean
  conda clean --all              # after: module load Anaconda3 && eval "$(conda shell.bash hook)"
  apptainer cache clean
  npm cache clean --force
EOF

echo
echo "STEP 2 — redirect future writes (add to ~/.bashrc, then open a new shell)"
echo
emit_relocations

cat <<EOF

STEP 3 — confirm the old locations are actually empty
EOF
cat <<'EOF'
  quota                                  # the file count should have dropped
  ubelix-cleanup.sh                      # re-run this report
EOF
note 'Neither step alone is enough: purging without redirecting means it refills, and'
note 'redirecting without purging leaves the old copy consuming your inodes forever.'

section "MOVING ENVIRONMENTS OUT OF \$HOME"
cat <<'EOF'
  Environments are not relocatable in place — activate scripts hardcode their path.
  Recreate them at the new location and delete the old one:

    conda create -p /storage/research/<project>/envs/<name> python=3.11
    python -m venv /storage/research/<project>/envs/<name>
    uv venv        /storage/research/<project>/envs/<name>

  ~/.vscode-server holds VS Code's server and extensions. Large in file count, but it
  is rebuilt on next connect — deleting a stale server version is safe.
EOF

section "NEXT"
cat <<'EOF'
  ubelix-cleanup.sh --relocate    just the export lines
  ubelix-cleanup.sh --submit      exact inode census as a batch job (~1h, then reused)
EOF

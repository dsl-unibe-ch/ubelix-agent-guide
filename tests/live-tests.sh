#!/usr/bin/env bash
# live-tests.sh — check preflight's verdict against Slurm's own.
#
# For each case, `sbatch --test-only` is asked whether it would accept the request, and
# sbatch-preflight.sh is asked the same thing. They must agree. --test-only never queues
# or runs anything, so this costs nothing even on a billed account.
#
# Cases are built from YOUR live entitlements, not from hardcoded cluster configuration —
# if you hold no paygo account the paid cases are skipped rather than failing.
#
#   tests/live-tests.sh
#
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/.." && pwd)
# shellcheck source=../skills/ubelix/bin/_ubelix_lib.sh
. "$REPO/bin/_ubelix_lib.sh"

have sbatch || { echo "no Slurm client — run this on UBELIX." >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ubelix-live.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
# Preflight now checks the *working directory*, so run from somewhere shared or every
# case fails on that instead of on what it is meant to test.
cd "$HOME" || exit 1

PASS=0; FAIL=0; SKIP=0

check() {
    local name="$1"; shift
    local slurm preflight
    if sbatch --test-only --wrap=true "$@" 2>&1 | grep -q '^sbatch: Job'; then
        slurm=ACCEPT; else slurm=reject; fi
    { echo '#!/bin/bash'; printf '#SBATCH %s\n' "$@"; echo true; } > "$WORK/job.sh"
    if "$REPO/bin/sbatch-preflight.sh" "$WORK/job.sh" >/dev/null 2>&1; then
        preflight=ACCEPT; else preflight=reject; fi
    if [ "$slurm" = "$preflight" ]; then
        PASS=$((PASS+1))
        printf '  %-40s %s\n' "$name" "$slurm"
    else
        FAIL=$((FAIL+1))
        printf '  %-40s slurm=%s preflight=%s   MISMATCH\n' "$name" "$slurm" "$preflight"
    fi
}

skip() { SKIP=$((SKIP+1)); printf '  %-40s skipped (%s)\n' "$1" "$2"; }

have_qos() { user_qos | grep -qx "$1"; }
have_acct() { user_accounts | grep -qx "$1"; }

# Emit the --account (and --wckey when billed) that actually grants a QoS. Getting this
# wrong makes a test agree for the wrong reason: both sides reject on the account, and
# whatever the case was meant to probe never gets exercised.
acct_args() {
    local q="$1" a
    a=$(accounts_for_qos "$q" | grep -vx paygo | head -n1)
    if [ -n "$a" ]; then printf -- '--account=%s' "$a"; return 0; fi
    a=$(accounts_for_qos "$q" | head -n1)
    [ -n "$a" ] || return 1
    if [ "$a" = paygo ]; then
        local w; w=$(swckeys 2>/dev/null | grep -vx noop | head -n1)
        [ -n "$w" ] || return 1
        printf -- '--account=paygo --wckey=%s' "$w"; return 0
    fi
    printf -- '--account=%s' "$a"
}

BASE="--nodes=1 --ntasks=1 --cpus-per-task=1 --mem=1G"

echo "free CPU"
if have_qos job_gratis; then
    # shellcheck disable=SC2086
    check "baseline, everything in range" --account=gratis --partition=epyc2 --qos=job_gratis --time=01:00:00 $BASE
else
    skip "baseline" "no job_gratis"
fi

echo "QoS TRES caps must be enforced on TOTAL resources"
if have_qos job_debug; then
    cpu_cap=$(qos_cap job_debug cpu)
    mem_cap=$(qos_cap job_debug mem)
    node_cap=$(qos_cap job_debug node)
    [ -n "$cpu_cap" ] && check "cpus over the per-user cap" \
        --account=gratis --partition=epyc2 --qos=job_debug --time=00:10:00 \
        --nodes=1 --ntasks=1 --cpus-per-task=$(( cpu_cap * 3 )) --mem=1G
    [ -n "$mem_cap" ] && check "memory over the per-user cap" \
        --account=gratis --partition=epyc2 --qos=job_debug --time=00:10:00 \
        --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=$(( $(mem_to_mb "$mem_cap") * 3 ))M
    [ -n "$node_cap" ] && check "nodes over the per-user cap" \
        --account=gratis --partition=epyc2 --qos=job_debug --time=00:10:00 \
        --nodes=$(( node_cap * 2 )) --ntasks=$(( node_cap * 2 )) --cpus-per-task=1 --mem=1G
    # Zero-day day-syntax: 0-12:00 is twelve hours, well past a short debug QoS.
    # shellcheck disable=SC2086
    check "0-12:00 is 12h, not 12min" \
        --account=gratis --partition=epyc2 --qos=job_debug --time=0-12:00 $BASE
else
    skip "TRES caps" "no job_debug"
fi

echo "PartitionTimeLimit lets a QoS exceed the partition ceiling"
WCKEY=$(swckeys 2>/dev/null | grep -vx noop | head -n1)
if have_acct paygo && [ -n "$WCKEY" ] && have_qos job_cpu_long; then
    part_max=$(slurm_time_secs "$(part_field epyc2 MaxTime)")
    over=$(( part_max / 86400 + 1 ))
    # shellcheck disable=SC2086
    check "over partition limit, QoS has the flag" \
        --account=paygo --wckey="$WCKEY" --partition=epyc2 --qos=job_cpu_long \
        --time=${over}-00:00:00 $BASE
    # shellcheck disable=SC2086
    check "same request, QoS without the flag" \
        --account=paygo --wckey="$WCKEY" --partition=epyc2 --qos=job_cpu \
        --time=${over}-00:00:00 $BASE
    long_max=$(( $(slurm_time_secs "$(qos_field job_cpu_long 2)") / 86400 + 1 ))
    # shellcheck disable=SC2086
    check "past the QoS's own MaxWall" \
        --account=paygo --wckey="$WCKEY" --partition=epyc2 --qos=job_cpu_long \
        --time=${long_max}-00:00:00 $BASE
else
    skip "PartitionTimeLimit" "needs paygo + a wckey + job_cpu_long"
fi

echo "memory grammar must agree with Slurm"
if have_qos job_gratis; then
    for m in 4GB 8g 4096K; do
        check "valid --mem=$m" --account=gratis --partition=epyc2 --qos=job_gratis \
            --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem="$m"
    done
    for m in abc 4.5G 4GiB 4X -1G; do
        check "malformed --mem=$m" --account=gratis --partition=epyc2 --qos=job_gratis \
            --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem="$m"
    done
    # The dangerous case: a B-suffixed value large enough to breach the QoS cap. Read as
    # megabytes it looks tiny and sails through.
    if have_qos job_debug && [ -n "$(qos_cap job_debug mem)" ]; then
        big=$(( $(mem_to_mb "$(qos_cap job_debug mem)") / 1024 * 3 ))
        check "B-suffixed value over the cap" --account=gratis --partition=epyc2 \
            --qos=job_debug --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 \
            --mem="${big}GB"
    fi
else
    skip "memory grammar" "no job_gratis"
fi

echo "--mem=0 means ALL node memory, so a memory cap must still be honoured"
# Find, from live data, a QoS with a finite memory cap that a whole node would breach,
# and one with no cap at all. Nothing here is hardcoded to today's configuration.
capped=""; uncapped=""
for q in $(user_qos); do
    for p in epyc2 bdw; do
        partition_exists "$p" || continue
        printf '%s\n' "$(part_field "$p" AllowQos)" | tr ',' '\n' | grep -qx "$q" || continue
        c=$(qos_cap "$q" mem); nodemem=$(partition_min_mem "$p")
        [ "${nodemem:-0}" -gt 0 ] || continue
        if [ -z "$c" ] && [ -z "$uncapped" ]; then
            uncapped="$q $p"
        elif [ -n "$c" ] && [ -z "$capped" ] && [ "$nodemem" -gt "$(mem_to_mb "$c")" ]; then
            capped="$q $p"
        fi
    done
done

if [ -n "$capped" ]; then
    # shellcheck disable=SC2086
    set -- $capped; q=$1; p=$2
    if AA=$(acct_args "$q"); then
        for z in 0 00 0M 0G 0GB; do
            # shellcheck disable=SC2086
            check "--mem=$z under capped $q" $AA --partition="$p" --qos="$q" \
                --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem="$z"
        done
        node_cap=$(qos_cap "$q" node)
        if [ -z "$node_cap" ] || [ "$node_cap" -ge 2 ]; then
            # shellcheck disable=SC2086
            check "--mem=0 on 2 nodes under capped $q" $AA --partition="$p" \
                --qos="$q" --time=00:10:00 --nodes=2 --ntasks=2 --cpus-per-task=1 --mem=0
        fi
    else
        skip "--mem=0 vs a cap" "no usable account grants $q"
    fi
else
    skip "--mem=0 vs a cap" "no QoS with a memory cap a whole node would exceed"
fi

if [ -n "$uncapped" ]; then
    # shellcheck disable=SC2086
    set -- $uncapped; q=$1; p=$2
    if AA=$(acct_args "$q"); then
        # shellcheck disable=SC2086
        check "--mem=0 under uncapped $q" $AA --partition="$p" --qos="$q" \
            --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=0
    else
        skip "--mem=0 without a cap" "no usable account grants $q"
    fi
else
    skip "--mem=0 without a cap" "no reachable QoS lacks a memory cap"
fi

echo "MaxTRESRunMinsPU budgets resource x TIME, not just size"
# Find a QoS with a run-minutes budget and build a request that is inside every size cap
# but breaches the budget purely by being long.
# The memory figure must breach the budget at full wall time yet still FIT ON A NODE —
# otherwise the short-walltime control case gets rejected on node capacity instead, and
# agrees for the wrong reason. A QoS with a very large budget yields an impossible figure,
# so keep looking until one produces a usable number.
rmq=""; RM_GB=0
for q in $(user_qos); do
    rm_mem=$(qos_runmins "$q" mem); [ -n "$rm_mem" ] || continue
    for p in epyc2 bdw; do
        partition_exists "$p" || continue
        printf '%s\n' "$(part_field "$p" AllowQos)" | tr ',' '\n' | grep -qx "$q" || continue
        lim=$(effective_time_limit "$p" "$q"); [ "$lim" -gt 0 ] || continue
        mins=$(( lim / 60 )); [ "$mins" -gt 0 ] || continue
        gb=$(( $(mem_to_mb "$rm_mem") / mins / 1024 * 2 + 1 ))
        nodegb=$(( $(partition_max_mem "$p") / 1024 ))
        [ "$gb" -gt 0 ] && [ "$gb" -le "$nodegb" ] || continue
        rmq="$q $p $lim"; RM_GB=$gb; break 2
    done
done
if [ -n "$rmq" ]; then
    # shellcheck disable=SC2086
    set -- $rmq; q=$1; p=$2; lim=$3
    if AA=$(acct_args "$q"); then
        # shellcheck disable=SC2086
        check "memory x full walltime over the budget" $AA --partition="$p" --qos="$q" \
            --time="$(secs_to_human "$lim")" --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=${RM_GB}G
        # Identical memory, short job: the budget is resource x TIME, so this must pass.
        # shellcheck disable=SC2086
        check "same memory, short walltime" $AA --partition="$p" --qos="$q" \
            --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=${RM_GB}G
    else
        skip "run-minutes budget" "no usable account grants $q"
    fi
else
    skip "run-minutes budget" "no QoS budget yields a node-feasible test size"
fi

echo "an ask no single node can hold must fail, not warn"
if have_qos job_gratis; then
    maxc=$(partition_max_cpus epyc2); maxm=$(partition_max_mem epyc2)
    # Keep --time short so the run-minutes budget does not bind and mask the node check.
    [ "$maxc" -gt 0 ] && check "cpus beyond the largest node" \
        --account=gratis --partition=epyc2 --qos=job_gratis --time=00:05:00 \
        --nodes=1 --ntasks=1 --cpus-per-task=$(( maxc + 1 )) --mem=1G
    [ "$maxm" -gt 0 ] && check "memory beyond the largest node" \
        --account=gratis --partition=epyc2 --qos=job_gratis --time=00:05:00 \
        --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=$(( maxm + 1024 ))M
else
    skip "node-config limits" "no job_gratis"
fi

echo "a GPU partition needs a typed GPU request, alone or in a --partition list"
if have_qos job_gratis && partition_exists gpu; then
    check "gpu partition, no GPU request" --account=gratis --partition=gpu --qos=job_gratis \
        --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=1G
    check "--partition=epyc2,gpu, no GPU request" --account=gratis --partition=epyc2,gpu \
        --qos=job_gratis --time=00:10:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=1G
else
    skip "GPU partition without a GPU request" "needs job_gratis and gpu"
fi
_t=$(partition_gpu_types gpu-invest | head -n1)
if have_qos job_gpu_preemptable && partition_exists gpu-invest && partition_exists gpu \
   && [ -n "$_t" ]; then
    check "--partition=gpu-invest,gpu with a GPU" --account=gratis --partition=gpu-invest,gpu \
        --qos=job_gpu_preemptable --gres=gpu:$_t:1 --time=00:10:00 --nodes=1 --ntasks=1 \
        --cpus-per-task=1 --mem=1G
else
    skip "GPU partition list" "needs job_gpu_preemptable, gpu and gpu-invest"
fi

echo "malformed resource counts must be rejected, valid ranges must not"
if have_qos job_gratis; then
    BASE_P="--account=gratis --partition=epyc2 --qos=job_gratis --time=00:10:00 --mem=1G"
    # shellcheck disable=SC2086
    check "--nodes=abc"         $BASE_P --nodes=abc --ntasks=1 --cpus-per-task=1
    # shellcheck disable=SC2086
    check "--ntasks=abc"        $BASE_P --nodes=1 --ntasks=abc --cpus-per-task=1
    # shellcheck disable=SC2086
    check "--cpus-per-task=abc" $BASE_P --nodes=1 --ntasks=1 --cpus-per-task=abc
    # shellcheck disable=SC2086
    check "--nodes=1-2 is a legal range" $BASE_P --nodes=1-2 --ntasks=1 --cpus-per-task=1
else
    skip "resource counts" "no job_gratis"
fi

echo "GPU caps count total GPUs, not per node"
if have_qos job_gpu_preemptable; then
    # Pick a type whose cap is >= 2, so "cap per node x 2 nodes" is genuinely over it.
    gtype=""; cap=""
    for t in $(partition_gpu_types gpu-invest); do
        c=$(qos_gpu_cap job_gpu_preemptable "$t")
        if [ -n "$c" ] && [ "$c" -ge 2 ]; then gtype="$t"; cap="$c"; break; fi
    done
    if [ -n "$gtype" ]; then
        check "within cap on one node" \
            --account=gratis --partition=gpu-invest --qos=job_gpu_preemptable \
            --time=01:00:00 --nodes=1 --ntasks=1 --cpus-per-task=2 --mem=8G \
            --gres=gpu:"$gtype":1
        check "per-node value x nodes exceeds cap" \
            --account=gratis --partition=gpu-invest --qos=job_gpu_preemptable \
            --time=01:00:00 --nodes=2 --ntasks=2 --cpus-per-task=2 --mem=8G \
            --gres=gpu:"$gtype":"$cap"
        # Malformed GRES: every one of these was previously coerced to count 0 and passed.
        for bad in "gpu:$gtype:abc" "gpu::2" "gpu:$gtype:0" "gpu:$gtype:-1" "gpu:$gtype:1:extra"; do
            check "malformed --gres=$bad" \
                --account=gratis --partition=gpu-invest --qos=job_gpu_preemptable \
                --time=01:00:00 --nodes=1 --ntasks=1 --cpus-per-task=2 --mem=8G --gres="$bad"
        done
        # --gres is per node, so more nodes never satisfy an oversized per-node ask.
        pernode=$(partition_gpu_per_node gpu-invest "$gtype")
        if [ "$pernode" -gt 0 ]; then
            check "per-node ask beyond one node's hardware" \
                --account=gratis --partition=gpu-invest --qos=job_gpu_preemptable \
                --time=01:00:00 --nodes=2 --ntasks=2 --cpus-per-task=2 --mem=8G \
                --gres=gpu:"$gtype":$(( pernode + 1 ))
        fi
    else
        skip "GPU caps" "no usable gpu type/cap on gpu-invest"
    fi
else
    skip "GPU caps" "no job_gpu_preemptable"
fi

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%s%d matched, %d skipped.%s\n' "${C_GRN:-}" "$PASS" "$SKIP" "${C_OFF:-}"
    exit 0
else
    printf '%s%d matched, %d MISMATCHED, %d skipped.%s\n' "${C_RED:-}" "$PASS" "$FAIL" "$SKIP" "${C_OFF:-}"
    exit 1
fi

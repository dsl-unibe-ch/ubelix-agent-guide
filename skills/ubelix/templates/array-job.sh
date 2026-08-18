#!/bin/bash
# Job array on UBELIX — one task per input, scheduled independently.
# Prefer this over submitting N separate jobs in a loop: the scheduler handles it better
# and you throttle concurrency with one flag.
#
# Validate before submitting:  sbatch-preflight.sh array-job.sh
#
#SBATCH --job-name=my-array
#SBATCH --account=gratis
#SBATCH --partition=epyc2
#SBATCH --qos=job_gratis
#SBATCH --array=0-99%10
#SBATCH --time=01:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=4
#SBATCH --mem-per-cpu=4G
#SBATCH --output=slurm-%x-%A_%a.out
#SBATCH --error=slurm-%x-%A_%a.err
#
# %A is the array job id, %a the task index — use both or the tasks overwrite each other.
# The %10 suffix caps concurrent tasks. Without it you can flood the queue and tank your
# fair-share priority for everything else you run.
# Check the array size ceiling: scontrol show config | grep MaxArraySize

set -euo pipefail

# Notifications on an array default to one message for the whole thing, not one per task
# — see array_mode in `ubelix-notify.sh config`. Uncomment:
# source ~/.local/bin/notify-hook.sh

module purge
module load Python/3.11.3-GCCcore-12.3.0

INPUTS=(/storage/research/myproject/inputs/*.nc)
INPUT="${INPUTS[$SLURM_ARRAY_TASK_ID]}"

WORK="/scratch/network/users/$USER/$SLURM_JOB_NAME/$SLURM_ARRAY_TASK_ID"
mkdir -p "$WORK"

echo "task $SLURM_ARRAY_TASK_ID/$SLURM_ARRAY_TASK_MAX on $(hostname): $INPUT"

python process.py --input "$INPUT" --outdir "$WORK"

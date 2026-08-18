#!/bin/bash
# CPU batch job on UBELIX. Free tier: account=gratis, qos=job_gratis.
# Validate before submitting:  sbatch-preflight.sh cpu-job.sh
#
#SBATCH --job-name=my-cpu-job
#SBATCH --account=gratis
#SBATCH --partition=epyc2
#SBATCH --qos=job_gratis
#SBATCH --time=04:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem-per-cpu=4G
#SBATCH --output=slurm-%x-%j.out
#SBATCH --error=slurm-%x-%j.err
#
# To keep logs in a subdirectory instead, use --output=logs/%x-%j.out AND create it
# first — Slurm will not, and the job dies on the spot if the directory is missing.

set -euo pipefail

# Be told when this starts and finishes. Configure once with `ubelix-notify.sh setup`,
# then submit with `ubelix-notify.sh submit cpu-job.sh` so the OOM/scancel cases are
# covered too. Uncomment:
# source ~/.local/bin/notify-hook.sh

# Fail loudly rather than inheriting a half-configured login shell.
module purge
module load Python/3.11.3-GCCcore-12.3.0     # verify with: module spider Python

# Keep the environment off $HOME — the 1M file quota is the one that bites.
WORK="${WORK:-/scratch/network/users/$USER/$SLURM_JOB_NAME}"
mkdir -p "$WORK"

echo "job $SLURM_JOB_ID on $(hostname) — ${SLURM_CPUS_PER_TASK:-1} cpus, work dir $WORK"

# Match your threading to the allocation, or you will oversubscribe the node.
export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

srun python my_script.py --workdir "$WORK"

echo "done at $(date -Is)"

#!/bin/bash
# GPU batch job on UBELIX, free tier via idle investor capacity.
#
# Partition and QoS are a matched pair and are NOT interchangeable:
#   gpu-invest + job_gpu_preemptable   free, may be preempted and requeued
#   gpu        + job_gpu               billed (needs account=paygo + --wckey)
#   gpu        + job_gratis            free tier, tighter GPU caps
# Check your own caps with `sqos` — they differ per GPU type.
#
# Validate before submitting:  sbatch-preflight.sh gpu-job.sh
#
#SBATCH --job-name=my-gpu-job
#SBATCH --account=gratis
#SBATCH --partition=gpu-invest
#SBATCH --qos=job_gpu_preemptable
#SBATCH --gres=gpu:rtx4090:1
#SBATCH --time=12:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=8
#SBATCH --mem=64G
#SBATCH --requeue
#SBATCH --output=slurm-%x-%j.out
#SBATCH --error=slurm-%x-%j.err
#
# --mem is not optional here: the GPU partitions set DefMemPerCPU=2020, so leaving it
# out silently gives this job ~16 GB total and it dies in the dataloader.
#
# --requeue is deliberate: a preemptable job restarts FROM THE BEGINNING when preempted.
# Checkpoint, or use --no-requeue and accept losing the work.

set -euo pipefail

module purge
module load CUDA                              # verify with: module spider CUDA

WORK="${WORK:-/scratch/network/users/$USER/$SLURM_JOB_NAME}"
mkdir -p "$WORK"

echo "job $SLURM_JOB_ID on $(hostname)"
nvidia-smi --query-gpu=index,name,memory.total --format=csv

export OMP_NUM_THREADS="${SLURM_CPUS_PER_TASK:-1}"

# Call the program directly. Do NOT wrap it in `srun --gres=...`: the allocation already
# holds the GPUs, and re-requesting them fails with
#   srun: error: Unable to create step ...: Invalid generic resource (gres) specification
python train.py --workdir "$WORK" --checkpoint-dir "$WORK/ckpt"

echo "done at $(date -Is)"

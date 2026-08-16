#!/bin/bash
# Two-minute smoke test: proves submission works and shows what a job actually sees.
# Costs nothing (gratis/job_gratis on the default CPU partition).
#
#   sbatch-preflight.sh smoke-test.sh && sbatch smoke-test.sh
#   sacct -j <id> --format=JobID,State,Elapsed,MaxRSS
#
#SBATCH --job-name=ubelix-smoke
#SBATCH --account=gratis
#SBATCH --partition=epyc2
#SBATCH --qos=job_gratis
#SBATCH --time=00:02:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=2
#SBATCH --mem-per-cpu=1G
#SBATCH --output=slurm-%x-%j.out
#SBATCH --error=slurm-%x-%j.err

set -euo pipefail

echo "host          $(hostname)"
echo "job           $SLURM_JOB_ID"
echo "partition     $SLURM_JOB_PARTITION"
echo "qos           ${SLURM_JOB_QOS:-?}"
echo "account       ${SLURM_JOB_ACCOUNT:-?}"
echo "cpus on node  $SLURM_CPUS_ON_NODE"
echo "cpus per task ${SLURM_CPUS_PER_TASK:-?}"
echo "submit dir    $SLURM_SUBMIT_DIR"
echo "node scratch  $(ls -d /scratch/local 2>/dev/null || echo unavailable)"
echo
echo "--- modules visible ---"
module --terse avail 2>&1 | head -n 5
echo
echo "--- quota ---"
quota 2>/dev/null || echo "quota unavailable on compute nodes"
echo
echo "smoke test OK at $(date -Is)"

#!/bin/bash
# Build an Apptainer image from a .def file, as a batch job.
# Validate before submitting:  sbatch-preflight.sh build-container.sh
#
# Usage:  sbatch build-container.sh <image.def> <output.sif>
#         sbatch build-container.sh recipe.def /storage/research/<project>/containers/app.sif
#
# Submit from the directory the def file's %files paths are relative to (usually the
# project root), or set BUILD_CONTEXT explicitly.
#
#SBATCH --job-name=apptainer-build
#SBATCH --account=gratis
#SBATCH --partition=epyc2
#SBATCH --qos=job_gratis
#SBATCH --time=04:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=6
#SBATCH --mem=24G
#SBATCH --output=slurm-%x-%j.out
#SBATCH --error=slurm-%x-%j.err
#
# epyc2/job_gratis is not preemptable. Do not "save time" by moving a multi-hour
# build to cpu-invest/job_cpu_preemptable — a preemption 50 minutes into a build
# costs more than the queue wait it avoided.

set -euo pipefail

DEF="${1:-${APPTAINER_DEF:-}}"
SIF="${2:-${APPTAINER_SIF:-}}"

[ -n "$DEF" ] && [ -n "$SIF" ] || {
    echo "usage: sbatch $0 <image.def> <output.sif>" >&2
    exit 2
}
[ -f "$DEF" ] || { echo "ERROR: definition file not found: $DEF" >&2; exit 2; }

DEF=$(readlink -f "$DEF")
mkdir -p "$(dirname "$SIF")"
SIF="$(cd "$(dirname "$SIF")" && pwd)/$(basename "$SIF")"

# --- Why this script exists --------------------------------------------------
# A build unpacks the whole container filesystem — tens of thousands of small
# files — into APPTAINER_TMPDIR, and caches every pulled layer in
# APPTAINER_CACHEDIR. Both default to $HOME, whose ~1M FILE COUNT quota is what
# actually breaks: the build dies partway through with "no space left on device"
# or "disk quota exceeded" while `df` still shows terabytes free. Redirecting
# these two variables is the whole fix, and it must happen before `build` runs.
BUILD_SCRATCH="${BUILD_SCRATCH:-/scratch/network/users/$USER}"
export APPTAINER_TMPDIR="$BUILD_SCRATCH/apptainer/tmp/build_$SLURM_JOB_ID"
export APPTAINER_CACHEDIR="$BUILD_SCRATCH/apptainer/cache"
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"

# Stage the .sif next to its final home, not on scratch: same filesystem makes
# the final `mv` an atomic rename instead of a multi-GB copy, so a half-written
# image can never be mistaken for a finished one.
STAGE="$(dirname "$SIF")/.build_$SLURM_JOB_ID"
mkdir -p "$STAGE"

cleanup() { rm -rf "$APPTAINER_TMPDIR" "$STAGE"; }
trap cleanup EXIT

module load Apptainer 2>/dev/null || true
command -v apptainer >/dev/null || { echo "ERROR: apptainer not on PATH" >&2; exit 1; }

# Relative source paths in a %files section resolve against the working directory of the
# `apptainer build` command — NOT against the location of the def file. Get this wrong and
# the build still "succeeds": you get an image with the application silently missing. This
# is Docker's build context by another name; default it to where the job was submitted.
BUILD_CONTEXT="${BUILD_CONTEXT:-${SLURM_SUBMIT_DIR:-$PWD}}"
[ -d "$BUILD_CONTEXT" ] || { echo "ERROR: build context not a directory: $BUILD_CONTEXT" >&2; exit 2; }
cd "$BUILD_CONTEXT"

echo "job $SLURM_JOB_ID on $(hostname)"
echo "  def     $DEF"
echo "  sif     $SIF"
echo "  context $BUILD_CONTEXT"
echo "  tmpdir  $APPTAINER_TMPDIR"
echo "  cache   $APPTAINER_CACHEDIR"

# --fakeroot DOES work on UBELIX — user namespaces are enabled. It is what lets
# %post run apt-get/pip as root. Drop it only for a def file that needs nothing
# privileged.
apptainer build --fakeroot "$STAGE/$(basename "$SIF")" "$DEF"

# Replace in place only after a clean build, so a failure leaves the previous
# image untouched and still serving.
mv -f "$STAGE/$(basename "$SIF")" "$SIF"

echo "built $SIF ($(du -h "$SIF" | cut -f1)) at $(date -Is)"

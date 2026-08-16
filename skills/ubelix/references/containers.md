# Apptainer on UBELIX

Apptainer (the former Singularity) is the container runtime. Docker is not available and
never will be — it needs root. `apptainer` and `singularity` both work as commands.

## Running

```bash
apptainer exec image.sif python script.py      # one command
apptainer shell image.sif                      # interactive
apptainer run image.sif                        # the image's own entrypoint
```

Two flags matter more than all the others:

```bash
apptainer exec --nv --bind /storage:/storage image.sif python train.py
```

- **`--nv`** — expose the NVIDIA driver. Without it the container has no GPU, no matter
  what `--gres` you requested.
- **`--bind`** — Apptainer binds `$HOME` and the current directory automatically, and
  nothing else. `/storage`, `/scratch` and workspaces are invisible until you bind them.

Bind syntax is `--bind <host>:<container>`, repeatable:

```bash
apptainer exec --nv \
    --bind /storage:/storage \
    --bind "$PWD:/work" \
    --bind /scratch/network/users/$USER:/scratch \
    image.sif python /work/train.py
```

Binding a path onto itself (`--bind /storage:/storage`) keeps absolute paths valid on both
sides, which saves a lot of confusion.

## In a job script

```bash
#!/bin/bash
#SBATCH --partition=gpu-invest
#SBATCH --qos=job_gpu_preemptable
#SBATCH --account=gratis
#SBATCH --gres=gpu:rtx4090:1
#SBATCH --mem=32G
#SBATCH --time=08:00:00
#SBATCH --output=slurm-%x-%j.out

set -euo pipefail
SIF=/storage/research/<project>/containers/myimage.sif

apptainer exec --nv --bind /storage:/storage "$SIF" \
    python /storage/research/<project>/train.py
```

Do not wrap this in `srun --gres=...`; the allocation already holds the GPU.

## Cache and temp directories

Apptainer's defaults live in `$HOME` and will eat your file quota, and its temp directory
sometimes lands somewhere it cannot use — producing
`FATAL: container creation failed: mount hook function failure`.

```bash
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/.cache/apptainer
export APPTAINER_TMPDIR=/scratch/network/users/$USER/tmp
mkdir -p "$APPTAINER_CACHEDIR" "$APPTAINER_TMPDIR"
```

Set these before any `pull` or `build`.

## Getting images

```bash
apptainer pull docker://ubuntu:22.04                 # -> ubuntu_22.04.sif
apptainer pull pytorch.sif docker://pytorch/pytorch:2.3.0-cuda12.1-cudnn8-runtime
```

Only pull from sources you trust — a container runs with your permissions and sees whatever
you bind into it.

## Building

`apptainer build image.sif image.def` works for straightforward definition files. It fails
when the `%post` section needs real root:

```
FATAL: While performing build: ... %post section: exit status 1
FATAL: exec /.singularity.d/libs/fakeroot failed: a shared library is likely missing
```

`--fakeroot` is not generally usable here. When you hit this:

- build the `.sif` on a machine where you have root and copy it over, or
- use `--sandbox` (a writable directory) to iterate, then convert once it works, or
- start from a prebuilt image and layer your changes at runtime with a bind-mounted venv.

Store finished images on project storage, not in git and not in `$HOME`. A `.sif` is a
single large file, so it is cheap in inodes but expensive in bytes.

## Python inside a container

Containers usually carry their own interpreter, often under a conda prefix. Invoke it by
absolute path rather than relying on the container's `PATH`, which `apptainer exec` does
not always set the way `run` would:

```bash
apptainer exec --nv --bind /storage:/storage image.sif \
    /opt/conda/envs/<env>/bin/python script.py
```

## Debugging

```bash
apptainer inspect image.sif                    # labels and metadata
apptainer inspect --runscript image.sif        # what `run` would do
apptainer exec image.sif ls /storage           # is the bind actually there?
apptainer exec --nv image.sif nvidia-smi       # is the GPU actually there?
```

If a path is empty inside the container but populated outside, it is a missing `--bind`,
every time.

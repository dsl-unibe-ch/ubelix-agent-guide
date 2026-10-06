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

**Environment variables.** Apptainer passes your host environment in, but a variable set
with `ENV` in the image's definition wins over a host `export`. For example the
`ollama/ollama` image sets `OLLAMA_HOST=0.0.0.0:11434`, and `export OLLAMA_HOST=127.0.0.1:...`
does not change it, so the server stays exposed on every interface. Override with
`apptainer exec --env OLLAMA_HOST=127.0.0.1:<port> ...`. If an image ignores a setting you
exported, read its `%environment` (`apptainer inspect --deffile image.sif`) before debugging
the program.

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

You **can** build images here from a definition file, as an ordinary user. User namespaces
are enabled, so `--fakeroot` works and `%post` can run `apt-get`, `pip` and friends as root:

```bash
apptainer build --fakeroot image.sif image.def
```

Two things make a build different from every other apptainer command, and both are about
where its scratch space lands:

1. **A build is compute.** It unpacks a base image, runs `%post`, and squashes the result —
   minutes to hours of real CPU. Submit it; never run it on a submit node.
2. **Its temp and cache directories default to `$HOME`, and that is what kills builds.**
   Unpacking a container filesystem creates tens of thousands of small files. `$HOME` has a
   ~1M *file count* quota that is nearly always the binding one, so the build dies partway
   through with `no space left on device` or `disk quota exceeded` while `df` cheerfully
   reports terabytes free. Point both variables elsewhere *before* building:

```bash
export APPTAINER_TMPDIR=/scratch/network/users/$USER/apptainer/tmp
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/apptainer/cache
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
```

`/scratch/network/users/$USER` may not exist yet — `mkdir -p` creates it. A project
workspace works equally well and is the better choice when scratch is short on room; the
only hard requirement is that it is not `$HOME`.

A `%files` section with **relative** source paths resolves them against the working
directory of the `apptainer build` command, not against the def file's own location — the
same rule as a Docker build context. Getting this wrong does not fail loudly: the build
succeeds and hands you an image with the application missing. `cd` to the context (usually
the project root) before building, and keep the def file's paths relative to *that*.

Don't build straight onto the path the image is served from. Build into a staging directory
**on the same filesystem** as the destination and `mv` on success: the rename is atomic, a
failed build leaves the running image untouched, and you avoid copying several GB across
filesystems.

`templates/build-container.sh` is all of the above as a submittable job:

```bash
sbatch build-container.sh recipe.def /storage/research/<project>/containers/app.sif
```

When `%post` genuinely cannot be made to work under fakeroot, the fallbacks are `--sandbox`
(a writable directory) to iterate, building where you have real root and copying the `.sif`
over, or starting from a prebuilt image and layering changes at runtime with a bind-mounted
venv.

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

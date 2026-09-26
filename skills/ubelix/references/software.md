# Software and environments on UBELIX

## Lmod modules

Software is provided as modules, not system packages. You cannot `apt install`, and the
system Python is old.

```bash
module spider <name>          # find the real name of something — START HERE
module spider Python/3.11.3   # what it needs, how to load it
module avail                  # everything visible right now
module list                   # what is loaded
module purge                  # start clean
module load <exact/name>
```

**Never guess a module name.** Names are EasyBuild-style: `<Name>/<version>-<toolchain>`.
There is no `python` or `cuda` module; there is `Python/3.11.3-GCCcore-12.3.0`. Guessed
names fail with `Lmod has detected the following error: Unable to locate a modulefile`.

Modules within one toolchain generation are compatible; mixing generations (`foss-2021a`
with `GCCcore-12.3.0`) causes link errors. `module spider` shows what a given module
expects.

In job scripts, always `module purge` first and then load explicitly, so the job does not
inherit whatever happened to be loaded at submit time.

`module load Workspace` is special — it needs `HPC_WORKSPACE=<name>` set before it:

```bash
HPC_WORKSPACE=<workspace_name> module load Workspace
```

## Python environments

Both venv and conda work. Choose by need:

- **venv** — lighter, fewer files, fine when a module already provides the Python you want.
- **conda** — when you need a Python version or non-Python dependency no module provides.
  Much heavier in file count.

Either way, **put the environment somewhere other than `$HOME`.** Environments are the
usual cause of hitting the 1M file quota.

### venv on top of a module

```bash
module purge
module load Python/3.11.3-GCCcore-12.3.0

ENV=/storage/research/<project>/envs/myenv     # or /scratch/network/users/$USER/envs/myenv
python -m venv "$ENV"
source "$ENV/bin/activate"
pip install --no-cache-dir -r requirements.txt
```

`--system-site-packages` additionally exposes optimised libraries from the loaded modules —
useful for numerical stacks, at the cost of a less isolated environment.

Reactivate the same way in the job script: load the same module, then `source
"$ENV/bin/activate"`. The activate script hardcodes paths, so environments are not
relocatable.

### conda

```bash
module load Anaconda3
eval "$(conda shell.bash hook)"          # do not run `conda init`; it edits ~/.bashrc
conda create -p /storage/research/<project>/envs/myenv python=3.11
conda activate /storage/research/<project>/envs/myenv
```

Use `-p <path>` rather than `-n <name>` so the environment lands outside `$HOME`. Activate
one environment at a time. Inside a conda environment use plain `pip install` — never
`pip install --user`, which installs into `~/.local` and then leaks into every other
environment you have.

Run `conda clean --all` periodically; the package cache is large in both bytes and files.

### GPU frameworks

Match the framework build to the CUDA the driver supports. Check what is actually on the
node with `nvidia-smi` inside a GPU job, and prefer PyTorch/TensorFlow wheels built for a
CUDA version at or below that. There are also module-provided builds — `module spider
PyTorch` — which avoid the problem entirely.

Verify inside a real GPU job, not on a submit node, which has no GPU:

```bash
python -c 'import torch; print(torch.__version__, torch.cuda.is_available(), torch.cuda.get_device_name(0))'
```

## Compiling

Load a toolchain (`foss` for GCC+OpenMPI+OpenBLAS, `intel` for the Intel stack) and build
against it. Build on the same architecture you will run on: node generations differ
(`lscpu` inside a job shows which you got), and `-march=native` binaries do not transfer
between them. Build inside a job on the partition you will run on.

## Batch jobs get a non-login shell

Anything set up in `~/.bashrc` behind an interactivity guard will not be there. Neither
will `conda init`'s hook. Make job scripts self-contained:

```bash
#!/bin/bash
set -euo pipefail
module purge
module load Python/3.11.3-GCCcore-12.3.0
source /storage/research/<project>/envs/myenv/bin/activate
```

If `module: command not found`, Lmod itself was not initialised — `source
/etc/profile.d/lmod.sh` first, and use `#!/bin/bash` rather than `#!/bin/sh`.

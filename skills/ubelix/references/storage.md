# Storage on UBELIX

Run `quota` to see every filesystem you have, with **both** size and file-count usage.

## The layout

| Path | Backed up | Purged | Use it for |
|---|---|---|---|
| `/storage/homefs/$USER` (`$HOME`) | snapshots | when your account expires | code, configs, small results |
| `/storage/research/<project>` | snapshots | no | shared project data, the durable working area |
| `/storage/workspaces/<project>` | snapshots | no | same, other flavour of the same service |
| `/storage/capacity/<project>` | **no** | no | large reproducible datasets; submit nodes only |
| `/scratch/network/users/$USER` | **no** | after 30 days idle | job input/output, checkpoints |
| `/scratch/local` | **no** | when the job ends | fastest I/O, node-local, job lifetime only |

`/scratch/network` and `/storage/scratch` are the same filesystem via different symlinks.
Per-project scratch directories also exist at `/scratch/network/<project>`.

## The file-count quota is the one that bites

`$HOME` has a ~1 TB size limit **and** a ~1M file limit. The file limit is almost always
what you hit first, because Python environments are enormous in file count and trivial in
size — a single conda env can be several hundred thousand files.

```bash
quota                  # size and file counts side by side
ubelix-cleanup.sh      # which caches are responsible, and how to move them off $HOME
```

Do **not** reach for `du --inodes ~`. On this GPFS filesystem a full tree walk of a home
with ~1M files runs for many minutes and will not finish inside a login session — measured,
not guessed. `ubelix-cleanup.sh` stats known cache locations directly instead, and
`ubelix-cleanup.sh --submit` runs the full census as a batch job, which is where a job that
size belongs anyway.

So: no datasets, model weights, conda/venv trees, package caches or `node_modules` in
`$HOME`. Redirect the caches that default there:

```bash
export PIP_CACHE_DIR=/scratch/network/users/$USER/.cache/pip
export HF_HOME=/scratch/network/users/$USER/.cache/huggingface
export TORCH_HOME=/scratch/network/users/$USER/.cache/torch
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/.cache/apptainer
export APPTAINER_TMPDIR=/scratch/network/users/$USER/tmp
```

`conda clean --all` and `pip cache purge` reclaim a surprising amount.

## Choosing a location

- **Job scratch** — `/scratch/network/users/$USER/<job>`. Default for anything a job writes
  while running. Create it in the script; it is not made for you.
- **Hot I/O inside one job** — `/scratch/local`. Copy inputs in at job start, results out at
  job end. Anything left there is gone when the job exits.
- **Results worth keeping** — a workspace under `/storage/research` or
  `/storage/workspaces`. Copy them out of scratch before the 30-day purge.
- **Code** — `$HOME` or a workspace. Not scratch.

## Workspaces

Workspaces are the shared, snapshotted project areas. Your group memberships (`id -Gn`) and
the `quota` output tell you which you have.

The `Workspace` module needs the workspace named before it is loaded — this is the usual
stumbling block:

```bash
HPC_WORKSPACE=<workspace_name> module load Workspace
```

Loading it bare just prints the list of workspaces you could have picked.

## Moving data in and out

From your own machine, over SSH:

```bash
rsync -avh --progress ./data/  <user>@submit02.unibe.ch:/storage/research/<project>/data/
scp results.tar.gz <user>@submit02.unibe.ch:~/
```

Login nodes are `submit01`–`submit04.unibe.ch`, reachable only from inside the UniBE
network — from outside you need the university VPN first.

`rsync` over `scp` for anything resumable. Do bulk transfers from a submit node, not from
inside a batch job. Large transfers that take hours belong in their own job rather than in
a login session that may drop.

## Permissions on shared data

Research storage is group-owned with the setgid bit, so new files inherit the group.
Check before assuming something is private:

```bash
ls -ld /storage/research/<project>
getfacl /storage/research/<project>/<dir>
```

`other::r-x` on a directory means every UBELIX user can read it. That matters for
unpublished model weights and data under embargo — check it explicitly rather than
assuming group ownership implies group-only access.

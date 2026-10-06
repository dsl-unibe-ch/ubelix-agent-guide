# What goes wrong on UBELIX

Every entry here has actually happened on this cluster. Match the symptom first; most Slurm
errors here are one of these, not something novel.

`sbatch-preflight.sh` catches the ones marked **[preflight]** before you submit.

---

## Submission is rejected

### `Invalid partition name specified` — or the partition silently does not exist
**[preflight]**

Almost always a spelling error. UBELIX partition names use **hyphens**: `gpu-invest`,
`cpu-invest`, `icpu-<group>`. Writing `gpu_invest` with an underscore is the single most
repeated mistake on this cluster — it has survived multiple rounds of edits in real
scripts because nothing complains until submit time.

```bash
sinfo -o '%P' | sort -u        # the real names
```

### `Job violates accounting/QOS policy` on a request that looks well within every cap
**[preflight]**

`Job violates accounting/QOS policy (job submit limit, user's size and/or time limits)` is
the same message for several different limits. Before assuming it is a size cap, check the
**resource × time** budget:

```bash
sacctmgr -nP show qos format=Name,MaxTRESPU,MaxTRESRunMinsPU
ubelix-facts.sh            # prints both, per QoS you hold
```

`MaxTRESRunMinsPU` budgets CPU-minutes and MB-minutes across your running jobs. A request
can be inside every instantaneous cap and still be rejected purely for being *long*: on
the free CPU tier, asking for a modest amount of memory for the partition's full wall time
breaches it easily. Divide the budget by your `--time` in minutes to get the ceiling.

Fix by shortening `--time`, asking for less, or splitting into checkpointed chunks.

### `Batch job submission failed: Job violates accounting/QOS policy` + `QOSMaxGRESPerUser`
**[preflight]**

You asked for more GPUs of one type than your QoS allows *per user*. The caps are
per-GPU-type, not just a total, and a cap of `0` means that type is off-limits entirely
under that QoS.

```bash
sqos                    # your caps, per QoS, per GPU type
ubelix-facts.sh         # same thing plus the partition/QoS pairing
```

The relevant QoS carry the `DenyOnLimit` flag, which is why a request that is too big *by
itself* is an immediate rejection rather than a job that queues until it fits. Fix by
lowering the GPU count, choosing a different GPU type, or switching to a QoS with a higher
cap for that type — but check that the new QoS is allowed on your partition.

The same cap also counts your **running** jobs. If the request fits alone but other jobs or
an OnDemand session hold the GPUs, it is accepted and shows `PENDING` with reason
`QOSMaxGRESPerUser`. Wait for one to finish, or cancel one; do not resubmit.

### `You must request --nodes with --mem!`
**[preflight]**

`--mem` without `--nodes` is rejected on this cluster. Add `#SBATCH --nodes=1`.

### `You must request a GPU type to run in the gpu partition` / `Must request GPU resources with qos job_gpu_preemptable`
**[preflight]**

A GPU partition needs an explicit GPU request with its type, e.g. `--gres=gpu:rtx4090:1`
(`ubelix-facts.sh` lists the types). The second message is the same rule on `gpu-invest`
with `job_gpu_preemptable`; a CPU-only job on those partitions is refused.

### `PENDING (ReqNodeNotAvail, UnavailableNodes:gnodeNN)`

Not an error. That node is drained or reserved and is skipped; the job can still start on
another node. `squeue --me --start` gives the real estimate, and on `gpu-invest` it can be
many hours or days. Do not cancel and resubmit, which only loses queue position.

### `Invalid qos specification`, or the QoS is refused on that partition
**[preflight]**

Partition and QoS are a matched pair. Each partition has a fixed `AllowQos` list and your
account has a fixed QoS list; you need something in both.

```bash
scontrol show partition gpu-invest | tr ' ' '\n' | grep AllowQos
sacctmgr -nP show assoc user=$USER format=Account,QOS
```

A comma-separated `--partition=epyc2,gpu` with a single `--qos` fails the same way: the QoS
is tried on every listed partition, and no GPU QoS is valid on a CPU partition. Submit to
one partition per QoS.

`gpu` and `gpu-invest` are the same physical machines but do **not** accept each other's
QoS: `gpu` takes `job_gpu`/`job_gratis`, `gpu-invest` takes `job_gpu_preemptable` and the
per-investor ones. The CPU partitions accept no GPU QoS at all.

### Billed when you meant it to be free, or `--wckey` missing
**[preflight]**

`--account=paygo` is billed and requires `--wckey=<PROJECT>`. `--account=gratis` is free.
If the account is unset, you get a default — state it explicitly. Ask the user before
submitting anything on `paygo`.

---

## The submit actually worked and you thought it failed

### `sbatch: error: This job generates no costs!`

This banner is printed **to stderr on success**. It has repeatedly been misread as a
failure. A successful submission is:

```
sbatch: --------------------------------------------------
sbatch: This job generates no costs!
sbatch: --------------------------------------------------
Submitted batch job 12345678
```

Judge by the exit code and the `Submitted batch job <N>` line. A genuine rejection reads
`sbatch: error: Batch job submission failed: <reason>`. Confusingly, when a submit *does*
fail, the cost banner is reprinted with an `error:` prefix on every line — so the prefix
alone tells you nothing. Look for `Batch job submission failed`.

---

## The job started and then died

### `CANCELLED AT <time> DUE TO TIME LIMIT`
**[preflight, partially]**

`--time` was too low, or absent. Absent is the dangerous case: you silently get the
partition `DefaultTime`, which is **1 hour**.

The ceiling is normally `min(partition MaxTime, QoS MaxWall)` — whichever is smaller, so a
QoS documented as 96 h still gets 24 h on a partition capped at 24 h.

Unless the QoS carries the **`PartitionTimeLimit`** flag, in which case it may exceed the
partition's limit and only its own `MaxWall` applies:

```bash
sacctmgr -nP show qos format=Name,MaxWall,Flags
```

This is why a long-running CPU QoS can be recommended for work beyond the partition's
ceiling. Its own `MaxWall` is still enforced, so going past *that* is still rejected.

For work that cannot fit either way, checkpoint and resubmit rather than hunting for a
longer QoS — the long QoS expects checkpointing anyway.

### Job vanished and restarted from the beginning

You used a preemptable QoS (`job_gpu_preemptable`, `job_cpu_preemptable`). Investor
capacity was reclaimed, your job was preempted and **requeued from scratch** — not resumed.
This is the price of the free GPU tier.

Checkpoint, or move to a non-preemptable QoS. Set `--requeue` or `--no-requeue`
deliberately so the behaviour is not a surprise.

### `CUDA out of memory` / `oom-kill` / the job is `Killed` with no message
**[preflight, partially]**

Two different limits, often confused:

- **Host RAM**: `--mem` / `--mem-per-cpu`. On `gpu` and `gpu-invest`, `DefMemPerCPU=2020`,
  so omitting `--mem` gives ~2 GB per CPU — not "no limit". A silent `Killed` with no
  Python traceback is usually this. Confirm with `sacct -j <id> --format=MaxRSS,ReqMem`.
- **GPU VRAM**: fixed by the card you were given. Check what you actually got with
  `nvidia-smi`; an rtx4090 has 24 GB, an h100 80 GB, an h200 141 GB. Requesting more GPUs
  does not make one model fit unless the code shards across them.

After any job finishes, `seff <id>` tells you whether the request matched reality.

### Job reports `COMPLETED` but there is no output anywhere
**[preflight]**

You submitted from a **node-local** filesystem. `/tmp`, `/var/tmp`, `/dev/shm` and
`/scratch/local` are local to the machine you are sitting on — they are *not* the same
directory on the compute node that runs the job.

This is a nasty one because Slurm does not treat it as an error: `sacct` shows
`COMPLETED` with `ExitCode 0:0`, and the log simply does not exist. Agents hit it
especially often, because writing scratch files to `/tmp` is a reflex.

```bash
df --output=source /path/to/dir   # a /dev/* device means node-local
```

Job scripts, `--output`/`--error` paths, and anything the job reads must be on shared
storage: `/storage/...` or `/scratch/network/users/$USER`. `/scratch/local` is legitimate
*inside* a running job for hot I/O, but nothing there survives the job.

### `--output` file never appears and the job dies instantly
**[preflight]**

Slurm does not create the directory for `--output`/`--error`. If you write
`--output=logs/%x-%j.out` and `logs/` does not exist, the job fails immediately with
nowhere to report why. `mkdir -p logs` before submitting — and if you submit
programmatically in a loop, create each directory first.

---

## Inside the job

### `srun: error: Unable to create step for job N: Invalid generic resource (gres) specification`
**[preflight]**

You wrapped the program in `srun --gres=gpu:...` inside a batch script that already
requested those GPUs. The allocation holds them; the step cannot request them again.

Drop `--gres` from the inner `srun`, or just call the program directly — in a
single-node, single-task job `srun` adds nothing.

### `module: command not found`

Lmod is not initialised. This happens in non-interactive shells, in `#!/bin/sh` scripts,
and inside containers. Use `#!/bin/bash` and, if needed,
`source /etc/profile.d/lmod.sh` before `module load`.

### `Lmod has detected the following error: Unable to locate a modulefile for 'python'`

Module names are EasyBuild-style, with a version and a toolchain suffix. There is no
`python` module; there is `Python/3.11.3-GCCcore-12.3.0`. Never guess:

```bash
module spider Python          # find the real names
module avail 2>&1 | less      # everything
```

Also `module purge` at the top of a job script, so you inherit nothing accidental.

### `module load Workspace` prints a menu and fails

The Workspace module needs the workspace named up front:

```bash
HPC_WORKSPACE=<workspace_name> module load Workspace
```

Without it, Lmod prints the list of workspaces you could pick and loads nothing.

---

## Storage

### `Disk quota exceeded` on `$HOME` while `df` shows plenty of space

It is the **file count**, not the size. `$HOME` has ~1M inodes alongside its 1 TB. A single
conda environment can hold hundreds of thousands of files, and `pip`/`uv` caches and
`node_modules` do the same.

```bash
quota                          # shows size AND file counts, per filesystem
ubelix-cleanup.sh              # which caches are responsible + how to relocate them
ubelix-cleanup.sh --relocate   # just the export lines
ubelix-cleanup.sh --submit     # full inode census, as a batch job
```

`du --inodes ~` is not a usable command here: a tree walk of ~1M files on GPFS runs for
many minutes and will not finish in a login session. That is why the census is a job.

Put environments, datasets and checkpoints in a workspace (`/storage/research/<project>`)
or scratch (`/scratch/network/users/$USER`), and point regenerable caches away from home.

**Purge first, redirect second.** Each tool's `cache purge` acts on wherever that tool
currently points. Export the new location first and the purge empties the new, empty
directory while the old one stays exactly as full as it was.

```bash
# 1. while the tools still point at $HOME
pip cache purge; uv cache clean; apptainer cache clean; npm cache clean --force

# 2. then redirect future writes, in ~/.bashrc
export PIP_CACHE_DIR=/scratch/network/users/$USER/.cache/pip
export UV_CACHE_DIR=/scratch/network/users/$USER/.cache/uv
export HF_HUB_CACHE=/scratch/network/users/$USER/.cache/huggingface
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/.cache/apptainer

# 3. confirm
quota
```

Neither half works alone: purging without redirecting just refills, and redirecting without
purging leaves the old copy consuming inodes indefinitely.

**Caches only.** Never point `CONDA_ENVS_DIRS`, a venv, or anything you cannot rebuild at
scratch — it is purged after 30 days and your environments go with it. Environments move to
`/storage/research/<project>/envs/`, and they must be *recreated* there rather than copied:
activate scripts hardcode their own path.

### Data disappeared from scratch

`/scratch/network` is purged after 30 days of inactivity and is not backed up.
`/scratch/local` is wiped when the job ends. Neither is storage; both are working space.

---

## Containers (Apptainer)

### The container cannot see the GPU

Add `--nv`. Without it the container has no CUDA driver bind, regardless of `--gres`.

### The container cannot see `/storage`

Apptainer binds `$HOME` and the current directory, not the cluster filesystems. Bind them
explicitly:

```bash
apptainer exec --nv --bind /storage:/storage image.sif python train.py
```

### A build dies partway with `no space left on device` or `disk quota exceeded`

Almost always `$HOME`'s **file count** quota, not bytes — `df` will show the filesystem is
nowhere near full. `apptainer build` unpacks the whole container filesystem into
`APPTAINER_TMPDIR` and caches layers in `APPTAINER_CACHEDIR`, both of which default to
`$HOME`, and a base image is easily tens of thousands of inodes. Redirect both *before*
building:

```bash
export APPTAINER_TMPDIR=/scratch/network/users/$USER/apptainer/tmp
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/apptainer/cache
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
```

Check the damage with `ubelix-cleanup.sh`, and use `templates/build-container.sh`, which
sets both and submits the build as a job.

### `FATAL: While performing build: ... %post section: exit status 1`, or `fakeroot failed: a shared library is likely missing`

This is **not** "you cannot build containers here" — `apptainer build --fakeroot` works on
UBELIX and is the normal way to build. Read the actual `%post` output above the FATAL line;
it is usually an ordinary failure inside your recipe (a package that does not exist, a
network fetch, a missing build dependency), not a privilege problem.

If `%post` really does need something fakeroot cannot give it, iterate with `--sandbox`,
build where you have real root and copy the `.sif` over, or pull a prebuilt image.

### `FATAL: container creation failed: mount hook function failure: mount /tmp/...`

Apptainer's temp directory is on a filesystem it cannot use — often an agent's private
`/tmp` path, or a `noexec` mount. Point it somewhere real:

```bash
export APPTAINER_TMPDIR=/scratch/network/users/$USER/tmp
export APPTAINER_CACHEDIR=/scratch/network/users/$USER/.cache/apptainer
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
```

---

## Git and tooling

### `git push` hangs, or fails with `gnome-ssh-askpass`

No display, so git's graphical credential prompt cannot open. Over HTTPS, use a personal
access token with a credential helper:

```bash
git config --global credential.helper 'store --file=~/.git-credentials'
```

In scripts, set `GIT_TERMINAL_PROMPT=0` so a missing credential fails fast instead of
hanging forever.

SSH to GitHub may also be blocked outbound on port 22 — if so use HTTPS, or GitHub's
`ssh.github.com:443` endpoint. Note that keys in `~/.ssh` here are UBELIX-internal ones and
are not registered with GitHub.

`gh` is not installed on the cluster; use `git` and the web UI.

---

## Environment confusion

### Treating an OnDemand session as a login node

An OnDemand VS Code / Jupyter / desktop session **is a Slurm job**. It runs on a compute
node, holds a GPU allocation, and has a wall clock that will end it mid-task.

```bash
env | grep ^SLURM_JOB      # partition, qos, end time
```

Do not size work as if the session were unlimited, and do not assume the GPU you see in
`nvidia-smi` is the one a submitted job would get.

### A command works interactively but not in a batch job

Batch jobs get a non-login shell. Anything set up in `~/.bashrc` behind an interactivity
guard, anything from `conda init`, and Lmod itself may be missing. Make job scripts
self-contained: `#!/bin/bash`, `module purge`, explicit `module load`, explicit paths to
interpreters.

### The agent's `scancel` is blocked, or `agent-scancel.sh` says `REFUSE`

Claude Code's auto mode blocks plain `scancel`, because the command cannot tell a job the
agent submitted from the user's own, and one of the user's own jobs is often the OnDemand
or tunnel session the agent itself runs in. Use `agent-scancel.sh <id>`. `install.sh`
allows it in `~/.claude/settings.json`; if Claude Code still asks each time, the session
started before the install, so restart it.

`REFUSE ... not tagged ubelix-agent` means the job has no `--comment=ubelix-agent`, most
often because it went through `ubelix-notify.sh submit` or was submitted before the rule
existed. If the agent did submit it, tag it with
`scontrol update jobid=<id> comment=ubelix-agent` and cancel again. If the user
submitted it, the refusal is correct: ask the user to cancel it themselves.

## Notifications

### The job died and no notification arrived

An exit trap runs only when the process is allowed to exit. The failures worth being told
about are mostly SIGKILL, where nothing runs at all:

| Cause | Trap fires? |
|---|---|
| Your program exited non-zero | yes |
| `--time` reached | only with `#SBATCH --signal=B:TERM@60` |
| Preempted | only with `#SBATCH --signal=B:TERM@60` |
| cgroup OOM kill | **no** |
| `scancel` | **no** |
| Node failure | **no** |

For the "no" rows the report has to come from outside the job, after the fact. That is
what `ubelix-notify.sh watch <jobid>` arms — a companion job on `--dependency=afterany`
that reads `sacct` once the job is over. Slurm's own `--mail-type=END,FAIL` is generated
by `slurmctld` and covers all of it too.

See the `ubelix-notify` skill.

### `--signal=TERM@60` set, but the trap still never runs

Missing the `B:` prefix. Without it Slurm signals the job *steps*, not the batch shell,
so no `trap` in the job script is reached. It must be `--signal=B:TERM@60`.

### The reaper was submitted but never reported anything

Check `reaper_time` against `reap_wait` in `~/.config/ubelix-agent/notify.conf`. If the
wall clock is not comfortably larger than the polling budget, the reaper is killed while
still waiting for `sacct` and never sends. `ubelix-notify.sh config` now flags this.

The cause is that `setup` wrote the defaults of its day into the file, so a config created
before the default was corrected keeps the old, broken value.

### Slurm mail never arrives

`MailDomain` is unset on this cluster, so an unqualified `--mail-user=jsmith` has nowhere
to go — use a full address. `/etc/slurm/mailwrapper.sh` also consults
`/etc/slurm/mail.blacklist` and sleeps 20 s before sending, so a mail that looks lost may
simply be late. External addresses are subject to the receiving side's spam filtering.

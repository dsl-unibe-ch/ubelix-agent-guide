---
name: ubelix
description: Use when working on the UBELIX HPC cluster at the University of Bern — writing or debugging Slurm batch scripts (sbatch/srun/squeue/sacct), choosing a partition/QoS/account, requesting GPUs, dealing with Lmod modules, Apptainer containers, cluster storage and quotas, OnDemand sessions, or diagnosing a job that was rejected, killed, preempted or ran out of memory.
---

# UBELIX

The cluster is the source of truth, not this file. Partitions, QoS caps and GPU types
change; every number below must be re-read from Slurm at the time you use it.

## 1. Orient

```bash
ubelix-facts.sh
```

One command, and it answers: which node type am I on, which accounts and QoS do I hold,
what are my per-GPU-type caps, which partitions can I use with what time limits, which GPU
types exist, what is free right now, and how close am I to my quotas.

Do this before writing a job script. Do it again if a submission is rejected — the caps
are per-user and change as the cluster fills.

If you are on a submit node (`SLURM_JOB_ID` unset), everything heavier than editing files
must be submitted, not run.

## 2. Choose account, partition and QoS

These three are a matched triple. Pick in this order:

**Account** — decides who pays. Same policy as `AGENTS.md` rule 11: default to `gratis`
while drafting, never submit on a billed account unasked, and state the account before
submitting.

- `gratis` — free tier, no billing. The drafting default when the user holds it.
- `paygo` — billed to a project; **requires `--wckey=<PROJECT>`**. Only on explicit request.
- `invest` — for groups with a UBELIX investment; uses that group's own QoS.
- `teaching` — only with a reservation.

**Partition** — decides which hardware.

- `epyc2` (cluster default) — general CPU work.
- `gpu` — GPU nodes, billed or free-tier.
- `gpu-invest` — the same physical GPU nodes, reached through *idle investor capacity*.
  Free, but **preemptable**.
- `cpu-invest`, `icpu-*` — investor CPU nodes.

**QoS** — decides the limits. `ubelix-facts.sh` prints which QoS each of your accounts
grants and which QoS each partition accepts. The intersection is your real choice set.
Common working pairs:

| Goal | account / partition / qos |
|---|---|
| Free CPU job | `gratis` / `epyc2` / `job_gratis` |
| Free GPU, tolerant of restarts | `gratis` / `gpu-invest` / `job_gpu_preemptable` |
| Free GPU, must not be preempted | `gratis` / `gpu` / `job_gratis` (tighter GPU caps) |
| Billed GPU | `paygo` / `gpu` / `job_gpu` + `--wckey` |
| 20-minute test | `gratis` / `epyc2` or `gpu` / `job_debug` |
| Longer than 4 days of CPU | `paygo` / `epyc2` / `job_cpu_long` |

Three things that catch people:

- **Effective wall time is usually min(partition MaxTime, QoS MaxWall)** — a QoS documented
  at 96 h still gets 24 h on a partition capped at 24 h. The exception is a QoS flagged
  `PartitionTimeLimit`, which may exceed the partition ceiling so that only its own
  `MaxWall` binds. That is how the long-CPU QoS reaches past a shorter partition limit.
  `sacctmgr -nP show qos format=Name,MaxWall,Flags` shows which carry it.

- **There is a second budget on resource × time**, `MaxTRESRunMinsPU`, and it is the
  limit ordinary requests hit most often. Being inside every size cap is not enough: a
  modest memory ask for the full partition wall time can still be rejected. Check it with
  `ubelix-facts.sh` and divide the budget by your `--time` in minutes.
- **Preemptable means requeued from the beginning**, not resumed. Either checkpoint, or
  choose a non-preemptable QoS, and set `--requeue`/`--no-requeue` deliberately.

## 3. Write the script

Start from a template in this skill rather than from memory — they already carry the
non-obvious parts: explicit `--mem` and `--nodes`, log paths that exist,
`OMP_NUM_THREADS` matched to the allocation, work directories on scratch.

- [templates/cpu-job.sh](templates/cpu-job.sh)
- [templates/gpu-job.sh](templates/gpu-job.sh)
- [templates/array-job.sh](templates/array-job.sh)
- [templates/smoke-test.sh](templates/smoke-test.sh)
- [templates/build-container.sh](templates/build-container.sh) — builds a `.sif`
  from a `.def`, with `APPTAINER_TMPDIR`/`CACHEDIR` off `$HOME`. Building a
  container is compute *and* a quota trap; do not do it by hand.

The commands below ship with this skill too, in [bin/](bin/). Use them from `PATH` if the
guide is installed globally, otherwise call them from that directory.

For GPU jobs specifically:

- Request as `--gres=gpu:<type>:<n>`. The type string must match exactly what
  `ubelix-facts.sh` lists.
- Set `--mem`. The GPU partitions have `DefMemPerCPU`, so omitting it is not "no limit",
  it is ~2 GB per CPU.
- Call your program directly. Do **not** wrap it in `srun --gres=...` — the allocation
  already holds the GPUs.

## 4. Validate

```bash
sbatch-preflight.sh myjob.sh
```

Exit 1 means do not submit. It checks the partition exists and is spelled right, the QoS is
allowed on it and granted by your account, the GPU type exists and the count is inside your
per-user cap, `--time` is set and within the effective limit, `--mem` is set where a default
would bite, the log directories exist, and the body does not contain the inner-`srun --gres`
mistake.

## 5. Submit and monitor

```bash
sbatch --comment=ubelix-agent myjob.sh
```

The `--comment` tag marks the job as yours, the agent's. `agent-scancel.sh` will cancel
only tagged jobs, so the user's own jobs, including the OnDemand or tunnel session you may
be running in, can never be cancelled by mistake.

**`sbatch` writes a cost banner to stderr even on success.** A successful submit looks like:

```
sbatch: --------------------------------------------------
sbatch: This job generates no costs!
sbatch: --------------------------------------------------
Submitted batch job 12345678
```

Exit code 0 and the `Submitted batch job` line are the signal. Do not report this as a
failure. A real rejection says `sbatch: error: Batch job submission failed: ...`.

```bash
squeue --me                                                  # queued / running
squeue --me --start                                          # estimated start time
scontrol show job <id>                                       # why is it pending?
sacct -j <id> --format=JobID,State,Elapsed,MaxRSS,ReqTRES    # after the fact
seff <id>                                                    # did the request match reality?
agent-scancel.sh <id>                                        # cancel, tagged jobs only
```

Do not use plain `scancel`. It cannot tell your jobs from the user's, and agent permission
systems block it for that reason (`install.sh` allows `agent-scancel.sh` in Claude Code).
If a job you submitted is untagged, for example one sent through `ubelix-notify.sh submit`,
tag it first with `scontrol update jobid=<id> comment=ubelix-agent`, then cancel it.

A job sitting in `PENDING` with reason `Priority` or `Resources` is normal — the GPU
partitions are routinely fully allocated and waits of hours are ordinary. Check
`squeue --me --start` before assuming something is wrong, and never busy-poll: submit,
report the job id, and let the user come back to it.

Rather than coming back to it, be told. The `ubelix-notify` skill sends a Telegram message
when a job starts and when it ends, and covers the SIGKILL cases (OOM, `scancel`,
preemption, node failure) that a job cannot report on itself:

```bash
ubelix-notify.sh setup             # once
ubelix-notify.sh submit myjob.sh   # instead of sbatch
ubelix-notify.sh watch <jobid>     # for something already queued
```

## 6. When something fails

`references/failures.md` maps the recurring symptoms to causes and fixes. Check it before
reasoning from first principles — most Slurm errors here are one of a dozen known ones.

## Quota hygiene

`$HOME` runs out of **files** long before it runs out of gigabytes: ~1M inodes against
1 TB. Package caches and environments are what consume them.

```bash
ubelix-cleanup.sh              # which caches, how big, and how to move them off $HOME
ubelix-cleanup.sh --relocate   # just the export lines for ~/.bashrc
ubelix-cleanup.sh --submit     # full inode census as a batch job
```

`du --inodes ~` is not usable here — a tree walk of that many files on GPFS does not finish
in a login session. That is why the census is a job and the report stats known locations.

The script changes nothing — it prints commands for the user to run. Two rules about those
commands:

- **Purge before redirecting.** `pip cache purge` and friends act on wherever the tool
  currently points. Redirect first and you purge the new empty directory while the old one
  stays full. Purge → export → verify with `quota`.
- **Relocate caches only.** pip, uv, HF hub, torch, conda pkgs, apptainer, npm are
  regenerable and can live on scratch. **Never** point `CONDA_ENVS_DIRS`, a venv, or
  anything unrebuildable there — scratch is purged after 30 days. Environments go to
  `/storage/research/<project>/envs/` and must be recreated, not copied: activate scripts
  hardcode their own path.

## The user's own preferences

`~/.config/ubelix-agent/preferences.md` holds their choices (default account and partition,
uv vs conda, storage conventions) and their shell shortcuts. Read it; it overrides the
defaults in this skill.

Their aliases and functions are **interactive-only**. A batch job gets a non-login,
non-interactive shell that never sources `.bashrc`, so an alias in a job script is simply
absent. Use the shortcut when talking to them; write the expansion into the script. A
conda-activation shortcut is the usual case: in a job it has to be spelled out, for
example as `module load Anaconda3` followed by `eval "$(conda shell.bash hook)"`.

When they state a durable preference, append it to that file. `ubelix-shortcuts.sh --hpc`
regenerates the shortcut table from their shell config.

## Reference files

| File | Covers |
|---|---|
| [references/slurm.md](references/slurm.md) | directives, accounts/partitions/QoS model, arrays, dependencies, billing |
| [references/storage.md](references/storage.md) | home vs workspace vs scratch, quotas, the inode trap, moving data |
| [references/software.md](references/software.md) | Lmod, Python environments, installing packages |
| [references/containers.md](references/containers.md) | Apptainer: running, binding, GPUs, building |
| [references/ondemand.md](references/ondemand.md) | the web UI, VS Code / Jupyter sessions, their limits |
| [references/failures.md](references/failures.md) | symptom → cause → fix |
| the `ubelix-notify` skill | being told when a job starts, finishes or dies |
| [references/upstream.md](references/upstream.md) | where the authoritative documentation for each topic lives |

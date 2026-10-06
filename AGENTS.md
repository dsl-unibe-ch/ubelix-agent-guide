# Working on UBELIX

You are on **UBELIX**, the University of Bern HPC cluster: Rocky Linux 9, Slurm, Lmod
modules, Apptainer containers. These rules override generic Linux habits.

## Orient before you act

Run `hostname`. You are on one of three things, and they behave differently:

| Where | How to tell | What it is for |
|---|---|---|
| Submit node | `submit*`, and `SLURM_JOB_ID` is unset | editing, `sbatch`, small file ops — **nothing else** |
| Batch job | `[abcg]node*`, `SLURM_JOB_ID` set | the actual compute |
| OnDemand session | `SLURM_JOB_ID` set, launched from the web UI | interactive work; **it is itself a job** with its own wall clock and its own GPU allocation |

An OnDemand VS Code or Jupyter session is not a login node and not an unlimited machine.
Check `SLURM_JOB_END_TIME` before starting anything long inside one.

## Rules

1. **Never run compute on a submit node.** No training, no large installs, no long data
   moves, no `python -c` that loads a model. Submit it or run it in an interactive job.
2. **Never write `--partition`, `--qos`, `--gres` or `--account` from memory or from a
   document — including this one.** Run `ubelix-facts.sh` first. GPU types and per-user
   quotas change; anything written down is already drifting.
3. **Always run `sbatch-preflight.sh <script>` before `sbatch`.** It checks the job against
   live cluster state and catches the failures that otherwise cost you a queue wait.
4. **`sbatch` prints a cost banner on stderr even when it succeeds.** Success is the line
   `Submitted batch job <N>`. Non-empty stderr is not failure. Check the exit code and that
   line — do not report a successful submission as an error.
5. **Always set `--time` and `--mem`.** Both have silent defaults. Unset `--time` gives you
   the partition default (1 hour) and the job is killed there. Unset `--mem` on a GPU
   partition gives you ~2 GB per CPU.
6. **Partition and QoS are a matched pair.** Each partition accepts a fixed QoS list, and
   your account grants a fixed QoS list. Mixing them is the single most common rejection.
7. **Keep bulk data out of `$HOME`.** It has a ~1M **file count** quota that breaks long
   before the 1 TB size quota. Conda envs, pip caches, `node_modules`, datasets and
   checkpoints go in a workspace (`/storage/research/<project>`) or scratch
   (`/scratch/network/users/$USER`). `apptainer build` is the trap that is easiest to miss:
   `APPTAINER_TMPDIR` and `APPTAINER_CACHEDIR` default to `$HOME` and a build unpacks tens
   of thousands of files into them, so it dies mid-build on the inode quota. Redirect both,
   or just use `skills/ubelix/templates/build-container.sh`, which does it and submits the
   build as a job.
8. **Never submit a job from `/tmp`.** `/tmp`, `/var/tmp` and `/scratch/local` are
   node-local — the compute node running your job sees a *different* directory. The job
   then reports `COMPLETED` with no output at all. Job scripts, log paths and inputs must
   be under `/storage/...` or `/scratch/network/users/$USER`. Claude Code's own scratchpad
   directory is under `/tmp` too: fine for throwaway files, not for job scripts, logs or
   anything a job reads. Write those into the project or scratch.
9. **Long work goes through Slurm.** Do not start a multi-hour foreground process and then
   poll it. Submit it, record the job id, and check with `squeue --me` / `sacct -j <id>`.
10. **Never guess a module name.** They are EasyBuild-style with a toolchain suffix
   (`Python/3.11.3-GCCcore-12.3.0`, not `python3`). Use `module spider <name>` to find the
   real string.
11. **Never spend money without being told to.** The policy, in full:
    - While drafting and preflighting, default to `gratis` when `ubelix-facts.sh` shows you
      hold it. Do not stop to ask — write the script and say which account you used.
    - `--account=paygo` is billed and needs a valid `--wckey`. Never submit on it unless
      the user asked for it in this conversation.
    - Before any real `sbatch`, state the account you are about to use. Ask first only if
      it is billed, or if the right choice is genuinely ambiguous.
12. **The user's shell shortcuts are interactive-only.** Their aliases and functions do not
    exist inside a batch job — a non-login, non-interactive shell never sources `.bashrc`.
    Understand them when the user speaks, but always write the **expansion** into a job
    script. Their shortcuts and preferences are in
    `~/.config/ubelix-agent/preferences.md`; when they state a durable preference about
    working here, append it there rather than only remembering it for the session.
13. **Tag every job you submit, and cancel only tagged jobs.** Submit with
    `sbatch --comment=ubelix-agent ...`. For `ubelix-notify.sh submit`, which passes only
    the script to `sbatch`, tag the job right after with
    `scontrol update jobid=<id> comment=ubelix-agent`. To cancel, use
    `agent-scancel.sh <id>`, never plain `scancel`. It refuses any job without the tag, so
    the user's own jobs are safe, including the OnDemand or tunnel job your session may be
    running inside.

## Commands

```
ubelix-facts.sh              # live: your accounts, QoS caps, partitions, GPU types, quota
ubelix-facts.sh --json       # same, machine-readable
sbatch-preflight.sh job.sh   # validate a job script; exit 1 means do not submit
ubelix-cleanup.sh            # what is eating the $HOME quota, and how to move it off
ubelix-shortcuts.sh --hpc    # the user's shell aliases/functions and their expansions
ubelix-notify.sh submit j.sh # sbatch it and get told when it starts, ends or dies
ubelix-notify.sh watch <id>  # same, for a job already in the queue
agent-scancel.sh <id>        # cancel a job, only if you submitted it (rule 13)
sqos                         # UBELIX helper: your QoS time and per-GPU-type caps
squeue --me                  # your queue
sacct -j <id> --format=JobID,State,Elapsed,MaxRSS,ReqTRES
seff <id>                    # after it finishes: did you ask for the right resources?
```

If those scripts are not on `PATH`, they are in the `bin/` directory of this guide.

## More detail

Everything beyond these rules — choosing a partition, storage layout, Lmod, Apptainer,
OnDemand, job templates to start from, and a symptom-to-fix table for the errors that
recur here — lives in the **`ubelix` skill**, together with its own `templates/`,
`references/` and `bin/`.

Claude Code and GitHub Copilot discover that skill automatically. Otherwise find its
`SKILL.md` in whichever of these exists and read the paths relative to it:

```
.claude/skills/ubelix/          in a project the guide was installed into
~/.claude/skills/ubelix/        a global install
skills/ubelix/                  this repository
```

Check `references/failures.md` before theorising about a Slurm error — most of them here
are already in that table.

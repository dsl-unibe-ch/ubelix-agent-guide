# UBELIX agent guide

Teaches coding agents — Claude Code, Codex, GitHub Copilot — how to work on **UBELIX**, the
University of Bern HPC cluster, without making the same handful of mistakes every time.

Agents arrive knowing generic Linux and generic Slurm. They do not know that this cluster's
partition is spelled `gpu-invest` and not `gpu_invest`, that `gpu` and `gpu-invest` refuse
each other's QoS, that `sbatch` prints a banner on stderr when it *succeeds*, or that
`$HOME` runs out of *files* long before it runs out of gigabytes. So they get those wrong,
repeatedly, and each mistake costs a queue wait to discover.

## The idea

**The cluster is the source of truth, not the document.** GPU types and per-user quotas
change; anything written into a markdown table is stale the week after it is written. So
this guide is in two halves:

- **Prose** that teaches the rules and the procedure, and never quotes a current limit.
- **Four commands** that read the live state, so the agent never has to guess.

Claude Code and GitHub Copilot both discover the installed Agent Skill. Codex does not, but
it reads the always-on rules and can run the commands — which is where the correctness
actually lives, so it loses little.

## Install

```bash
git clone https://github.com/dsl-unibe-ch/ubelix-agent-guide.git ~/ubelix-agent-guide
cd ~/ubelix-agent-guide
./install.sh
```

That symlinks the commands into `~/.local/bin`, installs the `ubelix` skill into
`~/.claude/skills/` — read by both Claude Code and GitHub Copilot — and adds a marked
block to `~/.claude/CLAUDE.md` and `~/.codex/AGENTS.md`. Existing
files are backed up, edits are confined to the marked block, and `./install.sh --uninstall`
removes exactly what was added. `--dry-run` shows you first.

It also adds one Claude Code permission, `Bash(agent-scancel.sh *)`, to
`~/.claude/settings.json`. It is merged with `jq`, the file is backed up first, and
`--no-permissions` skips it. Claude Code blocks plain `scancel` because it cannot tell the
agent's jobs from yours. `agent-scancel.sh` cancels only jobs tagged
`--comment=ubelix-agent`, which the rules tell agents to put on every job they submit, so
the agent can clean up after itself without ever touching your own jobs.

For a single repository instead:

```bash
./install.sh --project /path/to/repo
```

which merges the rules into `AGENTS.md`, `CLAUDE.md` and `.github/copilot-instructions.md`
inside a marked block — existing content in those files is preserved and backed up — and
copies the skill, with its templates and commands, to `.claude/skills/ubelix/`. Commit all
four and collaborators get a working setup without cloning this repo.

Project mode does **not** copy your personal preferences file; that is deliberate, since it
is yours and not the project's. `--uninstall` only reverses a global install — to undo a
project install, delete the marked block from the three files and drop
`.claude/skills/ubelix/`.

## Using it

**There is no new agent to run.** You keep using Claude Code, Codex or Copilot exactly as
before — same command, same window. This changes what they *know*, not how you launch them.
After `install.sh` there is nothing to invoke and nothing to remember.

What changes is that the agent stops guessing. Typical exchanges:

| You say | What it now does |
|---|---|
| "fine-tune this on one GPU for about 6 hours" | runs `ubelix-facts.sh`, picks a partition/QoS pair that actually exists and that you hold, starts from `templates/gpu-job.sh`, sets `--mem` and `--time`, preflights, shows you the script |
| "submit it" | runs `sbatch-preflight.sh` first, submits, reads `Submitted batch job N` correctly instead of mistaking the cost banner for an error |
| "why did 12443423 fail?" | `sacct`/`seff`, then matches the symptom against `references/failures.md` |
| "my home is full" | `ubelix-cleanup.sh` — and tells you to purge *before* redirecting |
| "is the queue busy?" | `squeue --me --start`, reports the estimate, does not sit polling |
| "run sqm" | understands your alias, and still writes the full `squeue` line into any job script |

You stay in control of the things that matter: it asks before anything on `paygo`, it shows
you a job script before submitting, and `ubelix-cleanup.sh` never deletes.

### For a colleague, from scratch

```bash
git clone https://github.com/dsl-unibe-ch/ubelix-agent-guide.git ~/ubelix-agent-guide
cd ~/ubelix-agent-guide && ./install.sh
```

Then open Claude Code and ask for a job as usual. That is the whole onboarding.

### What it does not do

- It does not stop you writing job scripts by hand — run `sbatch-preflight.sh` yourself.
- The skill loads when a request looks like cluster work, not on every prompt. Claude Code
  and GitHub Copilot both read Agent Skills from `~/.claude/skills/`; Codex does not, so it
  gets `AGENTS.md` and the four commands but not the reference files — point it at
  `skills/ubelix/references/` explicitly when you need that depth.
- The numbers it quotes come from the cluster at run time, so they are current. The prose
  is only as current as the last person who fixed it.

## The commands

```bash
ubelix-facts.sh
```

One screen of live cluster state: which node type you are on, which accounts and QoS you
hold, your per-GPU-type caps, which partitions you can use and their time limits, which GPU
types exist, what is idle right now, and how close you are to your quotas. `--json` for
machine consumption.

```bash
sbatch-preflight.sh myjob.sh
```

Validates a job script against that live state before you submit. Exit 1 means do not
submit. It catches, among others:

```
✗ FAIL  partition 'gpu_invest' does not exist
        → did you mean 'gpu-invest'?
✗ FAIL  qos 'job_gpu' is not allowed on partition 'gpu-invest'
✗ FAIL  --gres asks for 4 x h100 but qos 'job_gpu' caps you at 1
        → sbatch will reject this as QOSMaxGRESPerUser
✗ FAIL  --time=3-00:00:00 exceeds the effective limit 1-00:00:00 (from partition gpu)
✗ FAIL  --output directory 'logs' does not exist
        → Slurm does not create it; the job dies immediately
✗ FAIL  an inner 'srun --gres=...' re-requests GPUs the allocation already holds
!  WARN no --mem; partition 'gpu' defaults to 2020M per cpu
        → with --cpus-per-task=8 that is only 16160M for the whole job
```

Every one of those is a failure that has actually happened here.

```bash
ubelix-cleanup.sh
```

Finds what is eating your `$HOME` quota — which runs out of *files* (~1M inodes) long
before gigabytes. **It changes nothing**: it reports, and prints the commands for you to
run. The order it prints them in matters, because purging after redirecting empties the new
location and leaves the old one just as full.

`--submit` runs the full inode census as a batch job, because a tree walk of that many
files on GPFS does not finish in a login session — measured, not assumed.

```bash
ubelix-notify.sh setup
ubelix-notify.sh submit myjob.sh
```

Tells you on Telegram when a job starts and when it ends, with the exit code and the tail
of its log. The part that is not obvious: **a job that is SIGKILLed cannot report on
itself**, and SIGKILL is how the interesting failures arrive here — cgroup OOM, `scancel`,
preemption on `job_gpu_preemptable`, node failure. So `submit` also arms a "reaper": a
1-CPU, 256 MB companion job held on `--dependency=afterany` that starts only once the
watched job is over, reads `sacct`, and reports what actually happened.

The two paths coordinate through advisory, per-attempt markers, so a normal job usually
sends one message. A genuine race may produce a duplicate; that is deliberate, because
silence after failed coordination is worse. Requeued attempts remain separate even though
they share a job id, and the reaper reads Slurm's restart count so a final SIGKILL cannot
inherit an earlier attempt's marker. When the hook and `sacct` disagree, the reaper sends
a correction. Slurm's own `--mail-type` stays on underneath as a backstop that survives
this toolkit being broken.

It installs on its own, without the rest of this guide:

```bash
skills/ubelix-notify/install.sh
```

## Group add-ons

Conventions that apply to one group only (shared storage layout, group permissions, how
its OnDemand apps are deployed) belong in a separate skill layered on top of `ubelix`, not
in this repository. Such a skill installs next to this one in `~/.claude/skills/` and can
assume everything here is already present.

Members of the Data Science Lab: install
[`dsl-unibe-ch/ubelix-agent-dsl`](https://github.com/dsl-unibe-ch/ubelix-agent-dsl) (private
to the lab) after this guide.

## Personalisation

`install.sh` creates `~/.config/ubelix-agent/preferences.md` — outside the checkout, so
`git pull` never touches it and it survives a re-clone. It records your *choices* (default
account, uv vs conda, where your data lives); what tools you actually have is detected by
`ubelix-facts.sh` at run time, so it cannot drift.

It also seeds your shell aliases and functions, via `ubelix-shortcuts.sh --hpc`, marked
**interactive-only** — a batch job never sources `.bashrc`, so an agent must understand
`sqm` when you say it while writing the full `squeue` line into the job script.

A global install wires it into both tools that support imports: Claude Code reads it via
`@`-import from `~/.claude/CLAUDE.md`, and `install.sh` inlines it into `~/.codex/AGENTS.md`
for Codex. It is personal, so project installs deliberately leave it out.

## Layout

```
AGENTS.md                       always-on rules — read by every tool, every turn
CLAUDE.md                       imports AGENTS.md, points at the skill
.github/copilot-instructions.md same content, where Copilot looks
skills/ubelix/                  the skill — self-contained, so copying this one
                                directory gives an agent everything it needs
  SKILL.md                      the procedure: orient → choose → write → validate → submit
  bin/ubelix-facts.sh           live cluster state
  bin/sbatch-preflight.sh       validate a job script before submitting
  bin/ubelix-cleanup.sh         $HOME quota: what is eating it, how to fix it
  bin/ubelix-shortcuts.sh       your shell aliases → preferences table
  templates/*.sh                cpu, gpu, array and smoke-test job scripts
  templates/preferences.md      seed for ~/.config/ubelix-agent/preferences.md
  references/slurm.md           accounts/partitions/QoS, arrays, dependencies, billing
  references/storage.md         home vs workspace vs scratch, quotas, the inode trap
  references/software.md        Lmod, Python environments
  references/containers.md      Apptainer
  references/ondemand.md        the web UI and its limits
  references/failures.md        symptom → cause → fix
  references/upstream.md        where the official docs for each topic live
skills/ubelix-notify/           optional: job start/finish/failure notifications
  SKILL.md                      how the two notification paths fit together
  bin/ubelix-notify.sh          setup, send, submit, watch, reap
  templates/notify-hook.sh      the snippet a job script sources
  install.sh                    installs this layer ON ITS OWN, no guide required
bin/, templates/                symlinks into the skill, for convenience at the repo root
tests/run-tests.sh              unit tests for the parsers
tests/notify-tests.sh           unit tests for the notifier, no token or network needed
tests/install-tests.sh          installer must not destroy existing files
tests/live-tests.sh             preflight vs `sbatch --test-only`, must agree
install.sh
```

The skill being self-contained is what makes `--project` work: one `cp -R` and a colleague
has the commands, templates and references without cloning this repo.

The split matters for context cost. `AGENTS.md` is short because every tool reads it on
every turn. The reference files are long because they are only loaded when relevant.

## Checking it works

The commands, in about a minute:

```bash
ubelix-facts.sh                                    # should describe YOUR accounts
sbatch-preflight.sh templates/gpu-job.sh           # "clean."
cd ~ && cp ~/ubelix-agent-guide/templates/smoke-test.sh .
sbatch-preflight.sh smoke-test.sh && sbatch smoke-test.sh
sacct -j <id> --format=JobID,State,Elapsed         # COMPLETED
```

Submit from `$HOME` or a workspace, never `/tmp` — that is the point of the node-local
check, and running it from `/tmp` is a good way to watch the check fire.

That the *agent* picked it up is a separate question. Ask it something cluster-shaped —
"write me a job to train on one GPU for 4 hours" — and watch for three things: it runs
`ubelix-facts.sh` instead of inventing a partition, it names a real partition/QoS pair, and
it preflights before submitting. If it does none of those, the install did not take: check
that `~/.claude/CLAUDE.md` contains the `ubelix-agent-guide` block and that
`~/.claude/skills/ubelix` is a live symlink.

## Contributing

The useful contributions are new entries in `references/failures.md` and new checks in
`sbatch-preflight.sh`. When something bites you, add the symptom, the cause and the fix —
that is what stops it biting the next person.

Keep current numbers out of the prose. If you find yourself writing "the cap is 4", the
right change is a check in `sbatch-preflight.sh` that reads the cap instead.

## Sources

Official documentation: <https://hpc-unibe-ch.github.io/> —
authoritative for policy, and always outranked by the live cluster for current limits.
`skills/ubelix/references/upstream.md` maps each topic to its page.

## License

MIT — see [LICENSE](LICENSE).

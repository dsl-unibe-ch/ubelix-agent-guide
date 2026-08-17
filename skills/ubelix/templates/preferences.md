# My UBELIX preferences

Personal, not shared. Lives at `~/.config/ubelix-agent/preferences.md`, outside the guide's
git checkout, so updating the guide never touches it and it survives a re-clone.

Record **choices** here, not facts. Which tools you have is detected by `ubelix-facts.sh` at
run time; what you *prefer* is what belongs in this file. Anything you write here overrides
the guide's defaults.

Agents: when the user states a durable preference about how they work on this cluster,
append it to the relevant section below rather than only remembering it for the session.

---

## Defaults

<!-- Which account/partition/QoS should be assumed when the user does not say.
     Delete a line rather than leaving it wrong. -->

- Account: `gratis` unless I say otherwise. Always ask before anything on `paygo`.
- CPU work: `epyc2` / `job_gratis`
- GPU work: `gpu-invest` / `job_gpu_preemptable`

## Environments

<!-- e.g. "Use uv, not conda." / "Containers over venvs for anything with CUDA." -->

## Storage

<!-- Where your projects and scratch live, so the agent stops guessing.
     e.g. "Project data goes in /storage/research/<project>, never $HOME." -->

## Conventions

<!-- Anything about how you like job scripts written: naming, log layout,
     checkpointing habits, whether you want --requeue by default. -->

---

## My shell shortcuts

**These are interactive-only.** A batch job runs a non-login, non-interactive shell: aliases
are not expanded and `.bashrc` is skipped. So use the shortcut when talking to me, and write
the **expansion** into any job script.

Regenerate this table any time with `ubelix-shortcuts.sh --hpc`.

| Shortcut | Expands to | Source |
|---|---|---|

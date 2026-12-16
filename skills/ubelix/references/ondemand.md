# OnDemand sessions

UBELIX OnDemand is the web interface: file browser, terminal, and interactive apps
(JupyterLab, RStudio, VS Code / code-server, desktop, Streamlit).

## The thing to internalise

**An OnDemand session is a Slurm job.** It runs on a compute node, holds an allocation, and
ends when its wall clock does. It is not a login node and not a persistent machine.

```bash
env | grep ^SLURM_JOB
```

`SLURM_JOB_PARTITION`, `SLURM_JOB_QOS` and `SLURM_JOB_END_TIME` tell you what you are
sitting in and how long you have. Before starting anything long inside a session, check the
time remaining — work that outlives the session dies with it.

Consequences that catch people:

- The GPU you see in `nvidia-smi` is the one this *session* was given. A batch job you
  submit will get something else, possibly a different model with different VRAM.
- The session counts against your per-user QoS caps. A session holding an H100 can be the
  reason a submitted job is rejected with `QOSMaxGRESPerUser`.
- Anything you want to survive belongs in a workspace or scratch, written as you go.

Long work should be submitted with `sbatch` from inside the session, not run in the
session's own terminal. The session is for editing, exploring and short tests.

## Requesting a session

The launch form maps onto Slurm directives: partition, QoS, account, CPUs, memory, GPU,
wall time. The same pairing rules apply — a QoS the partition does not accept is rejected
at launch. Ask for what you need, not the maximum: a smaller session starts sooner.

## VS Code / code-server

Runs as a job on a compute node. The integrated terminal is that node's shell.

If a CLI installed inside VS Code is not found, it is a `PATH` problem — VS Code server
extensions install under `~/.vscode-server/`, which is not on the default `PATH` in a
non-login shell. Use the absolute path, or extend `PATH` in the job script.

Extensions and their caches also live in `~/.vscode-server/` and contribute meaningfully to
the `$HOME` file-count quota. Worth knowing when `quota` shows inodes climbing with no
obvious cause.

## Jupyter

The kernel is the session's job. Restarting a kernel does not restart the job; ending the
session kills everything.

To use your own environment as a kernel, register it once:

```bash
source /storage/research/<project>/envs/myenv/bin/activate
python -m ipykernel install --user --name myenv --display-name "myenv"
```

Notebooks belong in a workspace, not in scratch — scratch is purged.

## Deploying a new OnDemand app

Interactive apps are Batch Connect apps: a repository with `form.yml`, `submit.yml.erb` and
`template/` scripts, deployed by UBELIX IT. A pattern that works well is a public
repo holding the app definition, with the heavy parts (model weights, unpublished code) in
a container on research storage that the job binds at runtime.

Check `role: batch_connect` and `cluster: ubelix` in `submit.yml.erb`, and validate the
YAML and `bash -n` the template scripts before handing anything over. If the container
holds unpublished material, check its permissions with `getfacl` first — `other::r-x` on
research storage means every UBELIX user can read it.

Deployment itself goes through UBELIX IT support.

### Who can see an app

Visibility is not set in the app files: typical apps' `manifest.yml`, `form.yml` and
`submit.yml.erb` name no group, and the deployed directories are world-readable. Access is
granted on the UBELIX/OnDemand side through a per-app group (for example
`<group>-ood-<app>`), which IT creates and which the project owner maintains. To avoid managing people by hand, IT can
make a larger group (for example the project's `rs_<project>` storage group) a member of it.

Whether that nesting reaches a user is **not visible from the cluster**: `getent group
<group>` prints only direct members, and `id <user>` showed none of the nested ones when
checked. The reliable test is a login as a user who is only in the nested group. If they do
not see the app, ask IT whether OnDemand resolves nested groups, or add the people directly.
`id <user>` is a quick check that an account exists (a stale group entry can list a user
that `id` reports as "no such user").

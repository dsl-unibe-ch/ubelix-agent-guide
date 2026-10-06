# Slurm on UBELIX

Read the live values with `ubelix-facts.sh`. This file explains the model; it does not
list current limits, because those drift.

## The account / partition / QoS triple

Slurm here decides three things separately, and all three must agree:

- **`--account`** — who pays. `gratis` (free), `paygo` (billed, needs `--wckey`),
  `invest` (prepaid by a group), `teaching` (needs a reservation).
- **`--partition`** — which hardware. Each partition publishes an `AllowQos` list.
- **`--qos`** — the limits: wall time, job count, and per-user caps per GPU type.

Your account grants a set of QoS. The partition accepts a set of QoS. You need one in
both sets. This intersection is what `ubelix-facts.sh` prints under *PARTITIONS I CAN USE*
and *MY ACCOUNTS -> QOS*.

```bash
sacctmgr -nP show assoc user=$USER format=Account,QOS       # what you hold
scontrol show partition <name> | tr ' ' '\n' | grep AllowQos # what it takes
sqos                                                         # the caps themselves
```

### Free vs billed

`gratis` costs nothing and is what to draft against when the user holds it. `paygo` bills a
project and needs `--wckey=<PROJECT>`; never submit on it unless the user asked. State the
account before any real submission, and ask first only when it is billed or ambiguous.

`gpu-invest` with `job_gpu_preemptable` is the interesting case: it is **free**, and it
gets you onto the same H100/RTX4090 nodes as the billed `gpu` partition, by using investor
capacity that is currently idle. The catch is preemption — see below.

### Preemption

A preemptable QoS means your job can be killed when the investing group wants its nodes
back. Slurm then **requeues it from the beginning**; it is not resumed or checkpointed for
you. Plan for it:

- checkpoint periodically and resume from the checkpoint on restart, or
- keep jobs short enough that losing one is cheap, or
- use a non-preemptable QoS and accept the tighter caps or the billing.

Set `--requeue` or `--no-requeue` explicitly so the behaviour is a decision, not a surprise.

## Wall time

```
effective limit = min(partition MaxTime, QoS MaxWall)      … usually
                = QoS MaxWall                              … if the QoS is flagged PartitionTimeLimit
```

Normally whichever is smaller wins, which is why a QoS documented as 96 h delivers 24 h on
a partition capped at 24 h.

The exception matters: a QoS carrying the **`PartitionTimeLimit`** flag is allowed to
exceed the partition's `MaxTime`, and only its own `MaxWall` binds. That is precisely how
the long-running CPU QoS gets past a shorter partition ceiling — without it, the advice to
use it for multi-day work would be impossible to follow.

```bash
sacctmgr -nP show qos format=Name,MaxWall,Flags     # which QoS carry the flag
```

`sbatch-preflight.sh` reads the flag from live state and computes the ceiling accordingly.

Never omit `--time`. The fallback is the partition `DefaultTime` — one hour — and the job
is killed there with `DUE TO TIME LIMIT`.

## Memory

`--mem` is per node; `--mem-per-cpu` is per allocated CPU. Set exactly one.

The GPU partitions define `DefMemPerCPU`, so leaving memory unset does not mean "as much as
the node has" — it means roughly 2 GB per CPU. This produces jobs that die in the dataloader
with no useful message. `epyc2` has no such default, but the investor CPU partitions do;
`ubelix-facts.sh` prints `DEFMEM/CPU` for each.

After a job, `seff <id>` and `sacct -j <id> --format=MaxRSS,ReqMem` tell you whether the
request matched what was used. Use them to size the next submission rather than guessing
upward.

## GPUs

```
#SBATCH --gres=gpu:<type>:<count>
```

The type string must match the cluster exactly — `ubelix-facts.sh` lists the current set.
Omitting the type is rejected at submit time. On `gpu` the message is
`You must request a GPU type to run in the gpu partition`; on `gpu-invest` with
`job_gpu_preemptable` it is `Must request GPU resources with qos job_gpu_preemptable`.

Three separate ceilings apply, and they are checked independently:

1. GPUs of that type on a single node.
2. Your per-user cap for that type under that QoS (`sqos`). A cap of `0` means unavailable.
3. Your total-GPU cap under that QoS.

A single request that exceeds (2) or (3) on its own is an immediate rejection — those QoS
carry `DenyOnLimit` — reported as `QOSMaxGRESPerUser`.

The same cap is also **summed over your running jobs**. A request that fits alone, submitted
while other jobs (or your OnDemand session) hold the GPUs, is accepted and then sits
`PENDING` with reason `QOSMaxGRESPerUser` until one of them ends. That is not a fault and
resubmitting does not help; check `squeue --me` for what is holding the cap.

Resources are also capped **per GPU** on the H100 nodes (92160 MB RAM and 16 CPUs each), so
4 GPUs allow at most `--mem=360G` and 64 CPUs. More is rejected at submit time with
`Requested resources exceed available resources per h100 GPU`.

**Multi-GPU on H100.** These are H100 NVL cards without NVLink (`nvidia-smi topo -m` shows
`NODE` for every pair). NCCL's direct peer-to-peer deadlocks there: every rank sits at 100 %
GPU utilisation inside the first collective, memory stays flat, nothing is logged. Set
`NCCL_P2P_DISABLE=1`. A plain `torch.distributed` smoke test can still pass, so passing it
does not rule this out.

To debug a hung job without queueing again, run steps inside the allocation you already
hold: `srun --jobid=<id> --overlap nvidia-smi`, and `py-spy dump --pid <pid>` for the stack
of each rank. Flat GPU memory means a stall; climbing memory means a slow load.

Inside the job, do **not** re-request the GPUs with `srun --gres=...`. The allocation
already holds them and the step will fail with `Invalid generic resource (gres)
specification`. Call the program directly.

## Job arrays

Preferred over a shell loop that calls `sbatch` N times — one submission, one job id,
better scheduling.

```
#SBATCH --array=0-99%10          # 100 tasks, at most 10 running at once
#SBATCH --output=slurm-%A_%a.out # %A array job id, %a task index
```

Always throttle with `%`. Flooding the queue hurts your fair-share priority for everything
else you run. `MaxArraySize` is a cluster setting; check with
`scontrol show config | grep MaxArray`.

Inside, `$SLURM_ARRAY_TASK_ID` selects the work item.

## Dependencies

```bash
jid=$(sbatch --parsable step1.sh)
sbatch --dependency=afterok:$jid step2.sh
```

`--parsable` prints just the job id, which is what you want when scripting. Useful kinds:
`afterok` (only if it succeeded), `afterany`, `afternotok`, `singleton` (serialise jobs
sharing a name).

## Monitoring

```bash
squeue --me                                              # what is queued and running
squeue --me --start                                      # estimated start times
squeue --me -o '%.10i %.9P %.20j %.8T %.10M %.6D %R'     # with the pending reason
scontrol show job <id>                                   # everything about one job
sacct -j <id> --format=JobID,JobName,State,Elapsed,MaxRSS,ReqTRES,ExitCode
sacct -u $USER -S today --format=JobID,State,Elapsed     # today's history
seff <id>                                                # efficiency after completion
agent-scancel.sh <id>                                    # cancel a job you submitted
```

Agents cancel only through `agent-scancel.sh`, and only jobs they tagged with
`--comment=ubelix-agent` (AGENTS.md, rule 13). Never `scancel -u $USER` or
`scancel --name=...`: those also kill the user's own jobs, including the OnDemand or
tunnel session the agent may be running in.

Pending with reason `Priority` or `Resources` is normal, not a fault. The GPU partitions
are often fully allocated and multi-hour waits are routine; on `gpu-invest` an estimate of
a day or more has been seen for a 10-minute test. Check `squeue --me --start`, report the
estimate, and stop — do not poll in a loop.

`(ReqNodeNotAvail, UnavailableNodes:gnodeNN)` means a node is drained or reserved and is
being skipped; your job is still schedulable elsewhere. Read the estimate from
`squeue --start`, not the reason.

To estimate a start time without submitting, use `sbatch --test-only <same flags>`. It
validates the request against live limits and prints the node and time it would start.
Pass a single partition: with `--partition=epyc2,gpu` and one `--qos`, Slurm tries that QoS
on both and fails with `Invalid qos specification`.

## Interactive work

```bash
srun --partition=epyc2 --qos=job_gratis --account=gratis \
     --cpus-per-task=4 --mem=8G --time=01:00:00 --pty bash
```

For GPU work, add `--gres=gpu:rtx4090:1` and use a GPU partition/QoS pair. The `paygo`
account also has `job_interactive`, which trades a shorter wall clock for higher priority.

The OnDemand web interface is the other route; see `ondemand.md`.

## Billing

Cost scales with what you *reserve*, not what you use, weighted across CPU, memory and GPU
(`TRESBillingWeights` on each partition). Asking for a whole node to run a single-threaded
script is charged as a whole node. Right-size with `seff` after the first run.

# Authoritative documentation

Official UBELIX user guide: <https://hpc-unibe-ch.github.io/>
Source repository: <https://github.com/hpc-unibe-ch/hpc-unibe-ch.github.io>
Service status: <https://ubelix.hpc.unibe.ch>

When this guide and the official documentation disagree, the official documentation wins —
and when the official documentation and the live cluster disagree, **the cluster wins**.
Published tables lag hardware changes; `sqos`, `sinfo` and `scontrol` do not.

| Topic | Page |
|---|---|
| Getting access | `firststeps/accessUBELIX/` |
| SSH login, key setup | `firststeps/loggingin/`, `firststeps/SSH-keys/` |
| Web interface login | `firststeps/loggingin-webui/` |
| Moving data | `firststeps/movingdata/` |
| CPU hardware | `hardware/cpu/` |
| GPU hardware | `hardware/gpu/` |
| Accounts, partitions, QoS | `runjobs/partitions/` |
| Slurm quickstart | `runjobs/scheduled-jobs/slurm-quickstart/` |
| Submitting jobs | `runjobs/scheduled-jobs/submission/` |
| Monitoring jobs | `runjobs/scheduled-jobs/monitoring-jobs/` |
| GPU jobs | `runjobs/scheduled-jobs/gpus/` |
| Interactive jobs | `runjobs/scheduled-jobs/interactive/` |
| Container jobs | `runjobs/scheduled-jobs/container-jobs/` |
| Job arrays | `runjobs/scheduled-jobs/throughput/` |
| Job dependencies | `runjobs/scheduled-jobs/dependencies/` |
| Investigating job failure | `runjobs/scheduled-jobs/investigating-job-failure/` |
| Checkpointing | `runjobs/scheduled-jobs/checkpointing/` |
| Fair share | `runjobs/scheduled-jobs/fair-share/` |
| Preemption | `runjobs/scheduled-jobs/preemption/` |
| OnDemand overview | `runjobs/ondemand/` |
| OnDemand Jupyter / RStudio / VS Code | `runjobs/ondemand/jupyter/`, `.../rstudio/`, `.../code-server/` |
| OnDemand troubleshooting | `runjobs/ondemand/troubleshooting/` |
| Lmod modules | `software/Lmod_modules/` |
| Python packages | `software/installing/python/` |
| R packages | `software/installing/r/` |
| EasyBuild | `software/installing/easybuild/` |
| Apptainer | `software/containers/apptainer/` |
| PyTorch / TensorFlow | `software/packages/pytorch/`, `software/packages/tensorflow/` |
| Storage overview | `storage/` |
| Quota | `storage/quota/` |
| Scratch | `storage/scratch/` |
| Costs overview | `costs/overview/` |
| Free tiers | `costs/freetier/` |
| Pay-as-you-go | `costs/paygo/` |
| Investments | `costs/investments/` |
| Storage costs | `costs/storage/` |
| Known issues | `support/issues/` |
| FAQ | `support/faq/` |
| Support / Data Science Lab | `support/`, `support/dsl/` |

Prefix each with `https://hpc-unibe-ch.github.io/`.

## Live commands that beat any document

```bash
ubelix-facts.sh                                    # all of the below, summarised
sqos                                               # your QoS caps
sinfo -o '%P %l %D %G'                             # partitions, time limits, GPUs
scontrol show partition <name>                     # AllowQos, MaxTime, DefMemPerCPU
sacctmgr -nP show assoc user=$USER format=Account,QOS
scontrol show config                               # MaxArraySize and friends
module spider <name>                               # real module names
quota                                              # size and file-count usage
```

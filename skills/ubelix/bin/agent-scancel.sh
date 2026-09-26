#!/usr/bin/env bash
# agent-scancel.sh — cancel Slurm jobs, but only the ones a coding agent submitted.
#
#   agent-scancel.sh <jobid> [<jobid> ...]
#
# A job qualifies only if it belongs to $USER and carries --comment=ubelix-agent, the tag
# agents put on every job they submit (AGENTS.md, rule 13). Everything else is refused:
# jobs the user submitted by hand, and above all the OnDemand or code-tunnel job the
# agent's own editor session may be running inside.
#
# Plain scancel cannot tell those apart, which is why agent permission systems block it
# and why install.sh allows this command instead. Slurm already stops you cancelling
# other users' jobs; this narrows it further to the agent's own.
#
# Exit 0 if every id was cancelled, 1 if any was refused, skipped or failed, 2 on usage.
set -uo pipefail

TAG=ubelix-agent

[ $# -gt 0 ] || { echo "usage: agent-scancel.sh <jobid> [<jobid> ...]" >&2; exit 2; }
command -v squeue >/dev/null 2>&1 || { echo "no squeue here — run this on a submit node" >&2; exit 1; }

rc=0
for id in "$@"; do
    # A bare number only: no arrays, no ranges, no --user or --name flags smuggled in.
    case "$id" in
        ''|*[!0-9]*) echo "REFUSE $id: not a plain job id" >&2; rc=1; continue ;;
    esac
    info=$(squeue -h -j "$id" -o '%u|%k|%j|%T' 2>/dev/null | head -n1)
    if [ -z "$info" ]; then
        echo "SKIP   $id: not in the queue" >&2; rc=1; continue
    fi
    IFS='|' read -r user comment name state <<<"$info"
    if [ "$user" != "$USER" ] || [ "$comment" != "$TAG" ]; then
        echo "REFUSE $id ($name, $state): owner=$user comment='$comment' — not tagged $TAG" >&2
        rc=1; continue
    fi
    if scancel "$id"; then
        echo "CANCEL $id ($name, $state)"
    else
        rc=1
    fi
done
exit $rc

# shellcheck shell=bash
# notify-hook.sh — source this near the top of a job script to be told when it starts
# and when it ends.
#
#   source ~/.local/bin/notify-hook.sh
#
# It announces the start immediately, and installs traps that announce the end with the
# exit code, the elapsed time and the tail of the job's own log.
#
# What it CANNOT catch, because the kernel gives a SIGKILLed process no chance to run
# anything: OOM kills by the cgroup, `scancel`, preemption, and node failure. Those are
# what `ubelix-notify.sh watch <jobid>` is for — it arms a companion job that reads sacct
# after the fact. Use both.
#
# To be told about a time limit or a preemption *before* it happens, the job must ask
# Slurm for a warning signal, and it must ask for the B: form so that the batch shell —
# not just the job steps — receives it:
#
#   #SBATCH --signal=B:TERM@60
#
# Sourcing this file must never be able to kill the job it is reporting on. Every call
# below is guarded, existing traps are chained rather than replaced, and sourcing twice
# is a no-op.

# Idempotence: sourcing twice must not send START twice or stack traps.
if [ -n "${_UBN_LOADED:-}" ]; then
    :
else
_UBN_LOADED=1

# Resolve the command. A batch job runs a non-login, non-interactive shell: it never
# sources .bashrc, so aliases are gone and PATH is only whatever the submitting shell
# exported. Look in the usual places rather than trusting PATH alone.
if [ -z "${UBELIX_NOTIFY_BIN:-}" ]; then
    for _c in \
        "$(command -v ubelix-notify.sh 2>/dev/null || true)" \
        "$HOME/.local/bin/ubelix-notify.sh" \
        "$HOME/.claude/skills/ubelix-notify/bin/ubelix-notify.sh"
    do
        [ -n "$_c" ] && [ -x "$_c" ] && { UBELIX_NOTIFY_BIN="$_c"; break; }
    done
    unset _c
fi

if [ -z "${UBELIX_NOTIFY_BIN:-}" ]; then
    echo "notify-hook: ubelix-notify.sh not found; continuing without notifications" >&2
else
    export UBELIX_NOTIFY_BIN
    export UBELIX_NOTIFY_T0="${UBELIX_NOTIFY_T0:-$(date +%s)}"

    # Slurm exports no variable holding the log paths, so resolve them once here and hand
    # them to the notifier, which uses them for the failure tail. One scontrol call.
    if [ -n "${SLURM_JOB_ID:-}" ] && command -v scontrol >/dev/null 2>&1; then
        _ubn_info=$(scontrol show job "$SLURM_JOB_ID" 2>/dev/null || true)
        UBELIX_NOTIFY_OUT=$(printf '%s' "$_ubn_info" | sed -n 's/.*StdOut=\([^[:space:]]*\).*/\1/p' | head -1)
        UBELIX_NOTIFY_ERR=$(printf '%s' "$_ubn_info" | sed -n 's/.*StdErr=\([^[:space:]]*\).*/\1/p' | head -1)
        export UBELIX_NOTIFY_OUT UBELIX_NOTIFY_ERR
        unset _ubn_info
    fi

    # Chain, do not clobber. A job script may already have installed its own cleanup
    # handler — silently replacing it would delete the user's checkpointing.
    # `trap -p` prints:  trap -- 'body' SIGNAL   with embedded ' written as '\''
    _ubn_prev() {
        local sig="$1" line
        line=$(trap -p "$sig" 2>/dev/null) || return 0
        [ -n "$line" ] || return 0
        line=${line#trap -- }
        line=${line% "$sig"}
        # strip the outer single quotes and un-escape the embedded ones
        line=${line#\'}
        line=${line%\'}
        printf '%s' "${line//\'\\\'\'/\'}"
    }
    _UBN_PREV_EXIT=$(_ubn_prev EXIT)
    _UBN_PREV_TERM=$(_ubn_prev TERM)
    _UBN_PREV_USR1=$(_ubn_prev USR1)

    _ubn_run_prev() {
        [ -n "${1:-}" ] || return 0
        eval "$1" || true
    }

    # Guard against double-firing: the EXIT trap runs after a signal trap has already
    # reported the end.
    _ubn_sent=0

    _ubn_finish() {
        local rc="$1"
        [ "${_ubn_sent}" = 1 ] && return 0
        _ubn_sent=1
        "$UBELIX_NOTIFY_BIN" finish "$rc" --quiet >/dev/null 2>&1 || true
    }

    # $? must be captured on the very first line: anything else overwrites it.
    _ubn_on_exit() {
        local rc=$?
        _ubn_run_prev "${_UBN_PREV_EXIT:-}"
        _ubn_finish "$rc"
        return 0
    }

    # SIGTERM is terminal: Slurm is about to kill this job (time limit, or preemption).
    # Report the end, then re-raise so the job's own cleanup and Slurm's accounting see
    # the signal they expect and the recorded exit status stays truthful (143).
    _ubn_on_term() {
        _ubn_run_prev "${_UBN_PREV_TERM:-}"
        [ "${_ubn_sent}" = 1 ] || { _ubn_sent=1
            "$UBELIX_NOTIFY_BIN" finish "signal-TERM" --quiet >/dev/null 2>&1 || true; }
        trap - TERM EXIT
        kill -s TERM $$ 2>/dev/null || true
    }

    # SIGUSR1 is NOT terminal — it is the "your wall clock is nearly up" warning people
    # request with --signal=B:USR1@300. Its DEFAULT action, however, is to terminate with
    # 138, so re-raising it here would kill the job early. Report a warning and carry on;
    # the job keeps running and the real end is still reported by the EXIT trap.
    _ubn_on_usr1() {
        _ubn_run_prev "${_UBN_PREV_USR1:-}"
        "$UBELIX_NOTIFY_BIN" warn USR1 --quiet >/dev/null 2>&1 || true
        return 0
    }

    trap '_ubn_on_exit' EXIT
    trap '_ubn_on_term' TERM
    trap '_ubn_on_usr1' USR1

    # Announce the start. `|| true` matters: the job script runs under `set -e`, and a
    # network blip reaching Telegram must not abort the actual work.
    "$UBELIX_NOTIFY_BIN" start --quiet >/dev/null 2>&1 || true
fi

fi   # _UBN_LOADED

#!/usr/bin/env bash
# ubelix-notify.sh — tell me when my Slurm job starts, finishes or dies.
#
#   ubelix-notify.sh setup                    configure Telegram / mail (interactive)
#   ubelix-notify.sh test                     send a test message
#   ubelix-notify.sh config                   show effective config (token redacted)
#   ubelix-notify.sh submit <script> [args]   sbatch it AND arm the safety net
#   ubelix-notify.sh watch <jobid>            arm the safety net for a job already queued
#   ubelix-notify.sh reap <jobid>             report a finished job (run by the reaper)
#   ubelix-notify.sh start                    announce "started" (run by the in-job hook)
#   ubelix-notify.sh finish <exitcode>        announce "ended"   (run by the in-job hook)
#   ubelix-notify.sh hook-path                print the path of the sourceable hook
#
# Options: --dry-run  print the message instead of sending it
#          --quiet    no stdout on success
#
# A Slurm job that is SIGKILLed — OOM, scancel, preemption, node failure — cannot run
# its own exit trap. So notification comes from two places: an in-job hook for speed and
# detail, and a tiny "reaper" job held on --dependency=afterany that reads sacct and
# reports the truth. They deduplicate through a marker file, so a normal job sends one
# message, not two.
#
# Exit 0 = sent (or nothing to send). 1 = delivery/submission failed. 2 = usage error.
#
set -uo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
    _t=$(readlink "$SELF")
    case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname -- "$SELF")/$_t" ;; esac
done
SELF=$(cd -- "$(dirname -- "$SELF")" && pwd)/$(basename -- "$SELF")
HERE=$(dirname -- "$SELF")

# This script is deliberately standalone: it does NOT source _ubelix_lib.sh, so it can be
# installed on its own without the rest of the guide.

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RED=$'\033[31m'; C_YEL=$'\033[33m'; C_GRN=$'\033[32m'
    C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
else
    C_RED=''; C_YEL=''; C_GRN=''; C_DIM=''; C_BLD=''; C_OFF=''
fi

CONF="${UBELIX_NOTIFY_CONF:-$HOME/.config/ubelix-agent/notify.conf}"
STATE_DIR="${UBELIX_NOTIFY_STATE:-$HOME/.cache/ubelix-notify}"

DRY=0; QUIET=0

die()  { printf '%s%s%s\n' "$C_RED" "$*" "$C_OFF" >&2; exit 1; }
warn() { printf '%s! %s%s\n' "$C_YEL" "$*" "$C_OFF" >&2; }
say()  { [ "$QUIET" = 1 ] || printf '%s\n' "$*"; }
note() { [ "$QUIET" = 1 ] || printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
have() { command -v "$1" >/dev/null 2>&1; }

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

# ----------------------------------------------------------------------- config
#
# The config is NOT sourced. Sourcing a file that holds a bot token means any stray
# backtick in it executes as the user, on every job, on every node. It is parsed as
# strict KEY=VALUE instead: keys are [a-z_], the value is everything after the first
# '=' with surrounding whitespace and one optional layer of quotes removed.

declare -A CFG=()

CFG_DEFAULTS='
transport=telegram
telegram_token=
telegram_chat=
mail_to=
events=start,end
array_mode=summary
log_tail=12
min_seconds=0
timeout=15
reaper=1
reaper_account=gratis
reaper_partition=epyc2
reaper_qos=job_gratis
reaper_time=00:05:00
reaper_mem=256M
mail_auto=1
mail_type=END,FAIL,TIME_LIMIT
'

# parse_conf <file>  ->  key<TAB>value lines. Unknown/malformed lines are reported on
# stderr rather than silently dropped: a typo'd key is why nothing arrives.
parse_conf() {
    [ -f "$1" ] || return 0
    awk '
        { sub(/\r$/, "") }
        /^[[:space:]]*($|#)/ { next }
        {
            line = $0
            if (line !~ /=/) { print FILENAME ":" NR ": not KEY=VALUE: " line > "/dev/stderr"; next }
            k = line; sub(/=.*/, "", k)
            v = line; sub(/^[^=]*=/, "", v)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            if (k !~ /^[a-z][a-z0-9_]*$/) { print FILENAME ":" NR ": bad key: " k > "/dev/stderr"; next }
            # strip one layer of matching quotes, if present
            if (v ~ /^".*"$/ || v ~ /^'"'"'.*'"'"'$/) v = substr(v, 2, length(v) - 2)
            print k "\t" v
        }
    ' "$1"
}

load_config() {
    local k v
    while IFS='=' read -r k v; do
        [ -n "$k" ] && CFG["$k"]="$v"
    done < <(printf '%s\n' "$CFG_DEFAULTS" | sed '/^$/d')

    if [ -f "$CONF" ]; then
        local perm
        perm=$(stat -c '%a' "$CONF" 2>/dev/null || echo "")
        case "$perm" in
            600|400) ;;
            "") ;;
            *) warn "$CONF is mode $perm — it holds a bot token. chmod 600 $CONF" ;;
        esac
        while IFS=$'\t' read -r k v; do
            [ -n "$k" ] && CFG["$k"]="$v"
        done < <(parse_conf "$CONF")
    fi
}

c() { printf '%s' "${CFG[$1]:-}"; }

# ------------------------------------------------------------------- formatting

# secs_to_human <seconds> -> "3h 04m", "12m 05s", "41s"
secs_to_human() {
    local s="${1:-0}"
    case "$s" in ''|*[!0-9]*) printf '?'; return ;; esac
    if   [ "$s" -ge 3600 ]; then printf '%dh %02dm' $((s/3600)) $(((s%3600)/60))
    elif [ "$s" -ge 60 ];   then printf '%dm %02ds' $((s/60)) $((s%60))
    else                         printf '%ds' "$s"
    fi
}

# slurm_elapsed_secs <[DD-]HH:MM:SS> -> seconds, or -1 if it is not a duration
slurm_elapsed_secs() {
    printf '%s' "${1:-}" | awk '
        {
            t = $0
            d = 0
            if (t ~ /^[0-9]+-/) { split(t, a, "-"); d = a[1]; t = a[2] }
            n = split(t, p, ":")
            if (n == 3)      { print d*86400 + p[1]*3600 + p[2]*60 + p[3] }
            else if (n == 2) { print d*86400 + p[1]*60 + p[2] }
            else             { print -1 }
            exit
        }
        END { if (NR == 0) print -1 }'
}

# state_verdict <slurm state> -> "<emoji>\t<word>\t<ok|bad|warn>"
# The state may carry a suffix, e.g. "CANCELLED by 130071".
state_verdict() {
    local s="${1:-}"
    s=${s%% by *}
    s=${s%%+}
    case "$s" in
        COMPLETED)      printf '\xe2\x9c\x85\tsucceeded\tok' ;;
        FAILED)         printf '\xe2\x9d\x8c\tfailed\tbad' ;;
        OUT_OF_MEMORY)  printf '\xf0\x9f\x92\xa5\tran out of memory\tbad' ;;
        TIMEOUT)        printf '\xe2\x8f\xb0\thit its time limit\tbad' ;;
        DEADLINE)       printf '\xe2\x8f\xb0\thit its deadline\tbad' ;;
        CANCELLED)      printf '\xf0\x9f\x9a\xab\twas cancelled\twarn' ;;
        PREEMPTED)      printf '\xe2\x99\xbb\xef\xb8\x8f\twas preempted\twarn' ;;
        REQUEUED)       printf '\xe2\x99\xbb\xef\xb8\x8f\twas requeued\twarn' ;;
        NODE_FAIL)      printf '\xf0\x9f\x94\x8c\tdied with the node\tbad' ;;
        BOOT_FAIL)      printf '\xf0\x9f\x94\x8c\tcould not boot its node\tbad' ;;
        RUNNING)        printf '\xf0\x9f\x9f\xa2\tis running\tok' ;;
        PENDING)        printf '\xe2\x8f\xb3\tis queued\tok' ;;
        *)              printf '\xe2\x9d\x93\tended in state %s\twarn' "${s:-UNKNOWN}" ;;
    esac
}

is_terminal_state() {
    local s="${1:-}"; s=${s%% by *}; s=${s%%+}
    case "$s" in
        COMPLETED|FAILED|OUT_OF_MEMORY|TIMEOUT|DEADLINE|CANCELLED|PREEMPTED|\
        NODE_FAIL|BOOT_FAIL|REVOKED|SPECIAL_EXIT) return 0 ;;
        *) return 1 ;;
    esac
}

# should_notify <event>  — is this event in the configured `events` list?
should_notify() {
    local want="$1" list
    list=",$(c events),"
    case "$list" in
        *,all,*)  return 0 ;;
        *,none,*) return 1 ;;
        *",$want,"*) return 0 ;;
        *) return 1 ;;
    esac
}

html_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# ------------------------------------------------------------------- transports

# tg_send <text-file>
tg_send() {
    local body="$1" token chat cfgfile rc out
    token=$(c telegram_token); chat=$(c telegram_chat)
    [ -n "$token" ] || { warn "no telegram_token in $CONF"; return 1; }
    [ -n "$chat" ]  || { warn "no telegram_chat in $CONF";  return 1; }
    have curl || { warn "curl not found"; return 1; }

    # The token goes in a 0600 --config file, never in argv: on a shared compute node
    # anyone running `ps` would otherwise read it straight off the command line.
    cfgfile=$(mktemp "${TMPDIR:-/tmp}/.ubnotify.XXXXXX") || return 1
    chmod 600 "$cfgfile"
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$token" > "$cfgfile"

    out=$(curl -sS --max-time "$(c timeout)" --retry 2 --retry-delay 2 \
              --config "$cfgfile" \
              -d "chat_id=$chat" \
              -d "parse_mode=HTML" \
              -d "disable_web_page_preview=true" \
              --data-urlencode "text@$body" 2>&1)
    rc=$?
    rm -f "$cfgfile"

    if [ "$rc" -ne 0 ]; then
        warn "telegram: curl failed (${rc}): $(printf '%s' "$out" | head -1)"
        return 1
    fi
    case "$out" in
        *'"ok":true'*) return 0 ;;
        *) warn "telegram refused it: $(printf '%s' "$out" | head -c 300)"; return 1 ;;
    esac
}

# mail_send <subject> <text-file>
mail_send() {
    local subject="$1" body="$2" to
    to=$(c mail_to)
    [ -n "$to" ] || { warn "no mail_to in $CONF"; return 1; }
    have mail || { warn "mail(1) not found"; return 1; }
    # MailDomain is unset on this cluster, so an unqualified address goes nowhere.
    case "$to" in *@*.*) ;; *) warn "mail_to '$to' is not a fully qualified address"; return 1 ;; esac
    sed -e 's/<[^>]*>//g' "$body" | mail -s "$subject" "$to"
}

# deliver <subject> <text-file>
deliver() {
    local subject="$1" body="$2" t sent=0 tried=0
    if [ "$DRY" = 1 ]; then
        printf '%s--- would send: %s ---%s\n' "$C_DIM" "$subject" "$C_OFF"
        cat "$body"
        printf '%s--- via: %s ---%s\n' "$C_DIM" "$(c transport)" "$C_OFF"
        return 0
    fi
    for t in $(printf '%s' "$(c transport)" | tr ',' ' '); do
        case "$t" in
            telegram) tried=1; tg_send "$body" && sent=1 ;;
            mail)     tried=1; mail_send "$subject" "$body" && sent=1 ;;
            none)     return 0 ;;
            *) warn "unknown transport: $t" ;;
        esac
    done
    [ "$tried" = 0 ] && { warn "transport is empty — nothing sent"; return 1; }
    [ "$sent" = 1 ] || return 1
    return 0
}

# ------------------------------------------------------------------ state files

marker() { printf '%s/%s.done' "$STATE_DIR" "$1"; }

# Record that the in-job hook already reported this job, and with what verdict, so the
# reaper can stay quiet unless it disagrees.
mark_reported() {
    local jobid="$1" verdict="$2"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    printf '%s\n' "$verdict" > "$(marker "$jobid")" 2>/dev/null || true
}

reported_verdict() {
    local f; f=$(marker "$1")
    [ -f "$f" ] && head -1 "$f" 2>/dev/null
}

# Keep the marker directory from becoming an inode problem in $HOME.
prune_markers() {
    [ -d "$STATE_DIR" ] || return 0
    find "$STATE_DIR" -maxdepth 1 -name '*.done' -mtime +7 -delete 2>/dev/null || true
}

# --------------------------------------------------------------- message bodies

# Everything the hook knows, straight out of the job's environment.
hook_body() {
    local kind="$1" exitcode="${2:-}" f="$3"
    local jid="${SLURM_JOB_ID:-?}" name="${SLURM_JOB_NAME:-?}"
    local host; host=$(hostname -s 2>/dev/null || echo '?')
    local started="${UBELIX_NOTIFY_T0:-}"
    local now; now=$(date +%s)
    local emoji word shape=""

    {
        if [ "$kind" = start ]; then
            printf '\xf0\x9f\x9f\xa2 <b>%s</b> started\n' "$(printf '%s' "$name" | html_escape)"
        else
            case "$exitcode" in
                0) emoji=$'\xe2\x9c\x85'; word="finished cleanly" ;;
                # The hook re-raises the signal after reporting, so this is the last
                # word the job gets in before Slurm kills it: time limit, or preemption.
                signal-TERM) emoji=$'\xe2\x8f\xb0'; word="was signalled (time limit or preemption)" ;;
                signal-USR1) emoji=$'\xe2\x8f\xb0'; word="got its warning signal" ;;
                signal-*)    emoji=$'\xe2\x9a\xa0\xef\xb8\x8f'; word="caught ${exitcode#signal-}" ;;
                *) emoji=$'\xe2\x9d\x8c'; word="failed (exit $exitcode)" ;;
            esac
            printf '%s <b>%s</b> %s\n' "$emoji" "$(printf '%s' "$name" | html_escape)" "$word"
        fi
        printf 'job <code>%s</code> on %s\n' "$jid" "$host"

        [ -n "${SLURM_JOB_PARTITION:-}" ] && shape="$SLURM_JOB_PARTITION"
        [ -n "${SLURM_JOB_QOS:-}" ]       && shape="${shape}/${SLURM_JOB_QOS}"
        [ -n "${SLURM_GPUS_ON_NODE:-}" ]  && shape="${shape} \xc2\xb7 ${SLURM_GPUS_ON_NODE} GPU"
        [ -n "${SLURM_CPUS_ON_NODE:-}" ]  && shape="${shape} \xc2\xb7 ${SLURM_CPUS_ON_NODE} CPU"
        # %b, not a bare format string: a partition name containing '%' would otherwise
        # be interpreted as a conversion spec.
        [ -n "$shape" ] && printf '%b\n' "$shape"

        if [ "$kind" != start ] && [ -n "$started" ]; then
            printf 'ran for %s\n' "$(secs_to_human $((now - started)))"
        fi
        if [ "$kind" = start ] && [ -n "${SLURM_JOB_END_TIME:-}" ]; then
            printf 'wall clock ends %s\n' "$(date -d "@${SLURM_JOB_END_TIME}" '+%H:%M' 2>/dev/null || echo '?')"
        fi

        if [ "$kind" != start ] && [ "$exitcode" != 0 ]; then
            log_tail_block
        fi
    } > "$f"
}

# The last few lines of the job's own stderr/stdout — the single most useful thing to put
# in a failure notification, and the reason not to just use Slurm's mail.
#
# Slurm exports no environment variable for the log paths, so the hook resolves them once
# via `scontrol show job` and passes them in. If it could not, this block is simply absent.
log_tail_block() {
    local n; n=$(c log_tail)
    case "$n" in ''|*[!0-9]*) return 0 ;; esac
    [ "$n" -gt 0 ] || return 0
    local f
    for f in "${UBELIX_NOTIFY_ERR:-}" "${UBELIX_NOTIFY_OUT:-}"; do
        [ -n "$f" ] && [ -r "$f" ] && [ -s "$f" ] || continue
        printf '\n<pre>'
        tail -n "$n" "$f" | cut -c1-200 | html_escape
        printf '</pre>\n'
        return 0
    done
}

# How many allocation rows does this job id have? More than one means it is an array,
# and the interesting thing is the tally, not any single task.
array_tasks() { sacct -j "$1" --allocations -n -P --format=JobID 2>/dev/null | grep -c '_'; }

# "97 succeeded, 3 failed" — one line, whatever the array's size.
array_tally() {
    sacct -j "$1" --allocations -n -P --format=State 2>/dev/null \
    | sed 's/ by .*//' \
    | sort | uniq -c | sort -rn \
    | awk '{ printf "%s%s %s", (NR>1 ? ", " : ""), $1, tolower($2) } END { print "" }'
}

# Everything sacct knows, for a job that is already over.
reap_body() {
    local jobid="$1" f="$2" row ntasks
    ntasks=$(array_tasks "$jobid")
    if [ "${ntasks:-0}" -gt 1 ]; then
        array_reap_body "$jobid" "$ntasks" "$f"
        return
    fi
    row=$(sacct_row "$jobid")
    local state name part acct qos elapsed exitc maxrss reqmem nodelist reason
    IFS='|' read -r state name part acct qos elapsed exitc maxrss reqmem nodelist reason <<< "$row"

    local emoji word sev
    IFS=$'\t' read -r emoji word sev <<< "$(state_verdict "$state")"

    {
        printf '%s <b>%s</b> %s\n' "$emoji" "$(printf '%s' "${name:-?}" | html_escape)" "$word"
        printf 'job <code>%s</code>' "$jobid"
        [ -n "$nodelist" ] && [ "$nodelist" != "None assigned" ] && printf ' on %s' "$nodelist"
        printf '\n'
        [ -n "$part" ] && printf '%s' "$part"
        [ -n "$qos" ]  && printf '/%s' "$qos"
        [ -n "$acct" ] && printf ' \xc2\xb7 %s' "$acct"
        [ -n "$part$acct" ] && printf '\n'
        # sacct writes "00:00:21"; the hook writes "21s". Same event, so same wording —
        # fall back to sacct's own string only if it is not a duration we understand.
        if [ -n "$elapsed" ]; then
            local esecs; esecs=$(slurm_elapsed_secs "$elapsed")
            if [ "$esecs" -ge 0 ] 2>/dev/null; then
                printf 'ran for %s\n' "$(secs_to_human "$esecs")"
            else
                printf 'ran for %s\n' "$elapsed"
            fi
        fi
        # MaxRSS is recorded against the job STEPS, never the allocation row, which is why
        # Slurm's own mail says "information not available here". Go and get it.
        maxrss=$(step_maxrss "$jobid")
        [ -n "$maxrss" ] && [ -n "$reqmem" ] && printf 'peak memory %s of %s requested\n' "$maxrss" "$reqmem"
        [ -n "$exitc" ] && [ "$exitc" != "0:0" ] && printf 'exit code %s\n' "$exitc"
        [ -n "$reason" ] && [ "$reason" != "None" ] && printf 'reason %s\n' "$(printf '%s' "$reason" | html_escape)"
    } > "$f"
}

# One message for a whole array, however many tasks it had.
array_reap_body() {
    local jobid="$1" ntasks="$2" f="$3"
    local name failed tally emoji
    name=$(sacct -j "$jobid" --allocations -n -P --format=JobName 2>/dev/null | head -1)
    tally=$(array_tally "$jobid")
    failed=$(sacct -j "$jobid" --allocations -n -P --format=State 2>/dev/null \
             | sed 's/ by .*//' | grep -cvx 'COMPLETED')

    if [ "${failed:-0}" -eq 0 ]; then emoji=$'\xe2\x9c\x85'; else emoji=$'\xe2\x9d\x8c'; fi

    {
        printf '%s <b>%s</b> array finished\n' "$emoji" "$(printf '%s' "${name:-?}" | html_escape)"
        printf 'job <code>%s</code> \xc2\xb7 %s tasks\n' "$jobid" "$ntasks"
        printf '%s\n' "$tally"
        if [ "${failed:-0}" -gt 0 ]; then
            printf '\nfailed tasks:\n<pre>'
            sacct -j "$jobid" --allocations -n -P --format=JobID,State 2>/dev/null \
                | sed 's/ by .*//' | awk -F'|' '$2 != "COMPLETED" { print $1 "  " $2 }' \
                | head -20 | html_escape
            printf '</pre>\n'
        fi
    } > "$f"
}

# One pipe-delimited allocation row. `--allocations` collapses the .batch/.extern steps,
# which otherwise triple every job.
sacct_row() {
    sacct -j "$1" --allocations -n -P \
        --format=State,JobName,Partition,Account,QOS,Elapsed,ExitCode,MaxRSS,ReqMem,NodeList,Reason \
        2>/dev/null | head -1
}

sacct_state() { sacct_row "$1" | cut -d'|' -f1; }

# The largest MaxRSS across the job's steps. sacct reports it in whatever unit it likes,
# usually kilobytes ("5645469K"), which is unreadable in a phone notification — so
# normalise to KiB and print it back in a sensible unit.
step_maxrss() {
    sacct -j "$1" -n -P --format=MaxRSS 2>/dev/null \
    | awk '
        /^[0-9]/ {
            v = $0; u = v
            sub(/^[0-9.]+/, "", u); sub(/[A-Za-z]+$/, "", v)
            m = (u == "M" ? 1024 : u == "G" ? 1048576 : u == "T" ? 1073741824 : 1)
            kb = v * m
            if (kb > best) best = kb
        }
        END {
            if (best <= 0) exit
            if      (best >= 1073741824) printf "%.1fT\n", best / 1073741824
            else if (best >= 1048576)    printf "%.1fG\n", best / 1048576
            else if (best >= 1024)       printf "%.0fM\n", best / 1024
            else                         printf "%dK\n", best
        }'
}

# ------------------------------------------------------------------ subcommands

# Telegram allows roughly one message per second per chat. A 1000-task array reporting
# start and end would be 2000 messages: the bot gets rate-limited, and the useful ones are
# buried. `array_mode` decides who is allowed to speak.
#
#   each     — every task notifies (only sane for small arrays)
#   summary  — only task 0 announces the start; the end is left to the reaper, which is
#              armed on the array job id and therefore fires once, when all tasks are done
#   off      — array tasks never notify individually
#
# Returns 0 if this task may send the given event.
array_allows() {
    local event="$1" mode; mode=$(c array_mode)
    [ -n "${SLURM_ARRAY_TASK_ID:-}" ] || return 0      # not an array task
    case "$mode" in
        each) return 0 ;;
        off)  return 1 ;;
        summary|*)
            [ "$event" = start ] || return 1
            [ "${SLURM_ARRAY_TASK_ID}" = "${SLURM_ARRAY_TASK_MIN:-0}" ]
            ;;
    esac
}

cmd_send_start() {
    should_notify start || { note "start notifications are off"; return 0; }
    array_allows start || { note "array_mode=$(c array_mode): task ${SLURM_ARRAY_TASK_ID:-?} stays quiet"; return 0; }
    prune_markers
    local f; f=$(mktemp "${TMPDIR:-/tmp}/.ubnotify-msg.XXXXXX") || die "mktemp failed"
    hook_body start "" "$f"
    deliver "job ${SLURM_JOB_NAME:-?} (${SLURM_JOB_ID:-?}) started" "$f"
    local rc=$?
    rm -f "$f"
    return $rc
}

cmd_send_finish() {
    local exitcode="${1:-0}"
    local jid="${SLURM_JOB_ID:-}"

    if ! array_allows end; then
        note "array_mode=$(c array_mode): leaving the end report to the reaper"
        return 0
    fi

    # A job that barely ran is usually a typo, not news. Configurable, off by default.
    local floor; floor=$(c min_seconds)
    case "$floor" in ''|*[!0-9]*) floor=0 ;; esac
    if [ -n "${UBELIX_NOTIFY_T0:-}" ] && [ "$floor" -gt 0 ]; then
        local ran=$(( $(date +%s) - UBELIX_NOTIFY_T0 ))
        if [ "$ran" -lt "$floor" ] && [ "$exitcode" = 0 ]; then
            note "ran ${ran}s < min_seconds=${floor} — staying quiet"
            [ -n "$jid" ] && mark_reported "$jid" "ok"
            return 0
        fi
    fi

    if [ "$exitcode" = 0 ]; then
        should_notify end || { [ -n "$jid" ] && mark_reported "$jid" "ok"; return 0; }
    else
        should_notify end || should_notify fail || { [ -n "$jid" ] && mark_reported "$jid" "bad"; return 0; }
    fi

    local f; f=$(mktemp "${TMPDIR:-/tmp}/.ubnotify-msg.XXXXXX") || die "mktemp failed"
    hook_body finish "$exitcode" "$f"
    deliver "job ${SLURM_JOB_NAME:-?} (${jid:-?}) ended: exit $exitcode" "$f"
    local rc=$?
    rm -f "$f"

    # Claim the job even if delivery failed: a failed send is not a reason for the reaper
    # to duplicate a message the user may yet receive on the mail backstop.
    [ -n "$jid" ] && mark_reported "$jid" "$([ "$exitcode" = 0 ] && echo ok || echo bad)"
    return $rc
}

cmd_reap() {
    local jobid="${1:-}"
    [ -n "$jobid" ] || { echo "reap needs a job id" >&2; return 2; }
    have sacct || die "no sacct here — the reaper must run on the cluster"

    # sacct does not write the terminal state the instant the job ends; Slurm's own
    # mailwrapper.sh sleeps 20s for exactly this reason. Poll instead of guessing.
    local state="" waited=0
    while [ "$waited" -lt 180 ]; do
        state=$(sacct_state "$jobid")
        [ -n "$state" ] && is_terminal_state "$state" && break
        sleep 10; waited=$((waited + 10))
    done
    if [ -z "$state" ]; then
        warn "sacct knows nothing about job $jobid after ${waited}s"
        return 1
    fi
    if ! is_terminal_state "$state"; then
        warn "job $jobid is still $state after ${waited}s — not reporting"
        return 1
    fi

    local emoji word sev
    IFS=$'\t' read -r emoji word sev <<< "$(state_verdict "$state")"

    # The hook already spoke. Stay quiet unless sacct disagrees with what it claimed —
    # a job that exits 0 and is then recorded OUT_OF_MEMORY is exactly the case where a
    # second, corrected message is worth the noise.
    local claimed; claimed=$(reported_verdict "$jobid")
    if [ -n "$claimed" ]; then
        if [ "$claimed" = "$sev" ] || { [ "$claimed" = ok ] && [ "$sev" = ok ]; }; then
            note "hook already reported job $jobid as $claimed — nothing to add"
            rm -f "$(marker "$jobid")"
            return 0
        fi
        note "hook said '$claimed', sacct says '$state' — sending a correction"
    fi

    should_notify end || should_notify fail || { note "end notifications are off"; return 0; }

    local f; f=$(mktemp "${TMPDIR:-/tmp}/.ubnotify-msg.XXXXXX") || die "mktemp failed"
    reap_body "$jobid" "$f"
    deliver "job $jobid ${word}" "$f"
    local rc=$?
    rm -f "$f" "$(marker "$jobid")"
    prune_markers
    return $rc
}

# Submit the companion job that reports the truth when the hook cannot.
arm_reaper() {
    local jobid="$1" args rid
    [ "$(c reaper)" = 1 ] || { note "reaper disabled in config"; return 0; }
    have sbatch || { warn "no sbatch here — cannot arm the reaper"; return 1; }

    # The reaper runs on some other node, which does NOT share /tmp, /var/tmp or
    # /scratch/local with this one. A config or state directory sitting on any of those
    # is simply absent when the reaper looks for it, and the failure is silent.
    local p
    for p in "$CONF" "$STATE_DIR"; do
        case "$p" in
            /tmp/*|/var/tmp/*|/scratch/local/*)
                warn "$p is node-local — the reaper runs elsewhere and will not see it"
                warn "put it on /storage or /scratch/network instead" ;;
        esac
    done

    mkdir -p "$STATE_DIR" 2>/dev/null || true

    # Cheap and non-preemptable on purpose: this job's whole point is to outlive the one
    # it is watching. --wrap keeps it to a single line, so there is no generated script
    # sitting on a filesystem the compute node may not share.
    local sbargs=(
        --parsable
        --job-name="notify-$jobid"
        --dependency=afterany:"$jobid"
        --kill-on-invalid-dep=yes
        --account="$(c reaper_account)"
        --partition="$(c reaper_partition)"
        --qos="$(c reaper_qos)"
        --time="$(c reaper_time)"
        --mem="$(c reaper_mem)"
        --nodes=1 --ntasks=1 --cpus-per-task=1
        --output=/dev/null
        --error="$STATE_DIR/reaper-$jobid.err"
        --wrap="'$SELF' reap $jobid"
    )
    rid=$(sbatch "${sbargs[@]}" 2>"$STATE_DIR/reaper-submit.err")
    if [ -n "$rid" ]; then
        # sbatch writes its cost banner to stderr even on success, so the capture file is
        # never empty. Drop it rather than leaving a "no costs" banner looking like an error.
        rm -f "$STATE_DIR/reaper-submit.err"
        say "  safety net: job $rid will report on $jobid whatever happens to it"
        return 0
    fi
    warn "could not submit the reaper for $jobid:"
    sed 's/^/    /' "$STATE_DIR/reaper-submit.err" >&2
    warn "the in-job hook and Slurm mail still apply; only the SIGKILL cases are uncovered"
    return 1
}

cmd_watch() {
    local jobid="${1:-}"
    [ -n "$jobid" ] || { echo "watch needs a job id" >&2; return 2; }
    arm_reaper "$jobid"
}

cmd_submit() {
    [ $# -gt 0 ] || { echo "submit needs a job script" >&2; return 2; }
    local script="$1"
    [ -r "$script" ] || { echo "cannot read $script" >&2; return 2; }
    have sbatch || die "no sbatch here — submit from a submit node"

    # Opportunistic: if the rest of the guide is installed, use it.
    if have sbatch-preflight.sh; then
        say "preflight"
        sbatch-preflight.sh "$script" || die "preflight failed — not submitting"
        echo
    fi

    local extra=()
    # Slurm's own mail is the backstop that survives everything, including this script
    # being broken. Only add it if the script does not already say something about mail.
    if [ "$(c mail_auto)" = 1 ] && [ -n "$(c mail_to)" ] \
       && ! grep -qiE '^[[:space:]]*#SBATCH[[:space:]].*--mail-' "$script"; then
        extra+=( --mail-user="$(c mail_to)" --mail-type="$(c mail_type)" )
        note "adding Slurm mail backstop: --mail-type=$(c mail_type) --mail-user=$(c mail_to)"
    fi

    local jid
    jid=$(sbatch --parsable "${extra[@]+"${extra[@]}"}" "$@")
    local rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$jid" ]; then
        die "sbatch failed"
    fi
    jid=${jid%%;*}          # a heterogeneous or array submit prints jobid;cluster
    say "Submitted batch job $jid"
    arm_reaper "$jid"
    printf '%s\n' "$jid" > /dev/null
    return 0
}

cmd_test() {
    local f; f=$(mktemp "${TMPDIR:-/tmp}/.ubnotify-msg.XXXXXX") || die "mktemp failed"
    {
        printf '\xf0\x9f\x93\xa1 <b>ubelix-notify</b> test\n'
        printf 'from %s as %s\n' "$(hostname -s 2>/dev/null || echo '?')" "${USER:-$(id -un)}"
        printf '%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    } > "$f"
    if deliver "ubelix-notify test" "$f"; then
        say "${C_GRN}sent.${C_OFF} If nothing arrives, check the token and chat id in $CONF"
        rm -f "$f"; return 0
    fi
    rm -f "$f"
    die "delivery failed — see the messages above"
}

cmd_config() {
    local k
    printf '%sconfig file%s  %s%s\n' "$C_BLD" "$C_OFF" "$CONF" \
        "$([ -f "$CONF" ] && echo '' || echo "  (missing — run: $(basename "$SELF") setup)")"
    printf '%sstate dir%s    %s\n\n' "$C_BLD" "$C_OFF" "$STATE_DIR"
    for k in transport telegram_token telegram_chat mail_to events array_mode \
             log_tail min_seconds timeout reaper reaper_account reaper_partition \
             reaper_qos reaper_time reaper_mem mail_auto mail_type; do
        local v="${CFG[$k]:-}"
        case "$k" in
            telegram_token) [ -n "$v" ] && v="${v:0:6}…${v: -4}  (${#v} chars)" ;;
        esac
        printf '%-18s %s\n' "$k" "${v:-${C_DIM}(unset)${C_OFF}}"
    done
}

cmd_setup() {
    local token="" chat="" mailto="" noninteractive=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --token)    token="${2:-}"; shift; noninteractive=1 ;;
            --token=*)  token="${1#*=}"; noninteractive=1 ;;
            --chat-id)  chat="${2:-}";  shift; noninteractive=1 ;;
            --chat-id=*) chat="${1#*=}"; noninteractive=1 ;;
            --mail)     mailto="${2:-}"; shift; noninteractive=1 ;;
            --mail=*)   mailto="${1#*=}"; noninteractive=1 ;;
            *) echo "setup: unknown option: $1" >&2; return 2 ;;
        esac
        shift
    done

    if [ "$noninteractive" = 0 ]; then
        cat <<'EOF'

Telegram setup — three minutes, on your phone:

  1. Open Telegram, talk to @BotFather
  2. Send:  /newbot     give it a name and a username ending in "bot"
  3. BotFather replies with a token like  123456789:AAH...
  4. Then find YOUR new bot and send it any message (e.g. "hi") — a bot
     cannot start a conversation, so this step is what makes it able to
     reach you.

EOF
        printf 'Paste the bot token (empty to skip Telegram): '
        read -r token
    fi

    if [ -n "$token" ]; then
        case "$token" in
            *:*) ;;
            *) die "that does not look like a bot token (expected digits:letters)" ;;
        esac
        # Verify before writing: a bad token stored is a notification system that is
        # silently dead until the day you need it.
        local who
        who=$(curl -sS --max-time 15 "https://api.telegram.org/bot${token}/getMe" 2>&1)
        case "$who" in
            *'"ok":true'*) say "  bot: $(printf '%s' "$who" | sed -n 's/.*"username":"\([^"]*\)".*/@\1/p')" ;;
            *) die "Telegram rejected that token: $(printf '%s' "$who" | head -c 200)" ;;
        esac

        if [ -z "$chat" ]; then
            # getUpdates is the one call that collides with another consumer of this bot.
            # Telegram delivers updates to exactly one place: if something else (n8n,
            # a webhook, another poller) already owns this bot, asking for updates here
            # either gets a 409 or briefly steals them from that consumer. A webhook is
            # detectable, so say so plainly instead of failing with a confusing error.
            local hook
            hook=$(curl -sS --max-time 15 "https://api.telegram.org/bot${token}/getWebhookInfo" 2>/dev/null \
                   | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
            if [ -n "$hook" ]; then
                warn "this bot already has a webhook: $hook"
                warn "that is almost certainly another integration (n8n, a bot framework)."
                die "not touching it. Re-run with the chat id instead:
    ubelix-notify.sh setup --token=... --chat-id=<your chat id>
Find the chat id in that integration's own config or run history, or message
@userinfobot from the account you want notified."
            fi

            say "  looking for a message from you..."
            local tries=0 updates
            while [ "$tries" -lt 12 ]; do
                updates=$(curl -sS --max-time 15 "https://api.telegram.org/bot${token}/getUpdates" 2>/dev/null)
                chat=$(printf '%s' "$updates" | sed -n 's/.*"chat":{"id":\(-\{0,1\}[0-9]*\).*/\1/p' | head -1)
                [ -n "$chat" ] && break
                [ "$tries" = 0 ] && say "  send your bot a message now (any text), I am waiting..."
                sleep 5; tries=$((tries + 1))
            done
            [ -n "$chat" ] || die "no message seen. Send your bot a message, then re-run setup."
            say "  chat id: $chat"
        fi
    fi

    if [ "$noninteractive" = 0 ]; then
        printf 'Email address for the Slurm backstop (empty to skip): '
        read -r mailto
    fi
    if [ -n "$mailto" ]; then
        case "$mailto" in *@*.*) ;; *) die "'$mailto' is not a fully qualified address" ;; esac
    fi

    local transport=""
    [ -n "$token" ]  && transport="telegram"
    [ -n "$mailto" ] && transport="${transport:+$transport,}mail"
    [ -n "$transport" ] || die "nothing configured — give me a token or an address"

    # Write via a 0600 temp file in the same directory, then rename. The token must never
    # exist, even for an instant, in a world-readable file: $HOME here is group-readable.
    mkdir -p "$(dirname -- "$CONF")"
    local tmp; tmp=$(mktemp "$(dirname -- "$CONF")/.notify.conf.XXXXXX") || die "mktemp failed"
    chmod 600 "$tmp"
    {
        printf '# ubelix-notify configuration. Written by `ubelix-notify.sh setup`.\n'
        printf '# This file holds a bot token. Keep it mode 600 and out of git.\n\n'
        printf 'transport=%s\n' "$transport"
        printf 'telegram_token=%s\n' "$token"
        printf 'telegram_chat=%s\n' "$chat"
        printf 'mail_to=%s\n\n' "$mailto"
        printf '# which events to announce: start, end, fail — or `all` / `none`\n'
        printf 'events=%s\n' "$(c events)"
        printf '# arrays: summary (one message for the whole array) | each | off\n'
        printf 'array_mode=%s\n' "$(c array_mode)"
        printf '# lines of the job log to attach to a failure\n'
        printf 'log_tail=%s\n' "$(c log_tail)"
        printf '# stay quiet about successes shorter than this many seconds (0 = never)\n'
        printf 'min_seconds=%s\n\n' "$(c min_seconds)"
        printf '# the companion job that reports OOM / scancel / preemption / node failure\n'
        printf 'reaper=%s\n' "$(c reaper)"
        printf 'reaper_account=%s\n' "$(c reaper_account)"
        printf 'reaper_partition=%s\n' "$(c reaper_partition)"
        printf 'reaper_qos=%s\n' "$(c reaper_qos)"
        printf 'reaper_time=%s\n' "$(c reaper_time)"
        printf 'reaper_mem=%s\n\n' "$(c reaper_mem)"
        printf '# add Slurm`s own --mail-type to jobs submitted with `ubelix-notify.sh submit`\n'
        printf 'mail_auto=%s\n' "$(c mail_auto)"
        printf 'mail_type=%s\n' "$(c mail_type)"
    } > "$tmp"
    mv "$tmp" "$CONF"
    chmod 600 "$CONF"
    say ""
    say "wrote $CONF (mode 600)"

    load_config
    cmd_test
}

# ------------------------------------------------------------------------- main

CMD="${1:-}"; [ $# -gt 0 ] && shift
ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        --quiet|-q) QUIET=1 ;;
        --conf) CONF="${2:-}"; shift ;;
        --conf=*) CONF="${1#*=}" ;;
        --) shift; while [ $# -gt 0 ]; do ARGS+=("$1"); shift; done; break ;;
        *) ARGS+=("$1") ;;
    esac
    shift
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

load_config

case "$CMD" in
    setup)     cmd_setup "$@" ;;
    test)      cmd_test ;;
    config)    cmd_config ;;
    submit)    cmd_submit "$@" ;;
    watch)     cmd_watch "$@" ;;
    reap)      cmd_reap "$@" ;;
    start)     cmd_send_start ;;
    finish)    cmd_send_finish "$@" ;;
    hook-path) printf '%s\n' "$HERE/../templates/notify-hook.sh" ;;
    ''|-h|--help|help) usage; exit 0 ;;
    *) echo "unknown command: $CMD" >&2; echo >&2; usage >&2; exit 2 ;;
esac

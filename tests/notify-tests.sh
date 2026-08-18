#!/usr/bin/env bash
# notify-tests.sh — unit tests for ubelix-notify's pure functions.
#
# Everything here runs without a token, without a network and without Slurm: the point is
# that the decisions (is this state terminal? may this array task speak? did the hook
# already claim this job?) are testable, because they are what silently misfire.
#
# Delivery itself is covered by `ubelix-notify.sh test`, which needs a real token.
#
#   tests/notify-tests.sh
#
#
# shellcheck disable=SC2034,SC2154
# CFG and the SLURM_* variables are populated by the library sourced at run time from a
# path shellcheck cannot follow, so it cannot see their assignments or their uses.
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/.." && pwd)
NOTIFY="$REPO/skills/ubelix-notify/bin/ubelix-notify.sh"

[ -r "$NOTIFY" ] || { echo "not found: $NOTIFY" >&2; exit 1; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n        expected %s, got %s\n' "$1" "$2" "$3"; }
is()   { if [ "$2" = "$3" ]; then ok; else bad "$1" "$2" "$3"; fi; }

# Source the script without running its main dispatch. Sourcing with no arguments makes
# CMD empty, which prints usage and exits — so guard it the way the script itself does.
TMP=$(mktemp -d "${TMPDIR:-/tmp}/notify-tests.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# Everything above the "main" banner is the library half of the script.
sed '/^# ---* main/,$d' "$NOTIFY" > "$TMP/lib.sh"
UBELIX_NOTIFY_CONF="$TMP/none.conf"
UBELIX_NOTIFY_STATE="$TMP/state"
export UBELIX_NOTIFY_CONF UBELIX_NOTIFY_STATE
# shellcheck disable=SC1090
. "$TMP/lib.sh"
# The library installs its own EXIT trap for token temp files, which replaces ours.
# Re-arm afterwards so the scratch directory is still cleaned up.
trap 'rm -rf "$TMP"' EXIT
load_config

echo "== parse_conf (strict KEY=VALUE, never sourced) =="
cat > "$TMP/a.conf" <<'EOF'
# a comment

transport = telegram,mail
telegram_token="123:ABC"
telegram_chat='42'
events=start,end
EOF
is "value with comma"      "telegram,mail" "$(parse_conf "$TMP/a.conf" | awk -F'\t' '$1=="transport"{print $2}')"
is "double quotes stripped" "123:ABC"      "$(parse_conf "$TMP/a.conf" | awk -F'\t' '$1=="telegram_token"{print $2}')"
is "single quotes stripped" "42"           "$(parse_conf "$TMP/a.conf" | awk -F'\t' '$1=="telegram_chat"{print $2}')"
is "comments skipped"       "4"            "$(parse_conf "$TMP/a.conf" | wc -l | tr -d ' ')"

# A config is data, not code. If it were sourced, this line would run `id` as the user on
# every node, on every job. It must survive as an inert string instead.
printf 'telegram_chat=$(id -u)`id -u`\n' > "$TMP/evil.conf"
is "no command substitution" 'telegram_chat	$(id -u)`id -u`' "$(parse_conf "$TMP/evil.conf")"

# A typo'd key is the single commonest reason nothing arrives: it must be reported, not
# silently dropped.
printf 'Telegram_Token=x\nnot a config line\n' > "$TMP/bad.conf"
is "bad key rejected"      ""  "$(parse_conf "$TMP/bad.conf" 2>/dev/null)"
is "bad key is reported"   "2" "$(parse_conf "$TMP/bad.conf" 2>&1 >/dev/null | wc -l | tr -d ' ')"

echo "== state_verdict =="
sv() { state_verdict "$1" | cut -f2; }
ss() { state_verdict "$1" | cut -f3; }
is "completed"             "succeeded"          "$(sv COMPLETED)"
is "failed"                "failed"             "$(sv FAILED)"
is "oom"                   "ran out of memory"  "$(sv OUT_OF_MEMORY)"
is "timeout"               "hit its time limit" "$(sv TIMEOUT)"
is "preempted"             "was preempted"      "$(sv PREEMPTED)"
is "node failure"          "died with the node" "$(sv NODE_FAIL)"
# sacct writes "CANCELLED by 130071"; the suffix must not defeat the match.
is "cancelled with suffix" "was cancelled"      "$(sv 'CANCELLED by 130071')"
# A trailing '+' means the string was truncated by sacct's column width.
is "truncated state"       "was cancelled"      "$(sv 'CANCELLED+')"
is "severity ok"           "ok"                 "$(ss COMPLETED)"
is "severity bad"          "bad"                "$(ss OUT_OF_MEMORY)"
is "severity warn"         "warn"               "$(ss PREEMPTED)"
is "unknown is warn"       "warn"               "$(ss WEIRD_NEW_STATE)"

echo "== is_terminal_state =="
t() { if is_terminal_state "$1"; then echo yes; else echo no; fi; }
is "COMPLETED"             "yes" "$(t COMPLETED)"
is "OUT_OF_MEMORY"         "yes" "$(t OUT_OF_MEMORY)"
is "CANCELLED by N"        "yes" "$(t 'CANCELLED by 130071')"
is "PREEMPTED"             "yes" "$(t PREEMPTED)"
# The reaper must keep waiting on these, not report a job that is still alive.
is "RUNNING"               "no"  "$(t RUNNING)"
is "PENDING"               "no"  "$(t PENDING)"
is "REQUEUED"              "no"  "$(t REQUEUED)"
is "empty"                 "no"  "$(t '')"

echo "== should_notify =="
sn() { CFG[events]="$1"; if should_notify "$2"; then echo yes; else echo no; fi; }
is "start listed"          "yes" "$(sn 'start,end' start)"
is "fail not listed"       "no"  "$(sn 'start,end' fail)"
is "all"                   "yes" "$(sn 'all' fail)"
is "none beats a listing"  "no"  "$(sn 'none' start)"
is "empty list"            "no"  "$(sn '' start)"
# 'end' must not match inside 'weekend'
is "no substring match"    "no"  "$(sn 'weekend' end)"

echo "== array_allows =="
aa() {
    CFG[array_mode]="$1"
    if [ -n "${2:-}" ]; then SLURM_ARRAY_TASK_ID="$2"; else unset SLURM_ARRAY_TASK_ID; fi
    SLURM_ARRAY_TASK_MIN="${3:-0}"
    if array_allows "$4"; then echo yes; else echo no; fi
}
is "not an array at all"   "yes" "$(aa summary '' 0 end)"
is "summary: first starts" "yes" "$(aa summary 0 0 start)"
is "summary: task 7 quiet" "no"  "$(aa summary 7 0 start)"
# The end of an array belongs to the reaper, which fires once for the whole thing.
is "summary: no task ends" "no"  "$(aa summary 0 0 end)"
is "each: every task"      "yes" "$(aa each 7 0 end)"
is "off: nobody"           "no"  "$(aa off 0 0 start)"
# An array whose indices do not start at zero must still let its first task speak.
is "summary: min is 5"     "yes" "$(aa summary 5 5 start)"
unset SLURM_ARRAY_TASK_ID SLURM_ARRAY_TASK_MIN

echo "== secs_to_human =="
is "seconds"               "41s"      "$(secs_to_human 41)"
is "minutes"               "12m 05s"  "$(secs_to_human 725)"
is "hours"                 "3h 04m"   "$(secs_to_human 11040)"
is "zero"                  "0s"       "$(secs_to_human 0)"
is "junk"                  "?"        "$(secs_to_human abc)"

echo "== slurm_elapsed_secs =="
is "HH:MM:SS"              "43200"  "$(slurm_elapsed_secs 12:00:00)"
is "D-HH:MM:SS"            "129600" "$(slurm_elapsed_secs 1-12:00:00)"
is "MM:SS"                 "720"    "$(slurm_elapsed_secs 12:00)"
is "junk"                  "-1"     "$(slurm_elapsed_secs abc)"

echo "== helpers are actually wired up =="
# slurm_elapsed_secs was defined, unit-tested and then never called: the reaper shipped
# raw sacct durations ("00:00:21") while the hook said "21s". Tests that only exercise a
# function in isolation cannot catch that, so assert each helper has a real caller.
# Comments must not count as callers — the doc comment above a function would otherwise
# make every function look used, which is exactly how the original bug survived.
calls() { sed 's/#.*//' "$TMP/lib.sh" | grep -c "[^a-z_]$1\b"; }
for fn in slurm_elapsed_secs secs_to_human state_verdict is_terminal_state \
          should_notify array_allows html_escape step_maxrss marker_status \
          marker_verdict settle_marker worst_state job_shape \
          alloc_rows overall_state attempt_id latest_attempt final_attempt \
          accounting_attempt; do
    n=$(calls "$fn")
    if [ "${n:-0}" -ge 1 ]; then ok; else bad "$fn has no caller" ">=1 call" "$n"; fi
done

echo "== html_escape (a log tail is arbitrary bytes) =="
is "angle brackets"  "&lt;b&gt;"        "$(printf '<b>' | html_escape)"
is "ampersand"       "a &amp; b"        "$(printf 'a & b' | html_escape)"
# Order matters: escaping & after < would double-escape into &amp;lt;
is "no double escape" "&lt;a&gt; &amp;" "$(printf '<a> &' | html_escape)"

echo "== worst_state ranking (an array is only OK if all of it is OK) =="
rank_of() {
    printf '%s\n' "$@" | sed 's/ by .*//; s/+$//; /^$/d' | awk '
        function rank(s) {
            if (s == "OUT_OF_MEMORY" || s == "FAILED" || s == "NODE_FAIL" ||
                s == "BOOT_FAIL"     || s == "TIMEOUT" || s == "DEADLINE") return 3
            if (s == "CANCELLED" || s == "PREEMPTED" || s == "REVOKED")    return 2
            if (s == "COMPLETED")                                          return 1
            return 2
        }
        { r = rank($0); if (r > best) { best = r; s = $0 } }
        END { if (s != "") print s }'
}
is "all completed"          "COMPLETED"     "$(rank_of COMPLETED COMPLETED)"
is "one failure dominates"  "FAILED"        "$(rank_of COMPLETED FAILED COMPLETED)"
is "oom beats cancelled"    "OUT_OF_MEMORY" "$(rank_of CANCELLED OUT_OF_MEMORY)"
is "cancelled beats ok"     "CANCELLED"     "$(rank_of COMPLETED 'CANCELLED by 42')"

echo "== log tail is bounded (Telegram caps sendMessage at 4096 characters) =="
# log_tail is user-configurable with no useful upper bound, and escaping only makes the
# text longer, so the block has to be trimmed at a line boundary — the one place a cut
# cannot split an HTML entity.
trim() { awk -v budget="$1" '
    { line[NR] = $0; len[NR] = length($0) + 1 }
    END {
        total = 0; start = NR + 1
        for (i = NR; i >= 1; i--) { if (total + len[i] > budget) break; total += len[i]; start = i }
        if (start > NR) start = NR
        if (start > 1) print "... (earlier lines trimmed)"
        for (i = start; i <= NR; i++) print line[i]
    }'; }
big=$(for i in $(seq 1 400); do printf 'x%.0s' $(seq 1 200); echo; done)
out=$(printf '%s\n' "$big" | trim 2400)
n=$(printf '%s' "$out" | wc -c)
if [ "$n" -le 2600 ]; then ok; else bad "400x200 log trimmed" "<=2600 chars" "$n"; fi
is "trim is announced"  "1" "$(printf '%s\n' "$out" | grep -c 'earlier lines trimmed')"
# Never drop everything: the last line is the most useful one in a failure.
is "keeps the last line" "1" "$(printf 'short\nLASTLINE\n' | trim 4 | grep -c LASTLINE)"

echo "== the hook cannot kill the job it reports on =="
# The whole design rests on this: a job script runs under `set -euo pipefail`, and a
# network failure reaching Telegram must never abort the actual work.
cat > "$TMP/job.sh" <<EOF
#!/bin/bash
set -euo pipefail
export UBELIX_NOTIFY_CONF="$TMP/a.conf"
export UBELIX_NOTIFY_STATE="$TMP/state"
export UBELIX_NOTIFY_BIN="$NOTIFY"
export SLURM_JOB_ID=99999 SLURM_JOB_NAME=unittest
source "$REPO/skills/ubelix-notify/templates/notify-hook.sh"
exit \${FORCE_EXIT:-0}
EOF
chmod +x "$TMP/job.sh"
# a.conf carries a bogus token, so every send fails — which is the point.
"$TMP/job.sh" >/dev/null 2>&1
is "clean job still exits 0"  "0"  "$?"
FORCE_EXIT=42 "$TMP/job.sh" >/dev/null 2>&1
is "failing job keeps its code" "42" "$?"

# And with no ubelix-notify.sh anywhere, the job must still run.
env -u UBELIX_NOTIFY_BIN HOME=/nonexistent PATH=/usr/bin:/bin "$TMP/job.sh" >/dev/null 2>&1
is "missing command is survivable" "0" "$?"

echo "== validate_config catches a config that silently disables the safety net =="
# setup writes the defaults of the day into notify.conf, so raising a default in the
# script does NOT reach anyone who already ran setup. A real user was left with
# reaper_time=00:05:00 against reap_wait=300s: the reaper is SIGKILLed mid-wait and the
# safety net does nothing, which is the exact opposite of its purpose.
# The suite's own scratch dir lives in /tmp, which validate_config correctly flags as
# node-local. Point CONF at a shared-looking path so these assertions test one thing.
CONF=/storage/homefs/nobody/.config/ubelix-agent/notify.conf
vc() {
    CFG[reaper_time]="$1"; CFG[reap_wait]="$2"
    CFG[transport]=telegram; CFG[telegram_token]=x; CFG[telegram_chat]=1
    validate_config 2>/dev/null; printf '%s' "$?"
}
is "equal budgets are rejected"   "1" "$(vc 00:05:00 300)"
is "15 min covers a 300s wait"    "0" "$(vc 00:15:00 300)"
is "10 min covers a 300s wait"    "0" "$(vc 00:10:00 300)"
is "7 min does not"               "1" "$(vc 00:07:00 300)"
# A transport with no way to reach anyone is equally silent.
CFG[reaper_time]=00:15:00; CFG[reap_wait]=300
CFG[transport]=mail; CFG[mail_to]=""
is "mail with no address"         "1" "$(validate_config 2>/dev/null; printf '%s' "$?")"
CFG[transport]=telegram; CFG[telegram_token]=""; CFG[telegram_chat]=""
is "telegram with no token"       "1" "$(validate_config 2>/dev/null; printf '%s' "$?")"
CFG[transport]=telegram; CFG[telegram_token]=x; CFG[telegram_chat]=1
# A config on node-local storage is unreadable from the reaper's node — the failure that
# actually happened here once, and it is silent.
CONF=/tmp/notify.conf
is "node-local config rejected"   "1" "$(validate_config 2>/dev/null; printf '%s' "$?")"
CONF=/storage/homefs/nobody/.config/ubelix-agent/notify.conf

echo "== marker protocol: advisory, last-observed state, nobody deletes anyone else's =="
rm -rf "$UBELIX_NOTIFY_STATE"; mkdir -p "$UBELIX_NOTIFY_STATE"
# There is no lock any more. Four rounds of review showed a shared-filesystem lock cannot
# be made ownership-safe without fencing tokens, and every fix produced a new generation
# defect. The invariant that matters is not "exactly one message" but "never silence".
is "no lock helpers remain" "0" "$(grep -c 'job_lock\|job_unlock\|_HELD_TOKEN' "$TMP/lib.sh")"

settle_marker 901 inflight ok
is "in-flight is visible"   "inflight" "$(marker_status 901)"
settle_marker 901 sent ok
is "settles to sent"        "sent"     "$(marker_status 901)"
is "verdict is kept"        "ok"       "$(marker_verdict 901)"
settle_marker 902 failed bad
is "failure is recorded"    "failed"   "$(marker_status 902)"
is "failed keeps verdict"   "bad"      "$(marker_verdict 902)"

# The whole point of recording failure: the reaper must still speak when the hook could
# not. Silence on a failed send is the one outcome that is never acceptable.
is "failed is not sent"     "yes" "$([ "$(marker_status 902)" != sent ] && echo yes || echo no)"

echo "== a requeued attempt is not silenced by the previous one =="
# --requeue keeps the SAME SLURM_JOB_ID, so keying markers on the id alone let attempt 1's
# "sent" marker suppress attempt 2 AND the reaper — silence, in exactly the preemptable
# workflow templates/gpu-job.sh recommends.
rm -rf "$UBELIX_NOTIFY_STATE"; mkdir -p "$UBELIX_NOTIFY_STATE"
SLURM_RESTART_COUNT=0; settle_marker 904 sent bad          # attempt 1 was preempted
SLURM_RESTART_COUNT=1
is "attempt 2 sees no marker of its own" "" "$(marker_status 904 2>/dev/null)"
is "attempt 1 marker still readable"     "sent" "$(marker_status 904 0)"
settle_marker 904 sent ok                                   # attempt 2 finishes cleanly
is "attempts are stored separately" "2" "$(ls "$UBELIX_NOTIFY_STATE"/904.*.done | wc -l)"
# The reaper does not inherit SLURM_RESTART_COUNT, so it must ask the filesystem.
unset SLURM_RESTART_COUNT
is "reaper resolves the last attempt" "1"    "$(latest_attempt 904)"
is "and reads that attempt's verdict"  "ok"  "$(marker_verdict 904 "$(latest_attempt 904)")"
is "no marker at all -> empty"         ""    "$(latest_attempt 90999)"

echo "== the final attempt may die before writing any marker =="
# The reaper exists for SIGKILL. An attempt that is OOM-killed never runs its exit trap
# and so writes NOTHING, which made the marker scan report the previous attempt — whose
# verdict then suppressed the very report the reaper was submitted to make.
# Slurm accounting knows about the requeue whether or not the attempt lived to speak.
rm -rf "$UBELIX_NOTIFY_STATE"; mkdir -p "$UBELIX_NOTIFY_STATE"
SLURM_RESTART_COUNT=0; settle_marker 905 sent bad     # attempt 0 was preempted, reported
unset SLURM_RESTART_COUNT
# attempt 1 ran and was OOM-killed: no 905.1.done is ever written
sacct() { case "$*" in *Restarts*) echo 1 ;; *) echo "" ;; esac; }
is "markers alone see only attempt 0" "0" "$(latest_attempt 905)"
is "accounting knows about attempt 1" "1" "$(accounting_attempt 905)"
is "final attempt comes from accounting" "1" "$(final_attempt 905)"
# ...so the reaper looks up attempt 1, finds no marker, and is free to report.
is "no marker for the final attempt" "" "$(marker_status 905 "$(final_attempt 905)" 2>/dev/null)"

# When accounting is unavailable the marker scan must still answer.
sacct() { return 1; }
is "falls back to the marker scan" "0" "$(final_attempt 905)"
unset -f sacct

echo "== a duplicate is the accepted cost; silence is not =="
# With no mutual exclusion, two senders that both observe no completed marker will both
# deliver. That is deliberate. What must NOT happen is both staying quiet.
for st in "" inflight failed; do
    [ -n "$st" ] && settle_marker 903 "$st" bad || rm -f "$(marker 903)"
    got=$(marker_status 903 2>/dev/null || true)
    if [ "$got" != sent ]; then ok; else bad "state '$st' must not suppress" "not sent" "$got"; fi
done

echo "== heterogeneous and array jobs are judged on the WORST part =="
# cmd_reap took its state from `head -1`, so a het job whose FIRST component succeeded
# was called a success even when a later component failed — and a "sent ok" marker then
# matched, so no correction was ever sent.
fake_sacct() {   # emit rows, newest logic mirrors overall_state's input
    printf '%s\n' "$@" | sed 's/ by .*//; s/+$//; /^$/d'
}
agg() {
    local rows; rows=$(fake_sacct "$@")
    local r
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        if ! is_terminal_state "$r"; then printf '%s' "$r"; return 0; fi
    done <<< "$rows"
    printf '%s\n' "$rows" | awk '
        function rank(s) {
            if (s == "OUT_OF_MEMORY" || s == "FAILED" || s == "NODE_FAIL" ||
                s == "BOOT_FAIL"     || s == "TIMEOUT" || s == "DEADLINE") return 3
            if (s == "CANCELLED" || s == "PREEMPTED" || s == "REVOKED")    return 2
            if (s == "COMPLETED")                                          return 1
            return 2
        }
        { r = rank($0); if (r > best) { best = r; s = $0 } }
        END { if (s != "") print s }'
}
is "het: first ok, second failed" "FAILED"    "$(agg COMPLETED FAILED)"
is "array: one OOM among many"    "OUT_OF_MEMORY" "$(agg COMPLETED COMPLETED OUT_OF_MEMORY COMPLETED)"
is "all good stays good"          "COMPLETED" "$(agg COMPLETED COMPLETED)"
# Polling must keep waiting while ANY part is still alive, even if the first is done.
is "still running blocks polling" "RUNNING"   "$(agg COMPLETED RUNNING)"
is "pending blocks polling"       "PENDING"   "$(agg COMPLETED PENDING COMPLETED)"

echo "== existing TERM and USR1 handlers really run =="
# bash prints `trap -- 'body' SIGTERM`, not TERM. Stripping the literal name we asked for
# left "body' SIGTERM", which failed to eval — so TERM and USR1 handlers were silently
# discarded. EXIT (printed as plain "EXIT") worked, and testing only EXIT hid it.
sig_job() {   # $1 = signal to install a handler for, $2 = what the job does
    cat > "$TMP/comp.sh" <<EOF
#!/bin/bash
set -uo pipefail
export UBELIX_NOTIFY_CONF="$TMP/a.conf"
export UBELIX_NOTIFY_STATE="$TMP/state3"
export UBELIX_NOTIFY_BIN="$NOTIFY"
export SLURM_JOB_ID=99888 SLURM_JOB_NAME=comp
trap 'echo MY_$1_RAN' $1
source "$REPO/skills/ubelix-notify/templates/notify-hook.sh"
$2
EOF
    chmod +x "$TMP/comp.sh"
}
sig_job USR1 'kill -USR1 $$; sleep 0.3; echo DONE; exit 0'
out=$("$TMP/comp.sh" 2>/dev/null)
is "existing USR1 handler runs"  "1" "$(printf '%s\n' "$out" | grep -c MY_USR1_RAN)"
is "job still continues past it" "1" "$(printf '%s\n' "$out" | grep -c DONE)"

sig_job TERM 'kill -TERM $$; sleep 5'
out=$("$TMP/comp.sh" 2>/dev/null)
is "existing TERM handler runs"  "1" "$(printf '%s\n' "$out" | grep -c MY_TERM_RAN)"

# A TERM arriving must not discard the job's EXIT cleanup: the hook clears the EXIT trap
# before re-raising, so it has to run that handler itself or checkpointing is lost.
cat > "$TMP/termexit.sh" <<EOF
#!/bin/bash
set -uo pipefail
export UBELIX_NOTIFY_CONF="$TMP/a.conf"
export UBELIX_NOTIFY_STATE="$TMP/state3"
export UBELIX_NOTIFY_BIN="$NOTIFY"
export SLURM_JOB_ID=99889 SLURM_JOB_NAME=termexit
trap 'echo MY_CHECKPOINT' EXIT
source "$REPO/skills/ubelix-notify/templates/notify-hook.sh"
kill -TERM \$\$
sleep 5
EOF
chmod +x "$TMP/termexit.sh"
is "TERM still runs the EXIT cleanup" "1" \
   "$("$TMP/termexit.sh" 2>/dev/null | grep -c MY_CHECKPOINT)"

echo "== the reaper must outlive its own polling =="
# reap_wait == reaper_time meant the companion job was killed mid-poll and never sent
# the "outcome unknown" fallback — reintroducing the silence that fallback exists to
# prevent. The shipped defaults must leave room for poll + inflight wait + retries.
def_time=$(sed -n 's/^reaper_time=//p' "$NOTIFY" | head -1)
def_wait=$(sed -n 's/^reap_wait=//p'  "$NOTIFY" | head -1)
wall=$(slurm_elapsed_secs "$def_time")
# Assert the boundary production actually enforces (poll + in-flight wait + retries), not
# a weaker one: pinning +150 here would stay green if the margin regressed to +150.
if [ "$wall" -ge $((def_wait + 240)) ]; then ok
else bad "shipped reaper_time covers reap_wait" ">=$((def_wait + 240))s" "${wall}s"; fi
is "reaper_time parses"  "900" "$wall"
# 300s polling needs 540s = 09:00. One second under must be rejected.
CONF=/storage/homefs/nobody/.config/ubelix-agent/notify.conf
is "08:59 is rejected"  "1" "$(vc 00:08:59 300)"
is "09:00 is accepted"  "0" "$(vc 00:09:00 300)"
is "15:00 is accepted"  "0" "$(vc 00:15:00 300)"

echo "== hook signal behaviour (proved by running it, not by reading traps) =="
# The previous version of these checks inspected `trap -p` output, which cannot tell you
# what the handler DOES. It re-raised USR1, whose default action is to terminate with
# 138, so the documented --signal=B:USR1@300 warning killed the job it was meant to warn.
mk_job() {
    cat > "$TMP/sig.sh" <<EOF
#!/bin/bash
set -euo pipefail
export UBELIX_NOTIFY_CONF="$TMP/a.conf"
export UBELIX_NOTIFY_STATE="$TMP/state"
export UBELIX_NOTIFY_BIN="$NOTIFY"
export SLURM_JOB_ID=99123 SLURM_JOB_NAME=sigtest
source "$REPO/skills/ubelix-notify/templates/notify-hook.sh"
$1
EOF
    chmod +x "$TMP/sig.sh"
}

# USR1 is a WARNING: the job must survive it and reach its own exit.
mk_job 'kill -USR1 $$; sleep 0.3; echo SURVIVED; exit 0'
out=$("$TMP/sig.sh" 2>/dev/null); rc=$?
is "USR1 does not kill the job"  "0"        "$rc"
is "USR1 lets execution continue" "SURVIVED" "$out"

# TERM is terminal: report, then re-raise so Slurm records 143 rather than a clean exit.
mk_job 'kill -TERM $$; sleep 5; echo NOTREACHED'
"$TMP/sig.sh" >/dev/null 2>&1
is "TERM still terminates as 143" "143" "$?"

echo "== hook composes with the job's own traps =="
# Silently replacing a user's EXIT trap deletes their checkpointing.
mk_job 'true'
sed -i 's|^source |trap "echo MYCLEANUP" EXIT\nsource |' "$TMP/sig.sh"
is "existing EXIT trap survives" "MYCLEANUP" "$("$TMP/sig.sh" 2>/dev/null)"

# The conventional handler is `rc=$?; cleanup; exit "$rc"` — it READS the status and
# RE-EXITS. Composing naively broke both halves: it saw our notifier's status instead of
# the job's (rewriting exit 42 to 0), and its exit ran before the notification was sent.
# A trap that neither inspects $? nor exits cannot detect either fault.
cat > "$TMP/status.sh" <<EOF
#!/bin/bash
set -euo pipefail
export UBELIX_NOTIFY_CONF="$TMP/a.conf"
export UBELIX_NOTIFY_STATE="$TMP/state2"
export UBELIX_NOTIFY_BIN="$NOTIFY"
export SLURM_JOB_ID=99777 SLURM_JOB_NAME=statustest
cleanup() { rc=\$?; echo "SAW=\$rc"; exit "\$rc"; }
trap cleanup EXIT
source "$REPO/skills/ubelix-notify/templates/notify-hook.sh"
exit 42
EOF
chmod +x "$TMP/status.sh"
rm -rf "$TMP/state2"
out=$("$TMP/status.sh" 2>/dev/null); rc=$?
is "prior handler sees the real status" "SAW=42" "$out"
is "job exit status is preserved"       "42"     "$rc"
# ...and the notification still happened, despite the handler exiting.
is "FINISH still delivered"  "1" "$(ls "$TMP/state2"/99777.*.done 2>/dev/null | wc -l)"

# Sourcing twice must not send START twice nor stack traps.
mk_job 'true'
# match the whole line, trailing quote included, or the rewrite leaves a stray quote
sed -i "s|^source .*|source \"$REPO/skills/ubelix-notify/templates/notify-hook.sh\"; source \"$REPO/skills/ubelix-notify/templates/notify-hook.sh\"|" "$TMP/sig.sh"
"$TMP/sig.sh" >/dev/null 2>&1
is "double source is harmless" "0" "$?"

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%s%d passed, 0 failed.%s\n' "${C_GRN:-}" "$PASS" "${C_OFF:-}"
    exit 0
else
    printf '%s%d passed, %d FAILED.%s\n' "${C_RED:-}" "$PASS" "$FAIL" "${C_OFF:-}"
    exit 1
fi

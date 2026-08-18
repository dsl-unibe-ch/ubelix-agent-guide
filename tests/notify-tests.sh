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
          should_notify array_allows html_escape step_maxrss reported_verdict; do
    n=$(calls "$fn")
    if [ "${n:-0}" -ge 1 ]; then ok; else bad "$fn has no caller" ">=1 call" "$n"; fi
done

echo "== html_escape (a log tail is arbitrary bytes) =="
is "angle brackets"  "&lt;b&gt;"        "$(printf '<b>' | html_escape)"
is "ampersand"       "a &amp; b"        "$(printf 'a & b' | html_escape)"
# Order matters: escaping & after < would double-escape into &amp;lt;
is "no double escape" "&lt;a&gt; &amp;" "$(printf '<a> &' | html_escape)"

echo "== marker protocol (hook vs reaper deduplication) =="
rm -rf "$UBELIX_NOTIFY_STATE"
is "nothing claimed yet"   ""     "$(reported_verdict 555)"
mark_reported 555 ok
is "claim is readable"     "ok"   "$(reported_verdict 555)"
mark_reported 555 bad
is "claim is overwritten"  "bad"  "$(reported_verdict 555)"
is "marker path"           "$UBELIX_NOTIFY_STATE/555.done" "$(marker 555)"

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

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%s%d passed, 0 failed.%s\n' "${C_GRN:-}" "$PASS" "${C_OFF:-}"
    exit 0
else
    printf '%s%d passed, %d FAILED.%s\n' "${C_RED:-}" "$PASS" "$FAIL" "${C_OFF:-}"
    exit 1
fi

#!/usr/bin/env bash
# run-tests.sh — unit tests for the parsers and generated artefacts.
#
# These cover the pure functions, where a silent wrong answer is most dangerous: a time
# string that coerces to a plausible-but-wrong number, or a TRES cap that reads as absent.
# Live-cluster behaviour is checked separately by tests/live-tests.sh.
#
#   tests/run-tests.sh
#
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/.." && pwd)
# shellcheck source=../bin/_ubelix_lib.sh
. "$REPO/bin/_ubelix_lib.sh"

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n        expected %s, got %s\n' "$1" "$2" "$3"; }
is()   { if [ "$2" = "$3" ]; then ok; else bad "$1" "$2" "$3"; fi; }

echo "== slurm_time_secs =="
# Documented formats: M | M:S | H:M:S | D-H | D-H:M | D-H:M:S
is "bare minutes"          "43200"  "$(slurm_time_secs 720)"
is "MM:SS"                 "720"    "$(slurm_time_secs 12:00)"
is "HH:MM:SS"              "43200"  "$(slurm_time_secs 12:00:00)"
is "D-H"                   "129600" "$(slurm_time_secs 1-12)"
is "D-H:M"                 "129600" "$(slurm_time_secs 1-12:00)"
is "D-H:M:S"               "129600" "$(slurm_time_secs 1-12:00:00)"
# The regression: zero days must still select day syntax.
is "0-H:M is hours"        "43200"  "$(slurm_time_secs 0-12:00)"
is "0-H:M:S is hours"      "43200"  "$(slurm_time_secs 0-12:00:00)"
is "0-H is hours"          "43200"  "$(slurm_time_secs 0-12)"
is "0-00:20 is 20 min"     "1200"   "$(slurm_time_secs 0-00:20)"
# Unlimited
is "empty is unlimited"    "-1"     "$(slurm_time_secs '')"
is "UNLIMITED"             "-1"     "$(slurm_time_secs UNLIMITED)"
# Invalid input must fail loudly (-2), never coerce to a plausible number.
is "letters rejected"      "-2"     "$(slurm_time_secs abc)"
is "double dash rejected"  "-2"     "$(slurm_time_secs 1-2-3)"
is "trailing colon"        "-2"     "$(slurm_time_secs '12:')"
is "too many fields"       "-2"     "$(slurm_time_secs '1-2:3:4:5')"
is "negative rejected"     "-2"     "$(slurm_time_secs '-5')"

echo "== mem_to_mb =="
is "bare number is MB"     "512"    "$(mem_to_mb 512)"
is "G suffix"              "4096"   "$(mem_to_mb 4G)"
is "M suffix"              "8000"   "$(mem_to_mb 8000M)"
is "T suffix"              "1048576" "$(mem_to_mb 1T)"
is "empty"                 "-1"     "$(mem_to_mb '')"

echo "== tres_cap (parses a MaxTRESPU string) =="
T='cpu=10,gres/gpu:a100=0,gres/gpu:h100=1,gres/gpu=2,mem=75G,node=2'
is "cpu"                   "10"     "$(tres_cap "$T" cpu)"
is "node"                  "2"      "$(tres_cap "$T" node)"
is "mem (raw)"             "75G"    "$(tres_cap "$T" mem)"
is "typed gpu"             "1"      "$(tres_cap "$T" gres/gpu:h100)"
is "typed gpu zero"        "0"      "$(tres_cap "$T" gres/gpu:a100)"
is "total gpu"             "2"      "$(tres_cap "$T" gres/gpu)"
is "absent key"            ""       "$(tres_cap "$T" gres/gpu:h200)"
is "empty string"          ""       "$(tres_cap "" cpu)"
# gres/gpu must not be confused with gres/gpu:<type>
is "total not prefix-matched" "9"   "$(tres_cap 'gres/gpu:h100=4,gres/gpu=9' gres/gpu)"

echo "== census pipeline does not trip pipefail =="
n=$(bash -c 'set -uo pipefail; seq 1 100000 | sort -rn | sed -n "1,120p" | wc -l'; )
is "exit status"           "0"      "$?"
is "line count"            "120"    "$(printf '%s' "$n" | tr -d ' ')"

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%s%d passed, 0 failed.%s\n' "${C_GRN:-}" "$PASS" "${C_OFF:-}"
    exit 0
else
    printf '%s%d passed, %d FAILED.%s\n' "${C_RED:-}" "$PASS" "$FAIL" "${C_OFF:-}"
    exit 1
fi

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
# Grammar probed with `sbatch --test-only`: <int>[KMGT][B], case-insensitive.
is "bare number is MB"     "512"    "$(mem_to_mb 512)"
is "K suffix"              "4"      "$(mem_to_mb 4096K)"
is "M suffix"              "8000"   "$(mem_to_mb 8000M)"
is "G suffix"              "4096"   "$(mem_to_mb 4G)"
is "T suffix"              "1048576" "$(mem_to_mb 1T)"
# Optional trailing B — Slurm accepts these, and reading 80GB as 80M made the cap
# check disagree with Slurm in the dangerous direction.
is "GB suffix"             "4096"   "$(mem_to_mb 4GB)"
is "80GB is not 80M"       "81920"  "$(mem_to_mb 80GB)"
is "MB suffix"             "8000"   "$(mem_to_mb 8000MB)"
is "lowercase g"           "4096"   "$(mem_to_mb 4g)"
is "mixed case Gb"         "4096"   "$(mem_to_mb 4Gb)"
is "empty"                 "-1"     "$(mem_to_mb '')"
# --mem=0 means ALL memory on the node, so it gets its own sentinel and is never
# compared against a cap as though it were nothing. Slurm treats every zero spelling
# identically, units included — reading "0G" as literal zero let it slip past a cap.
for z in 0 00 0K 0M 0G 0T 0KB 0MB 0GB 0TB; do
    is "zero form $z"      "-3"     "$(mem_to_mb "$z")"
done
# Malformed: Slurm rejects all of these, so they must not coerce to a number.
is "letters rejected"      "-2"     "$(mem_to_mb abc)"
is "decimal rejected"      "-2"     "$(mem_to_mb 4.5G)"
is "unknown unit rejected" "-2"     "$(mem_to_mb 4X)"
is "GiB rejected"          "-2"     "$(mem_to_mb 4GiB)"
is "trailing junk"         "-2"     "$(mem_to_mb 4G5)"
is "negative rejected"     "-2"     "$(mem_to_mb -1G)"

echo "== gres_gpu_parse =="
gp() { gres_gpu_parse "$1" 2>/dev/null || echo INVALID; }
is "typed with count"      "h100	4"  "$(gp gpu:h100:4)"
is "typed, count omitted"  "h100	1"  "$(gp gpu:h100)"
is "type with dots/digits" "rtx_pro_6000.24gb	2" "$(gp gpu:rtx_pro_6000.24gb:2)"
# Each of these is rejected by Slurm; the old parser coerced them all to count 0,
# which then silently passed every downstream cap check.
is "non-numeric count"     "INVALID" "$(gp gpu:h100:abc)"
is "empty type"            "INVALID" "$(gp gpu::2)"
is "zero count"            "INVALID" "$(gp gpu:h100:0)"
is "negative count"        "INVALID" "$(gp gpu:h100:-1)"
is "too many fields"       "INVALID" "$(gp gpu:h100:1:extra)"
is "not a gpu gres"        "INVALID" "$(gp mps:100)"
is "bare gpu"              "INVALID" "$(gp gpu)"
# An untyped "gpu:2" needs no special case: it parses as the type "2", and the
# caller's "does this type exist" check rejects it — exactly as Slurm does.
is "untyped parses as type" "2	1"  "$(gp gpu:2)"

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

echo "== agent-scancel.sh refuses before it reaches scancel =="
AS="$REPO/bin/agent-scancel.sh"
"$AS" >/dev/null 2>&1;                 is "no args is usage"        "2" "$?"
"$AS" '12x' >/dev/null 2>&1;           is "non-numeric refused"     "1" "$?"
"$AS" '--user=x' >/dev/null 2>&1;      is "flag smuggling refused"  "1" "$?"
"$AS" '123_4' >/dev/null 2>&1;         is "array task refused"      "1" "$?"
# A fake squeue/scancel pair: the real ones must never be reached from a unit test.
FAKE=$(mktemp -d "$HOME/.agent-scancel-test.XXXXXX")
cat > "$FAKE/squeue" <<'SQ'
#!/usr/bin/env bash
case "$*" in
  *" 101 "*) echo "$USER|ubelix-agent|mine|PENDING" ;;
  *" 102 "*) echo "$USER|(null)|tunnel|RUNNING" ;;
  *" 103 "*) echo "someone|ubelix-agent|theirs|PENDING" ;;
esac
SQ
printf '#!/usr/bin/env bash\necho "$1" >> "%s/cancelled"\n' "$FAKE" > "$FAKE/scancel"
chmod +x "$FAKE/squeue" "$FAKE/scancel"
PATH="$FAKE:$PATH" "$AS" 101 >/dev/null 2>&1;  is "tagged own job cancelled"  "0" "$?"
PATH="$FAKE:$PATH" "$AS" 102 >/dev/null 2>&1;  is "untagged own job refused"  "1" "$?"
PATH="$FAKE:$PATH" "$AS" 103 >/dev/null 2>&1;  is "other user's job refused"  "1" "$?"
PATH="$FAKE:$PATH" "$AS" 104 >/dev/null 2>&1;  is "unknown job skipped"       "1" "$?"
is "only 101 reached scancel" "101" "$(cat "$FAKE/cancelled" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
rm -rf "$FAKE"

echo "== preflight: directive forms that used to be misread =="
if command -v sinfo >/dev/null 2>&1; then
    PF=$(mktemp -d "$HOME/.preflight-test.XXXXXX")
    hdr='#!/bin/bash
#SBATCH --time=00:05:00
#SBATCH --nodes=1'
    pf() { printf '%s\n%s\n' "$hdr" "$1" > "$PF/j.sh"; (cd "$PF" && "$REPO/bin/sbatch-preflight.sh" j.sh 2>&1); }
    is "srun --gres=none is not the inner-srun mistake" "0" \
       "$(pf $'#SBATCH --mem=1G\nsrun --gres=none hostname' | grep -c "inner 'srun")"
    is "srun --gres=gpu:x:1 still is"                  "1" \
       "$(pf $'#SBATCH --mem=1G\nsrun --gres=gpu:h100:1 hostname' | grep -c "inner 'srun")"
    is "-D is --chdir (node-local caught)"             "1" \
       "$(pf $'#SBATCH --mem=1G\n#SBATCH -D /tmp\nhostname' | grep -c 'chdir.*node-local')"
    is "--mem-per-gpu counts as a memory request"      "0" \
       "$(pf $'#SBATCH --mem-per-gpu=8G\nhostname' | grep -c 'no --mem')"
    is "conditional hook source is recognised"         "1" \
       "$(VERBOSE=1 pf $'#SBATCH --mem=1G\n[[ -r ~/h ]] && source ~/.local/bin/notify-hook.sh\nhostname' | grep -c 'notify-hook.sh sourced')"
    rm -rf "$PF"
else
    echo "  (skipped: no Slurm client)"
fi

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%s%d passed, 0 failed.%s\n' "${C_GRN:-}" "$PASS" "${C_OFF:-}"
    exit 0
else
    printf '%s%d passed, %d FAILED.%s\n' "${C_RED:-}" "$PASS" "$FAIL" "${C_OFF:-}"
    exit 1
fi

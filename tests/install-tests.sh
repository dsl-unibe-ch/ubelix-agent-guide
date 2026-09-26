#!/usr/bin/env bash
# install-tests.sh — the installer must never destroy anything it did not create.
#
# Everything happens in a throwaway directory; your real ~/.claude and ~/.codex are not
# touched, and no Slurm job is submitted.
#
#   tests/install-tests.sh
#
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd -- "$HERE/.." && pwd)

PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); printf '  ok    %s\n' "$1"
       else FAIL=$((FAIL+1)); printf '  FAIL  %s\n        expected %s, got %s\n' "$1" "$2" "$3"; fi; }

# Must live on shared storage: preflight now checks the working directory, and a project
# under /tmp would fail for that reason instead of the one under test.
ROOT=$(mktemp -d "$HOME/.ubelix-install-test.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT

P="$ROOT/project"
mkdir -p "$P/.github" "$P/.claude/skills/ubelix"
printf 'PROJECT-OWN-RULES\n'    > "$P/AGENTS.md"
printf 'PROJECT-OWN-CLAUDE\n'   > "$P/CLAUDE.md"
printf 'PROJECT-OWN-COPILOT\n'  > "$P/.github/copilot-instructions.md"
printf 'SOMEONES-CUSTOM-SKILL\n' > "$P/.claude/skills/ubelix/custom.txt"
cp "$P/AGENTS.md" "$ROOT/pristine-agents.md"

echo "== project install runs twice, back to back =="
"$REPO/install.sh" --project "$P" >/dev/null 2>&1
"$REPO/install.sh" --project "$P" >/dev/null 2>&1   # same second, on purpose

echo "== existing instruction content survives =="
is "AGENTS.md content kept"   "1" "$(grep -c PROJECT-OWN-RULES   "$P/AGENTS.md")"
is "CLAUDE.md content kept"   "1" "$(grep -c PROJECT-OWN-CLAUDE  "$P/CLAUDE.md")"
is "copilot content kept"     "1" "$(grep -c PROJECT-OWN-COPILOT "$P/.github/copilot-instructions.md")"

echo "== the block is merged, not duplicated =="
for f in AGENTS.md CLAUDE.md .github/copilot-instructions.md; do
    is "one block in $f" "1" "$(grep -c 'ubelix-agent-guide:begin' "$P/$f")"
done

echo "== backups do not collide, and the first is pristine =="
oldest=$(ls -tr "$P"/AGENTS.md.bak-* 2>/dev/null | head -n1)
is "two distinct backups" "2" "$(ls "$P"/AGENTS.md.bak-* 2>/dev/null | wc -l | tr -d ' ')"
if [ -n "$oldest" ] && cmp -s "$oldest" "$ROOT/pristine-agents.md"; then
    is "oldest backup is the original" "yes" "yes"
else
    is "oldest backup is the original" "yes" "no"
fi

echo "== a pre-existing custom skill is not silently destroyed =="
is "custom file recoverable" "SOMEONES-CUSTOM-SKILL" \
   "$(cat "$P"/.claude/skills/ubelix.bak-*/custom.txt 2>/dev/null | head -n1)"

echo "== the installed skill is complete and self-contained =="
S="$P/.claude/skills/ubelix"
is "SKILL.md present"  "1" "$([ -f "$S/SKILL.md" ] && echo 1 || echo 0)"
is "templates shipped" "1" "$([ -f "$S/templates/gpu-job.sh" ] && echo 1 || echo 0)"
is "references shipped" "1" "$([ -f "$S/references/failures.md" ] && echo 1 || echo 0)"
is "commands shipped"  "1" "$([ -x "$S/bin/sbatch-preflight.sh" ] && echo 1 || echo 0)"

echo "== the copy works with no reference back to this repo =="
# Run from the project, using only the project's own copy of the tools.
out=$(cd "$P" && "$S/bin/sbatch-preflight.sh" "$S/templates/gpu-job.sh" 2>&1 | tail -n1)
is "preflight runs from the copy" "clean." "$(printf '%s' "$out" | tr -d '\033' | sed 's/\[[0-9;]*m//g')"

echo "== every path the shipped instructions name actually exists =="
missing=0
for p in $(grep -oE '\[[^]]+\]\(([a-z]+/)?[a-z0-9._-]+\)' "$S/SKILL.md" | sed 's/.*(\(.*\))/\1/'); do
    [ -e "$S/$p" ] || { missing=$((missing+1)); printf '        missing: %s\n' "$p"; }
done
is "skill relative links resolve" "0" "$missing"

echo "== global install: the agent-scancel allow rule is merged, once, and removed again =="
H="$ROOT/home"
mkdir -p "$H/.claude"
printf '{"model":"opus","permissions":{"allow":["Bash(git status)"]}}\n' > "$H/.claude/settings.json"
HOME="$H" "$REPO/install.sh" --no-seed --no-notify >/dev/null 2>&1
HOME="$H" "$REPO/install.sh" --no-seed --no-notify >/dev/null 2>&1   # twice: no duplicate
SJ="$H/.claude/settings.json"
is "settings still parse"        "0" "$(jq -e . "$SJ" >/dev/null 2>&1; echo $?)"
is "rule added exactly once"     "1" "$(jq '[.permissions.allow[] | select(. == "Bash(agent-scancel.sh *)")] | length' "$SJ")"
is "existing rule kept"          "1" "$(jq '[.permissions.allow[] | select(. == "Bash(git status)")] | length' "$SJ")"
is "other keys kept"             "opus" "$(jq -r .model "$SJ")"
is "command linked"              "1" "$([ -L "$H/.local/bin/agent-scancel.sh" ] && echo 1 || echo 0)"
HOME="$H" "$REPO/install.sh" --uninstall >/dev/null 2>&1
is "uninstall removes the rule"  "0" "$(jq '[.permissions.allow[]? | select(. == "Bash(agent-scancel.sh *)")] | length' "$SJ")"
is "uninstall keeps user's rule" "1" "$(jq '[.permissions.allow[]? | select(. == "Bash(git status)")] | length' "$SJ")"

echo "== an unparsable settings.json is left alone =="
H2="$ROOT/home2"; mkdir -p "$H2/.claude"
printf '{ not json\n' > "$H2/.claude/settings.json"
HOME="$H2" "$REPO/install.sh" --no-seed --no-notify >/dev/null 2>&1
is "broken file untouched" "{ not json" "$(cat "$H2/.claude/settings.json")"

echo "== no settings.json yet: one is created =="
H3="$ROOT/home3"; mkdir -p "$H3"
HOME="$H3" "$REPO/install.sh" --no-seed --no-notify >/dev/null 2>&1
is "created with the rule" "Bash(agent-scancel.sh *)" "$(jq -r '.permissions.allow[0]' "$H3/.claude/settings.json" 2>/dev/null)"

echo
if [ "$FAIL" -eq 0 ]; then
    printf '%d passed, 0 failed.\n' "$PASS"; exit 0
else
    printf '%d passed, %d FAILED.\n' "$PASS" "$FAIL"; exit 1
fi

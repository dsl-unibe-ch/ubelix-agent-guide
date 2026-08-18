#!/usr/bin/env bash
# install.sh — install ubelix-notify on its own.
#
#   ./install.sh                 install for the current user
#   ./install.sh --dry-run       show what would change, touch nothing
#   ./install.sh --uninstall     remove it again
#
# Installs:
#   ~/.local/bin/ubelix-notify.sh    the command
#   ~/.local/bin/notify-hook.sh      the snippet job scripts source
#   ~/.claude/skills/ubelix-notify   the skill, so Claude Code and Copilot can drive it
#
# This is deliberately independent of the rest of ubelix-agent-guide: nothing here reads
# _ubelix_lib.sh, and nothing here edits your CLAUDE.md or AGENTS.md. If you already ran
# the guide's own install.sh you have this already and do not need to run it again.
#
# Your config (~/.config/ubelix-agent/notify.conf) is never written or removed by this
# script — that is what `ubelix-notify.sh setup` is for.
#
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
    _t=$(readlink "$SELF")
    case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname -- "$SELF")/$_t" ;; esac
done
SRC=$(cd -- "$(dirname -- "$SELF")" && pwd)

DRY=0; MODE=install
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run|-n) DRY=1 ;;
        --uninstall)  MODE=uninstall ;;
        -h|--help)    sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say() { printf '  %s\n' "$*"; }
act() { if [ "$DRY" = 1 ]; then printf '  would: %s\n' "$*"; else printf '  %s\n' "$*"; fi; }
run() { [ "$DRY" = 1 ] || "$@"; }

link() {
    local target="$1" name="$2"
    if [ -L "$name" ] && [ "$(readlink -f "$name")" = "$(readlink -f "$target")" ]; then
        say "already linked: $name"; return 0
    fi
    if [ -e "$name" ] && [ ! -L "$name" ]; then
        echo "  refusing to replace real file/dir: $name" >&2; return 1
    fi
    act "link $name -> $target"
    run mkdir -p "$(dirname -- "$name")"
    run ln -sfn "$target" "$name"
}

TARGETS="
$HOME/.local/bin/ubelix-notify.sh
$HOME/.local/bin/notify-hook.sh
$HOME/.claude/skills/ubelix-notify
"

if [ "$MODE" = uninstall ]; then
    echo "removing ubelix-notify"
    for n in $TARGETS; do
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; else say "not linked: $n"; fi
    done
    echo
    say "kept your config and any pending reaper jobs."
    say "config: $HOME/.config/ubelix-agent/notify.conf  (delete it yourself if you want)"
    say "check for reapers still queued:  squeue --me --name=\$(echo notify-*)"
    exit 0
fi

echo "installing ubelix-notify (from $SRC)"
echo
echo "commands -> ~/.local/bin"
link "$SRC/bin/ubelix-notify.sh"        "$HOME/.local/bin/ubelix-notify.sh"
link "$SRC/templates/notify-hook.sh"    "$HOME/.local/bin/notify-hook.sh"

case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) say "note: ~/.local/bin is not on PATH — add it in ~/.bashrc" ;;
esac

echo
echo "skill -> ~/.claude/skills"
link "$SRC" "$HOME/.claude/skills/ubelix-notify"

echo
if [ "$DRY" = 1 ]; then
    echo "dry run — nothing changed."
else
    echo "done. Next:"
    echo "    ubelix-notify.sh setup      configure Telegram (three minutes, on your phone)"
    echo "    ubelix-notify.sh test       prove it can reach you"
fi

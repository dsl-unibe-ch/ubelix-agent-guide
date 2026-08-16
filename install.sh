#!/usr/bin/env bash
# install.sh — wire this guide into your coding agents.
#
#   ./install.sh                     global install for the current user (default)
#   ./install.sh --dsl               ...and the DSL-specific layer
#   ./install.sh --project <path>    drop agent files into one project
#   ./install.sh --dry-run           show what would change, touch nothing
#   ./install.sh --uninstall         undo a global install
#
# Global install:
#   ~/.local/bin/{ubelix-facts.sh,sbatch-preflight.sh}   symlinks
#   ~/.claude/skills/ubelix[-dsl]                        symlinks (Claude Code)
#   ~/.claude/CLAUDE.md                                  marked block importing AGENTS.md
#   ~/.codex/AGENTS.md                                   marked block with AGENTS.md inlined
#
# Existing files are backed up before they are touched, and every edit is confined to a
# marked block so --uninstall can remove exactly what was added.
#
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
    _t=$(readlink "$SELF")
    case "$_t" in /*) SELF="$_t" ;; *) SELF="$(dirname -- "$SELF")/$_t" ;; esac
done
REPO=$(cd -- "$(dirname -- "$SELF")" && pwd)

BEGIN='<!-- ubelix-agent-guide:begin -->'
END='<!-- ubelix-agent-guide:end -->'
STAMP=$(date +%Y%m%d-%H%M%S)

PREFS="$HOME/.config/ubelix-agent/preferences.md"

MODE=global; PROJECT=""; WITH_DSL=0; DRY=0; SEED=1
while [ $# -gt 0 ]; do
    case "$1" in
        --no-seed)   SEED=0 ;;
        --global)    MODE=global ;;
        --project)   MODE=project; PROJECT="${2:-}"; shift
                     [ -n "$PROJECT" ] || { echo "--project needs a path" >&2; exit 2; } ;;
        --dsl)       WITH_DSL=1 ;;
        --dry-run|-n) DRY=1 ;;
        --uninstall) MODE=uninstall ;;
        -h|--help)   sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '  %s\n' "$*"; }
act()  { if [ "$DRY" = 1 ]; then printf '  would: %s\n' "$*"; else printf '  %s\n' "$*"; fi; }
run()  { [ "$DRY" = 1 ] || "$@"; }

backup() {
    [ -e "$1" ] || return 0
    act "backup $1 -> $1.bak-$STAMP"
    run cp -p "$1" "$1.bak-$STAMP"
}

# link <target> <linkname>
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

# write_block <file> <content-file-or-empty> <inline:0|1>
# Replaces the marked block if present, appends it otherwise.
write_block() {
    local file="$1" body="$2"
    run mkdir -p "$(dirname -- "$file")"
    if [ -f "$file" ] && grep -qF "$BEGIN" "$file"; then
        backup "$file"
        act "refresh block in $file"
        if [ "$DRY" = 0 ]; then
            awk -v b="$BEGIN" -v e="$END" '
                index($0, b) { skip = 1; next }
                index($0, e) { skip = 0; next }
                !skip { print }
            ' "$file" > "$file.tmp.$$"
            { cat "$file.tmp.$$"; printf '%s\n%s\n%s\n' "$BEGIN" "$body" "$END"; } > "$file"
            rm -f "$file.tmp.$$"
        fi
    else
        backup "$file"
        act "append block to $file"
        if [ "$DRY" = 0 ]; then
            [ -s "$file" ] && printf '\n' >> "$file"
            printf '%s\n%s\n%s\n' "$BEGIN" "$body" "$END" >> "$file"
        fi
    fi
}

strip_block() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -qF "$BEGIN" "$file" || { say "no block in $file"; return 0; }
    backup "$file"
    act "remove block from $file"
    if [ "$DRY" = 0 ]; then
        awk -v b="$BEGIN" -v e="$END" '
            index($0, b) { skip = 1; next }
            index($0, e) { skip = 0; next }
            !skip { print }
        ' "$file" > "$file.tmp.$$"
        mv "$file.tmp.$$" "$file"
        # If our block was the only thing in there, do not leave an empty file behind.
        if [ ! -s "$file" ] || ! grep -q '[^[:space:]]' "$file"; then
            say "removing now-empty $file"
            rm -f "$file"
        fi
    fi
}

# ------------------------------------------------------------------- uninstall

if [ "$MODE" = uninstall ]; then
    echo "uninstalling ubelix-agent-guide (repo: $REPO)"
    for s in "$REPO"/bin/*.sh; do
        b=$(basename -- "$s"); case "$b" in _*) continue ;; esac
        n="$HOME/.local/bin/$b"
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; fi
    done
    for n in "$HOME/.claude/skills/ubelix" "$HOME/.claude/skills/ubelix-dsl"; do
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; else say "not linked: $n"; fi
    done
    strip_block "$HOME/.claude/CLAUDE.md"
    strip_block "$HOME/.codex/AGENTS.md"
    [ -f "$PREFS" ] && say "kept your preferences: $PREFS  (delete it yourself if you want)"
    echo
    echo "done. Backups: *.bak-$STAMP"
    exit 0
fi

# ---------------------------------------------------------------------- project

if [ "$MODE" = project ]; then
    [ -d "$PROJECT" ] || { echo "no such directory: $PROJECT" >&2; exit 2; }
    PROJECT=$(cd -- "$PROJECT" && pwd)
    echo "installing into project: $PROJECT"

    # AGENTS.md is inlined so the project stays self-contained for collaborators who
    # do not have this guide checked out.
    for f in AGENTS.md .github/copilot-instructions.md; do
        act "write $PROJECT/$f"
        run mkdir -p "$(dirname -- "$PROJECT/$f")"
        run cp "$REPO/AGENTS.md" "$PROJECT/$f"
    done

    act "write $PROJECT/CLAUDE.md"
    if [ "$DRY" = 0 ]; then
        cat > "$PROJECT/CLAUDE.md" <<EOF
@AGENTS.md

For Slurm, storage, module, container or OnDemand work on UBELIX, use the **ubelix**
skill. If it is not installed, the full guide lives at:
$REPO
EOF
    fi

    echo
    echo "done. Commit AGENTS.md, CLAUDE.md and .github/copilot-instructions.md."
    echo "Claude Code, Codex and Copilot each read one of them."
    exit 0
fi

# ----------------------------------------------------------------------- global

echo "installing ubelix-agent-guide (repo: $REPO)"
echo
echo "commands -> ~/.local/bin"
for s in "$REPO"/bin/*.sh; do
    b=$(basename -- "$s")
    case "$b" in _*) continue ;; esac        # _ubelix_lib.sh is sourced, not run
    link "$s" "$HOME/.local/bin/$b"
done
case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) say "note: ~/.local/bin is not on PATH — add it in ~/.bashrc" ;;
esac

echo
echo "skills -> ~/.claude/skills"
link "$REPO/skills/ubelix" "$HOME/.claude/skills/ubelix"
if [ "$WITH_DSL" = 1 ]; then
    link "$REPO/skills/ubelix-dsl" "$HOME/.claude/skills/ubelix-dsl"
else
    say "DSL layer not installed (pass --dsl if you want it)"
fi

echo
echo "personal preferences"
if [ -f "$PREFS" ]; then
    say "already present: $PREFS  (never overwritten)"
else
    act "create $PREFS"
    if [ "$DRY" = 0 ]; then
        mkdir -p "$(dirname -- "$PREFS")"
        cp "$REPO/templates/preferences.md" "$PREFS"
    fi
    if [ "$SEED" = 1 ]; then
        rows=$("$REPO/bin/ubelix-shortcuts.sh" --hpc 2>/dev/null)
        n=$(printf '%s' "$rows" | grep -c '^|' || true)
        if [ "${n:-0}" -gt 0 ]; then
            act "seed $n shell shortcut(s) from your shell config"
            [ "$DRY" = 0 ] && printf '%s\n' "$rows" >> "$PREFS"
            [ "$DRY" = 1 ] && printf '%s\n' "$rows" | sed 's/^/         /'
        else
            say "no shell shortcuts found to seed"
        fi
    else
        say "seeding skipped (--no-seed)"
    fi
fi

echo
echo "instructions"
write_block "$HOME/.claude/CLAUDE.md" "@$REPO/AGENTS.md
@$PREFS

For Slurm, storage, module, container or OnDemand work on UBELIX, use the **ubelix** skill."

# Codex has no import mechanism, so the content is inlined. Re-run install.sh after
# editing AGENTS.md or your preferences to refresh it.
write_block "$HOME/.codex/AGENTS.md" "$(cat "$REPO/AGENTS.md")

---

$(cat "$PREFS" 2>/dev/null)"

echo
if [ "$DRY" = 1 ]; then
    echo "dry run — nothing changed."
else
    echo "done. Verify with:"
    echo "    ubelix-facts.sh"
    echo "    sbatch-preflight.sh $REPO/templates/gpu-job.sh"
    echo
    echo "Backups of anything modified: *.bak-$STAMP"
fi

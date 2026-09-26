#!/usr/bin/env bash
# install.sh — wire this guide into your coding agents.
#
#   ./install.sh                     global install for the current user (default)
#   ./install.sh --dsl               ...and the DSL-specific layer
#   ./install.sh --no-notify         skip the job-notification layer (installed by default)
#   ./install.sh --no-permissions    do not add the agent-scancel.sh allow rule to Claude Code
#   ./install.sh --project <path>    drop agent files into one project
#   ./install.sh --dry-run           show what would change, touch nothing
#   ./install.sh --uninstall         undo a global install
#
# Global install:
#   ~/.local/bin/*.sh            symlinks to the commands
#   ~/.claude/skills/ubelix[-dsl,-notify]  symlink — discovered by Claude Code AND Copilot
#   ~/.claude/CLAUDE.md          marked block importing AGENTS.md and your preferences
#   ~/.codex/AGENTS.md           marked block with both inlined (Codex has no skill lookup)
#   ~/.claude/settings.json      one allow rule, Bash(agent-scancel.sh *), merged with jq
#
# Project install (--project) merges the same rules into that project's AGENTS.md,
# CLAUDE.md and .github/copilot-instructions.md, and copies the self-contained skill to
# .claude/skills/ubelix/ so the instructions it ships are actually followable there.
#
# Nothing is overwritten: files are edited only inside a marked block, existing content is
# preserved, and anything touched is backed up under a name that never collides.
# --uninstall reverses a global install; a project install is undone by deleting the
# marked block and .claude/skills/ubelix/.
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

MODE=global; PROJECT=""; WITH_DSL=0; WITH_NOTIFY=1; DRY=0; SEED=1; WITH_PERMS=1
while [ $# -gt 0 ]; do
    case "$1" in
        --no-seed)   SEED=0 ;;
        --no-permissions) WITH_PERMS=0 ;;
        --global)    MODE=global ;;
        --project)   MODE=project; PROJECT="${2:-}"; shift
                     [ -n "$PROJECT" ] || { echo "--project needs a path" >&2; exit 2; } ;;
        --dsl)       WITH_DSL=1 ;;
        --notify)    WITH_NOTIFY=1 ;;
        --no-notify) WITH_NOTIFY=0 ;;
        --dry-run|-n) DRY=1 ;;
        --uninstall) MODE=uninstall ;;
        -h|--help)   sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

say()  { printf '  %s\n' "$*"; }
act()  { if [ "$DRY" = 1 ]; then printf '  would: %s\n' "$*"; else printf '  %s\n' "$*"; fi; }
run()  { [ "$DRY" = 1 ] || "$@"; }

# Never overwrite an existing backup: two installs in the same second would otherwise
# reuse the name, and the pristine copy would be replaced by the already-installed one.
backup_name() {
    local base="$1.bak-$STAMP" n=1
    while [ -e "$base" ]; do base="$1.bak-$STAMP.$n"; n=$((n+1)); done
    printf '%s' "$base"
}

backup() {
    [ -e "$1" ] || return 0
    local dest; dest=$(backup_name "$1")
    act "backup $1 -> $dest"
    run cp -p "$1" "$dest"
}

# Same, for a directory tree.
backup_tree() {
    [ -e "$1" ] || return 0
    local dest; dest=$(backup_name "$1")
    act "backup $1/ -> $dest/"
    run cp -Rp "$1" "$dest"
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

# Claude Code blocks plain scancel in auto mode, because it cannot tell the agent's jobs
# from the user's own. agent-scancel.sh can (it only cancels jobs tagged ubelix-agent), so
# that one command is allowed instead. Edited with jq, never by hand: a settings.json that
# fails to parse silently disables every setting in it, so an unparsable file is left alone.
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
SCANCEL_RULE='Bash(agent-scancel.sh *)'

claude_allow() {
    command -v jq >/dev/null 2>&1 || {
        say "no jq: add \"$SCANCEL_RULE\" to permissions.allow in $CLAUDE_SETTINGS yourself"
        return 0; }
    if [ -f "$CLAUDE_SETTINGS" ]; then
        jq -e . "$CLAUDE_SETTINGS" >/dev/null 2>&1 || {
            echo "  $CLAUDE_SETTINGS does not parse; left alone" >&2; return 0; }
        if jq -e --arg r "$SCANCEL_RULE" '(.permissions.allow // []) | index($r)' \
                "$CLAUDE_SETTINGS" >/dev/null; then
            say "already allowed: $SCANCEL_RULE"; return 0
        fi
        backup "$CLAUDE_SETTINGS"
    fi
    act "allow $SCANCEL_RULE in $CLAUDE_SETTINGS"
    [ "$DRY" = 0 ] || return 0
    mkdir -p "$(dirname -- "$CLAUDE_SETTINGS")"
    { [ -f "$CLAUDE_SETTINGS" ] && cat "$CLAUDE_SETTINGS" || echo '{}'; } \
        | jq --arg r "$SCANCEL_RULE" '.permissions.allow = ((.permissions.allow // []) + [$r])' \
        > "$CLAUDE_SETTINGS.tmp.$$" && mv "$CLAUDE_SETTINGS.tmp.$$" "$CLAUDE_SETTINGS"
}

claude_disallow() {
    [ -f "$CLAUDE_SETTINGS" ] && command -v jq >/dev/null 2>&1 || return 0
    jq -e --arg r "$SCANCEL_RULE" '(.permissions.allow // []) | index($r)' \
        "$CLAUDE_SETTINGS" >/dev/null 2>&1 || return 0
    backup "$CLAUDE_SETTINGS"
    act "remove $SCANCEL_RULE from $CLAUDE_SETTINGS"
    [ "$DRY" = 0 ] || return 0
    jq --arg r "$SCANCEL_RULE" '.permissions.allow -= [$r]
            | if .permissions.allow == [] then del(.permissions.allow) else . end
            | if .permissions == {} then del(.permissions) else . end' \
        "$CLAUDE_SETTINGS" > "$CLAUDE_SETTINGS.tmp.$$" \
        && mv "$CLAUDE_SETTINGS.tmp.$$" "$CLAUDE_SETTINGS"
}

# ------------------------------------------------------------------- uninstall

if [ "$MODE" = uninstall ]; then
    echo "uninstalling ubelix-agent-guide (repo: $REPO)"
    for s in "$REPO"/bin/*.sh; do
        b=$(basename -- "$s"); case "$b" in _*) continue ;; esac
        n="$HOME/.local/bin/$b"
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; fi
    done
    for n in "$HOME/.local/bin/ubelix-notify.sh" "$HOME/.local/bin/notify-hook.sh"; do
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; fi
    done
    for n in "$HOME/.claude/skills/ubelix" "$HOME/.claude/skills/ubelix-dsl" \
             "$HOME/.claude/skills/ubelix-notify"; do
        if [ -L "$n" ]; then act "unlink $n"; run rm -f "$n"; else say "not linked: $n"; fi
    done
    strip_block "$HOME/.claude/CLAUDE.md"
    strip_block "$HOME/.codex/AGENTS.md"
    claude_disallow
    [ -f "$PREFS" ] && say "kept your preferences: $PREFS  (delete it yourself if you want)"
    if [ -f "$HOME/.config/ubelix-agent/notify.conf" ]; then
        say "kept your notification config: $HOME/.config/ubelix-agent/notify.conf"
    fi
    echo
    echo "done. Backups: *.bak-$STAMP"
    exit 0
fi

# ---------------------------------------------------------------------- project

if [ "$MODE" = project ]; then
    [ -d "$PROJECT" ] || { echo "no such directory: $PROJECT" >&2; exit 2; }
    PROJECT=$(cd -- "$PROJECT" && pwd)
    echo "installing into project: $PROJECT"

    # Merge into a marked block rather than overwriting: these files routinely already
    # exist and hold the project's own instructions, which must survive.
    echo
    echo "instructions (existing content preserved)"
    body=$(cat "$REPO/AGENTS.md")
    for f in AGENTS.md .github/copilot-instructions.md; do
        write_block "$PROJECT/$f" "$body"
    done
    write_block "$PROJECT/CLAUDE.md" "@AGENTS.md

For Slurm, storage, module, container or OnDemand work on UBELIX, use the **ubelix**
skill in .claude/skills/ubelix/."

    # A colleague who receives only the instruction files cannot follow them: they
    # reference templates and reference pages that would not exist in their checkout.
    # Ship the skill itself, which carries its own assets.
    echo
    echo "skill + assets"
    # Copy into a staging directory and swap, so a failed copy cannot leave the project
    # with no skill at all. Anything already there is backed up first, never deleted
    # silently — it may be someone's customised copy.
    install_skill() {
        local src="$1" dest="$2" stage
        if [ -e "$dest" ]; then
            backup_tree "$dest"
            act "replace $dest"
        else
            act "install $dest"
        fi
        [ "$DRY" = 0 ] || return 0
        mkdir -p "$(dirname -- "$dest")"
        stage="$dest.staging.$$"
        rm -rf "$stage"
        cp -R "$src" "$stage" || { rm -rf "$stage"; echo "  copy failed; left $dest alone" >&2; return 1; }
        rm -rf "$dest"
        mv "$stage" "$dest"
    }
    install_skill "$REPO/skills/ubelix" "$PROJECT/.claude/skills/ubelix"
    if [ "$WITH_DSL" = 1 ]; then
        install_skill "$REPO/skills/ubelix-dsl" "$PROJECT/.claude/skills/ubelix-dsl"
    fi
    if [ "$WITH_NOTIFY" = 1 ]; then
        install_skill "$REPO/skills/ubelix-notify" "$PROJECT/.claude/skills/ubelix-notify"
    fi

    echo
    echo "done. Commit these:"
    echo "    AGENTS.md                        Codex, and any AGENTS.md-aware tool"
    echo "    CLAUDE.md                        Claude Code"
    echo "    .github/copilot-instructions.md  GitHub Copilot"
    echo "    .claude/skills/ubelix/           the skill, read by both Claude Code and Copilot"
    echo
    echo "Note: --uninstall only reverses a global install. To remove this, delete the"
    echo "block marked '$BEGIN' from the three files and drop .claude/skills/ubelix"
    echo "(plus .claude/skills/ubelix-dsl and .claude/skills/ubelix-notify if present)."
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

# The notifier lives in its own skill and keeps its own bin/, because it is meant to be
# installable without the rest of the guide (skills/ubelix-notify/install.sh does exactly
# that). Here it just comes along for the ride.
if [ "$WITH_NOTIFY" = 1 ]; then
    link "$REPO/skills/ubelix-notify/bin/ubelix-notify.sh"     "$HOME/.local/bin/ubelix-notify.sh"
    link "$REPO/skills/ubelix-notify/templates/notify-hook.sh" "$HOME/.local/bin/notify-hook.sh"
fi

echo
echo "skills -> ~/.claude/skills"
link "$REPO/skills/ubelix" "$HOME/.claude/skills/ubelix"
if [ "$WITH_DSL" = 1 ]; then
    link "$REPO/skills/ubelix-dsl" "$HOME/.claude/skills/ubelix-dsl"
else
    say "DSL layer not installed (pass --dsl if you want it)"
fi
if [ "$WITH_NOTIFY" = 1 ]; then
    link "$REPO/skills/ubelix-notify" "$HOME/.claude/skills/ubelix-notify"
else
    say "notification layer not installed (pass --notify if you want it)"
fi

echo
echo "agent permissions"
if [ "$WITH_PERMS" = 1 ]; then
    claude_allow
else
    say "skipped (--no-permissions): Claude Code will ask before every agent-scancel.sh"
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
    [ "$WITH_NOTIFY" = 1 ] && \
    echo "    ubelix-notify.sh setup           to be told when your jobs start and finish"
    echo
    echo "Backups of anything modified: *.bak-$STAMP"
fi

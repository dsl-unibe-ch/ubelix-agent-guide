#!/usr/bin/env bash
# ubelix-shortcuts.sh — read your shell config and print your aliases and functions as
# markdown table rows, ready to paste into ~/.config/ubelix-agent/preferences.md.
#
# The point is that an agent should understand you when you say "check sqm", while still
# writing the full expansion into job scripts — batch jobs get a non-interactive shell
# where aliases do not exist.
#
#   ubelix-shortcuts.sh            table rows for every alias/function found
#   ubelix-shortcuts.sh --hpc      only the ones that look cluster-related
#
set -uo pipefail

ONLY_HPC=0
case "${1:-}" in
    --hpc) ONLY_HPC=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    "") ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
esac

FILES=("$HOME/.bashrc" "$HOME/.bash_aliases" "$HOME/.bash_profile" "$HOME/.profile")
while IFS= read -r f; do FILES+=("$f"); done < <(find "$HOME/.bashrc.d" -maxdepth 1 -type f 2>/dev/null)

HPC_RE='squeue|sbatch|sacct|scancel|sinfo|srun|salloc|slurm|module|conda|mamba|uv |venv|apptainer|singularity|scratch|storage|ubelix|gpu|node|kernel|jupyter|tunnel'

for f in "${FILES[@]}"; do
    [ -r "$f" ] || continue
    awk -v src="${f/#$HOME/\~}" -v only_hpc="$ONLY_HPC" -v hpc_re="$HPC_RE" '
        function clean(s) {
            gsub(/\t/, " ", s); gsub(/  +/, " ", s)
            gsub(/^ +| +$/, "", s)
            gsub(/\|/, "\\|", s)        # escape for the markdown table
            return s
        }
        function emit(name, body) {
            body = clean(body)
            if (body == "") return
            if (only_hpc == "1" && (name " " body) !~ hpc_re) return
            if (length(body) > 160) body = substr(body, 1, 157) "..."
            printf "| `%s` | `%s` | %s |\n", name, body, src
        }

        # alias name=value
        /^[[:space:]]*alias[[:space:]]+[A-Za-z_][A-Za-z0-9_]*=/ {
            line = $0
            sub(/^[[:space:]]*alias[[:space:]]+/, "", line)
            eq = index(line, "=")
            name = substr(line, 1, eq - 1)
            val  = substr(line, eq + 1)
            # strip one layer of surrounding quotes
            if (val ~ /^".*"$/ || val ~ /^'"'"'.*'"'"'$/) val = substr(val, 2, length(val) - 2)
            emit(name, val)
            next
        }

        # name() {   /   function name {   /   function name() {
        /^[[:space:]]*(function[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(\(\))?[[:space:]]*\{/ {
            hdr = $0
            sub(/^[[:space:]]*/, "", hdr)
            sub(/^function[[:space:]]+/, "", hdr)
            fname = hdr
            sub(/[[:space:]]*(\(\))?[[:space:]]*\{.*$/, "", fname)
            if (fname == "" || fname ~ /[^A-Za-z0-9_]/) next
            depth = gsub(/\{/, "{", $0) - gsub(/\}/, "}", $0)
            fbody = ""
            rest = $0; sub(/^[^{]*\{/, "", rest)
            if (clean(rest) != "") fbody = clean(rest)
            while (depth > 0 && (getline ln) > 0) {
                depth += gsub(/\{/, "{", ln) - gsub(/\}/, "}", ln)
                l = ln
                sub(/#.*$/, "", l)                    # drop comments
                if (depth == 0) sub(/\}[[:space:]]*$/, "", l)
                l = clean(l)
                # A line ending in a keyword that opens a block must not get a ";" after
                # it: "then; x" is a syntax error, and the table is meant to be pasteable.
                if (l == "") continue
                if (fbody == "") fbody = l
                else if (fbody ~ /(^|[ ;])(then|do|else|in)$/ || fbody ~ /[{|&]$/) fbody = fbody " " l
                else fbody = fbody "; " l
            }
            emit(fname, fbody)
            next
        }
    ' "$f"
done

#!/bin/sh
# File: agent/share/sbx/install-instruction.sh
#
# Runs INSIDE a sandbox: sbx exec SANDBOX sh -c "$(cat install-instruction.sh)" sh FILE NAME CONTENT
# Writes CONTENT into FILE between "<!-- BEGIN preferences:NAME -->" / "<!-- END preferences:NAME -->"
# markers, replacing any previous block and leaving the rest of the file untouched.
# The file is only rewritten when its content changes.
set -eu

file="$1"
name="$2"
content="$3"
begin="<!-- BEGIN preferences:$name -->"
end="<!-- END preferences:$name -->"

mkdir -p "$(dirname -- "$file")"
[ -e "$file" ] || : > "$file"

new="$(mktemp)"
trap 'rm -f "$new"' EXIT

# Keep everything outside the block, without trailing blank lines
awk -v b="$begin" -v e="$end" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    skip { next }
    { lines[++n] = $0 }
    END {
        while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--
        for (i = 1; i <= n; i++) print lines[i]
        if (n > 0) print ""
    }
' "$file" > "$new"
printf '%s\n%s\n%s\n' "$begin" "$content" "$end" >> "$new"

if ! cmp -s "$new" "$file"; then
    cat "$new" > "$file"
fi

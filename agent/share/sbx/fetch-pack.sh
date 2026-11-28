#!/bin/sh
# File: agent/share/sbx/fetch-pack.sh
#
# Runs INSIDE a sandbox (via `sbx exec SANDBOX sh -c "$(cat fetch-pack.sh)" sh PATH`).
# Decides what PATH needs in order to be viewed on the host and writes it as a tar
# stream (members relative to /) to stdout.
#
# Exit codes: 0 = tar written, 3 = PATH not in this sandbox, 4 = refused (too large), other = error.
# Messages for the user go to stderr prefixed with "sbx-fetch:".
#
#   directory                            -> the directory (size-capped)
#   page-like file in a dedicated folder -> the whole parent folder (size-capped)
#   page-like file in a broad folder,
#     or parent over the cap             -> the file + the relative references it names
#   anything else                        -> just the file

LIMIT_KB="${SBX_FETCH_LIMIT_KB:-51200}"
LIMIT_FILES="${SBX_FETCH_LIMIT_FILES:-500}"

path="$1"
case "$path" in
    /*) ;;
    *) exit 3 ;;
esac
[ -e "$path" ] || exit 3

warn() { echo "sbx-fetch: $*" >&2; }

rel() { printf '%s' "${1#/}"; }

is_broad() {
    case "$1" in
        / | /tmp | /var/tmp | /home | /home/agent | /root) return 0 ;;
    esac
    return 1
}

fits() {
    kb="$(du -sk -- "$1" 2>/dev/null | cut -f1)"
    n="$(find "$1" 2>/dev/null | head -n "$((LIMIT_FILES + 1))" | wc -l)"
    [ -n "$kb" ] && [ "$kb" -le "$LIMIT_KB" ] && [ "$n" -le "$LIMIT_FILES" ]
}

pack() {
    cd / && exec tar -cf - -- "$@"
}

# 1. Directory
if [ -d "$path" ]; then
    if ! is_broad "$path" && fits "$path"; then
        pack "$(rel "$path")"
    fi
    warn "$path is too large or too broad to copy (limit ${LIMIT_KB} KB / ${LIMIT_FILES} files)"
    exit 4
fi

# 2. Single-file formats
case "$path" in
    *.html | *.htm | *.xhtml | *.svg | *.md | *.markdown) ;;
    *) pack "$(rel "$path")" ;;
esac

# 3. Page-like file: copy its folder when that folder is dedicated and small enough
dir="$(dirname -- "$path")"
if ! is_broad "$dir" && fits "$dir"; then
    pack "$(rel "$dir")"
fi

# 4. Fallback: the file plus the relative references it names (best effort)
refs="$(grep -oE "(src|href|xlink:href)=(\"[^\"]*\"|'[^']*')|url\\([^)]*\\)|\\]\\([^)]*\\)" -- "$path" 2>/dev/null |
    sed -E "s/^(src|href|xlink:href)=//; s/^url\\(//; s/^\\]\\(//; s/\\)\$//; s/^[\"']//; s/[\"']\$//; s/[[:space:]].*\$//; s/[?#].*\$//" |
    sort -u)"

set -- "$(rel "$path")"
missing=""
old_ifs="$IFS"
IFS='
'
for ref in $refs; do
    case "$ref" in
        '' | /* | *:* ) continue ;; # absolute, scheme (http:, data:, mailto:) or empty
    esac
    target="$(realpath -sm -- "$dir/$ref" 2>/dev/null || printf '%s' "$dir/$ref")"
    if [ -f "$target" ]; then
        set -- "$@" "$(rel "$target")"
    else
        missing="$missing $ref"
    fi
done
IFS="$old_ifs"

if [ -n "$missing" ]; then
    warn "copied $path without its folder; references not found:$missing"
elif [ "$#" -gt 1 ]; then
    warn "copied $path with $(($# - 1)) referenced file(s) only; anything loaded by scripts may be missing"
fi
pack "$@"

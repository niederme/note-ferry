#!/bin/bash
# Keep Spotlight's Applications results down to the installed copy of Note Ferry.
#
# Every build, verify copy and try-out that macOS sees gets registered with
# LaunchServices, and Spotlight lists each one as an app. This unregisters every
# Note Ferry bundle except the installed one. It deletes nothing: a bundle that
# is opened again simply registers itself again.
#
# Usage: scripts/forget-other-copies.sh [path of the copy to keep ...]
# With no argument it keeps /Applications/Note Ferry.app and
# ~/Applications/Note Ferry.app.
set -euo pipefail

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if [[ $# -gt 0 ]]; then
    KEEP=("$@")
else
    KEEP=("/Applications/Note Ferry.app" "$HOME/Applications/Note Ferry.app")
fi

is_kept() {
    local candidate="$1" kept
    for kept in "${KEEP[@]}"; do
        [[ "$candidate" == "$kept" || "$candidate" == "$kept"/* ]] && return 0
    done
    return 1
}

count=0
while IFS= read -r path; do
    is_kept "$path" && continue
    "$LSREGISTER" -u "$path" 2>/dev/null || true
    count=$((count + 1))
done < <(
    "$LSREGISTER" -dump 2>/dev/null \
        | grep -E '^path:' \
        | sed -E 's/^path: +//; s/ \(0x[0-9a-f]+\)$//' \
        | grep -E '\.app$' \
        | grep -iE 'Note Ferry|Summary Notes|/note-ferry[^/]*/' \
        | sort -u
)

for kept in "${KEEP[@]}"; do
    [[ -d "$kept" ]] && "$LSREGISTER" -f "$kept"
done

printf 'Unregistered %d other Note Ferry build(s) from LaunchServices.\n' "$count"

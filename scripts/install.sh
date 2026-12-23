#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build.sh
DEST="$HOME/Applications/Note Ferry.app"
mkdir -p "$HOME/Applications"
if [[ -e "$DEST" ]]; then
    # One previous copy, in a hidden folder so Spotlight does not list it as an app.
    BACKUP="$HOME/Applications/.Note Ferry previous"
    rm -rf "$BACKUP"
    mkdir -p "$BACKUP"
    mv "$DEST" "$BACKUP/"
fi
ditto "build/Note Ferry.app" "$DEST"
./scripts/forget-other-copies.sh "$DEST" "/Applications/Note Ferry.app"
printf 'Installed %s\nOpen Note Ferry from Spotlight or Raycast, paste your text, and choose Format only or Summarize & format with your preferred provider.\n' "$DEST"

#!/bin/bash
# Live Markdown editor checks (S15): editing behaviour, IME, undo, keyboard commands, VoiceOver and
# timing on a ~400 KB note. A transparent, click-through window is on screen for a minute or more,
# so don't type into other apps meanwhile. Writes .build/editor/screenshot.png and checks-output.txt.
#   NF_EDITOR_TIMING=strict  also fail on typing over 16 ms (p95) or scrolling under 60 fps
#   NF_EDITOR_DEBUG=1        per-key and per-frame breakdowns
set -eo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/editor .build/module-cache
cp Tests/EditorTests.swift .build/editor/main.swift
xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" -framework AppKit \
  Sources/LiveMarkdown.swift Tests/EditorSample.swift .build/editor/main.swift -o .build/editor/checks
.build/editor/checks "$PWD/.build/editor" 2>&1 | tee .build/editor/checks-output.txt

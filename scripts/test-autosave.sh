#!/bin/bash
# Force-quit tests for autosave. A child process types into a library note and is killed with
# SIGKILL; the test then checks how much typing was lost. CONTINUOUS_SECONDS sets the length of
# the continuous-typing run (default 60, as the 3.0 plan asks).
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache .build/autosave-crash
cp Tests/AutosaveCrashTests.swift .build/autosave-crash/main.swift
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" -framework AppKit Sources/Core.swift Sources/Interview.swift Sources/CodexDiscovery.swift Sources/MarkdownFormatter.swift Sources/LibraryModel.swift Sources/LibraryStore.swift Sources/Autosave.swift Sources/LocalSummarizer.swift Sources/ProviderSettings.swift Sources/ClaudeRunner.swift Sources/OpenAIRunner.swift Sources/MeetingSources.swift .build/autosave-crash/main.swift -o .build/autosave-crash-tests
./.build/autosave-crash-tests

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" -framework AppKit Sources/Interview.swift Sources/Core.swift Sources/CodexDiscovery.swift Sources/MarkdownFormatter.swift Sources/SummaryMarkdown.swift Sources/NoteCopy.swift Sources/LibraryModel.swift Sources/LibraryStore.swift Sources/Autosave.swift Sources/HistorySettings.swift Sources/LocalSummarizer.swift Sources/ProviderSettings.swift Sources/ClaudeRunner.swift Sources/OpenAIRunner.swift Sources/MeetingSources.swift Sources/Automation.swift Sources/AutomationMCP.swift Sources/AutomationWire.swift Sources/AutomationServer.swift Tests/AutomationTests.swift Tests/InterviewTests.swift Tests/LibraryTests.swift Tests/MeetingImportTests.swift Tests/CoreTests.swift Tests/CodexDiscoveryTests.swift -o .build/core-tests
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" Sources/AutomationWire.swift Helper/main.swift -o .build/note-ferry-mcp-test
./.build/core-tests

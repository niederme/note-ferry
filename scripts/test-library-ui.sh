#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/fetch-sparkle.sh
mkdir -p .build/library-ui .build/module-cache
python3 - <<'PY'
from pathlib import Path
source = Path('Sources/main.swift').read_text().split('let app = NSApplication.shared\n')[0]
source = source.replace('SPUStandardUpdaterController(startingUpdater: true', 'SPUStandardUpdaterController(startingUpdater: false')
Path('.build/library-ui/main.swift').write_text(source + Path('Tests/LibraryUITests.swift').read_text())
PY
APP="$PWD/.build/library-ui/LibraryChecks.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>me.nieder.note-ferry.library-checks</string><key>CFBundleExecutable</key><string>LibraryChecks</string><key>CFBundleName</key><string>Note Ferry Library Checks</string></dict></plist>
PLIST
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" -framework AppKit -F .build/sparkle/2.10.0 -framework Sparkle -Xlinker -rpath -Xlinker "$PWD/.build/sparkle/2.10.0" Sources/Interview.swift Sources/Core.swift Sources/CodexDiscovery.swift Sources/MarkdownFormatter.swift Sources/SummaryMarkdown.swift Sources/NoteCopy.swift Sources/LibraryModel.swift Sources/LibraryStore.swift Sources/Autosave.swift Sources/LocalSummarizer.swift Sources/ProviderSettings.swift Sources/HistorySettings.swift Sources/HistoryChoiceWindow.swift Sources/LibraryWindow.swift Sources/LibraryToolbar.swift Sources/ContextPane.swift Sources/AppLibrary.swift Sources/AppNoteStates.swift Sources/AppSummaryRuns.swift Sources/AppSummaryEditor.swift Sources/LiveMarkdown.swift Sources/SettingsWindow.swift Sources/Automation.swift Sources/AutomationMCP.swift Sources/AutomationWire.swift Sources/AutomationServer.swift Sources/AppAutomation.swift Sources/AppMeetingImports.swift Sources/AutomationWindow.swift Sources/ClaudeRunner.swift Sources/OpenAIRunner.swift Sources/MeetingSources.swift Sources/ChoiceCards.swift Sources/InterviewWindow.swift .build/library-ui/main.swift -o "$APP/Contents/MacOS/LibraryChecks"
"$APP/Contents/MacOS/LibraryChecks"

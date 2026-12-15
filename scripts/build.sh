#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${BUILD_APP_PATH:-$PWD/build/Note Ferry.app}"
case "$APP" in
    /*.app) ;;
    *) printf 'BUILD_APP_PATH must be an absolute path ending in .app\n' >&2; exit 1 ;;
esac
./scripts/fetch-sparkle.sh
SPARKLE_ROOT="$PWD/.build/sparkle/2.10.0"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" .build/module-cache
read -r -a architectures <<< "${BUILD_ARCHS:-$(uname -m)}"
binaries=()
for architecture in "${architectures[@]}"; do
    case "$architecture" in arm64|x86_64) ;; *) printf 'Unsupported architecture: %s\n' "$architecture" >&2; exit 1 ;; esac
    binary="$PWD/.build/NoteFerry-$architecture"
    xcrun swiftc -swift-version 5 -O -target "$architecture-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" -framework AppKit -F "$SPARKLE_ROOT" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks Sources/Interview.swift Sources/Core.swift Sources/CodexDiscovery.swift Sources/MarkdownFormatter.swift Sources/SummaryMarkdown.swift Sources/NoteCopy.swift Sources/LibraryModel.swift Sources/LibraryStore.swift Sources/Autosave.swift Sources/LocalSummarizer.swift Sources/ProviderSettings.swift Sources/HistorySettings.swift Sources/HistoryChoiceWindow.swift Sources/LibraryWindow.swift Sources/LibraryToolbar.swift Sources/ContextPane.swift Sources/AppLibrary.swift Sources/AppNoteStates.swift Sources/AppSummaryRuns.swift Sources/AppSummaryEditor.swift Sources/LiveMarkdown.swift Sources/SettingsWindow.swift Sources/Automation.swift Sources/AutomationMCP.swift Sources/AutomationWire.swift Sources/AutomationServer.swift Sources/AppAutomation.swift Sources/AppMeetingImports.swift Sources/AutomationWindow.swift Sources/ClaudeRunner.swift Sources/OpenAIRunner.swift Sources/MeetingSources.swift Sources/ChoiceCards.swift Sources/InterviewWindow.swift Sources/main.swift -o "$binary"
    binaries+=("$binary")
done
xcrun lipo -create "${binaries[@]}" -output "$APP/Contents/MacOS/Note Ferry"
# The MCP helper agents launch (S33). It only forwards to the running app.
helpers=()
for architecture in "${architectures[@]}"; do
    helper="$PWD/.build/note-ferry-mcp-$architecture"
    xcrun swiftc -swift-version 5 -O -target "$architecture-apple-macos14.0" -module-cache-path "$PWD/.build/module-cache" Sources/AutomationWire.swift Helper/main.swift -o "$helper"
    helpers+=("$helper")
done
mkdir -p "$APP/Contents/Helpers"
xcrun lipo -create "${helpers[@]}" -output "$APP/Contents/Helpers/note-ferry-mcp"
cp Resources/SummaryPrompt.txt Resources/Summary.schema.json Resources/Interview.schema.json "$APP/Contents/Resources/"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp Resources/Sparkle.LICENSE "$APP/Contents/Resources/Sparkle.LICENSE"
ditto "$SPARKLE_ROOT/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
xcrun swift -module-cache-path "$PWD/.build/module-cache" scripts/Icon.swift "$PWD/.build/AppIcon.iconset"
iconutil -c icns .build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp Resources/Info.plist "$APP/Contents/Info.plist"
SIGNING_IDENTITY="${SIGNING_IDENTITY:--}"
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    /usr/libexec/PlistBuddy -c 'Add :NFDevelopmentBuild bool true' "$APP/Contents/Info.plist"
fi
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
SIGN_ARGS=(--force --sign "$SIGNING_IDENTITY")
# Hardened runtime requires a common Developer ID team for the app and Sparkle.
# Local ad-hoc builds have no team ID, so leave it off; releases still need it.
if [[ "$SIGNING_IDENTITY" != "-" ]]; then SIGN_ARGS+=(--options runtime --timestamp); fi
codesign "${SIGN_ARGS[@]}" "$FRAMEWORK/Versions/B/XPCServices/Installer.xpc"
codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements "$FRAMEWORK/Versions/B/XPCServices/Downloader.xpc"
codesign "${SIGN_ARGS[@]}" "$FRAMEWORK/Versions/B/Autoupdate"
codesign "${SIGN_ARGS[@]}" "$FRAMEWORK/Versions/B/Updater.app"
codesign "${SIGN_ARGS[@]}" "$FRAMEWORK"
codesign "${SIGN_ARGS[@]}" --identifier me.nieder.note-ferry.mcp "$APP/Contents/Helpers/note-ferry-mcp"
codesign "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"
printf 'Built %s\n' "$APP"

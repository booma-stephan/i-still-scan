#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build"
export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"
app="$build_dir/Scan Desk.app"
configuration=release
if [[ "${1:-}" == --debug && $# == 1 ]]; then
    configuration=debug
    app="$build_dir/Scan Desk Debug.app"
elif (( $# > 0 )); then
    printf 'Usage: %s [--debug]\n' "$0" >&2
    exit 2
fi
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$app/Contents/MacOS"
swift build -c "$configuration"
products="$(swift build -c "$configuration" --show-bin-path)"
install -m 755 "$products/ScanDesk" "$app/Contents/MacOS/ScanDesk"
install -m 755 "$products/scandesk-mcp" "$app/Contents/MacOS/scandesk-mcp"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
if [[ "$configuration" == debug ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.scandesk.app.debug' \
        -c 'Set :CFBundleDisplayName Scan Desk Debug' -c 'Set :CFBundleName Scan Desk Debug' \
        "$app/Contents/Info.plist"
fi
codesign --force --sign - "$app/Contents/MacOS/scandesk-mcp"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
printf '\n%s\n' "$app"

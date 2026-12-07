#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
build_dir="$PWD/.build"
export CLANG_MODULE_CACHE_PATH="$build_dir/module-cache"
app="${SCAN_DESK_APP_OUTPUT:-$build_dir/I Still Scan.app}"
configuration=release
bundle_indra=false
create_disk_image=false
if [[ "${1:-}" == --debug && $# == 1 ]]; then
    configuration=debug
    app="$build_dir/I Still Scan Debug.app"
elif [[ $# == 1 && ( "$1" == --bundled-indra || "$1" == --bundled-indra-app ) ]]; then
    bundle_indra=true
    if [[ "$(uname -m)" != arm64 ]]; then
        printf 'The bundled Indra build requires Apple silicon.\n' >&2
        exit 1
    fi
    if [[ "$1" == --bundled-indra || -z "${SCAN_DESK_APP_OUTPUT:-}" ]]; then
        mkdir -p "$build_dir"
        release_dir="$(mktemp -d "$build_dir/indra-release.XXXXXX")"
        app="$release_dir/disk-image/I Still Scan.app"
    elif [[ -e "$app" || -L "$app" ]]; then
        printf 'Bundled app output already exists: %s\n' "$app" >&2
        exit 1
    fi
    if [[ "$1" == --bundled-indra ]]; then create_disk_image=true; fi
elif (( $# > 0 )); then
    printf 'Usage: %s [--debug | --bundled-indra | --bundled-indra-app]\n' "$0" >&2
    exit 2
fi
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$app/Contents/MacOS" "$app/Contents/Resources"
xcrun swift build -c "$configuration" --disable-sandbox --only-use-versions-from-resolved-file
products="$(xcrun swift build -c "$configuration" --disable-sandbox --only-use-versions-from-resolved-file --show-bin-path)"
install -m 755 "$products/ScanDesk" "$app/Contents/MacOS/ScanDesk"
install -m 755 "$products/scandesk-mcp" "$app/Contents/MacOS/scandesk-mcp"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
install -m 644 Packaging/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
if [[ "$configuration" == debug ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.scandesk.app.debug' \
        -c 'Set :CFBundleDisplayName I Still Scan Debug' -c 'Set :CFBundleName I Still Scan Debug' \
        "$app/Contents/Info.plist"
fi
signing_flags=(--force --options runtime --sign -)
if $bundle_indra; then
    # Ad-hoc Python extensions have no Team ID for Hardened Runtime library validation.
    helper_signing_flags=(--force --sign -)
    if [[ -n "${MACOS_SIGNING_IDENTITY:-}" ]]; then
        signing_flags=(--force --sign "$MACOS_SIGNING_IDENTITY" --timestamp --options runtime)
        helper_signing_flags=("${signing_flags[@]}")
    fi
    if [[ ! -x "$build_dir/indra/bin/python" ]]; then
        ./scripts/setup-ocr.sh
    fi
    HF_HOME="$build_dir/indra-models" HF_HUB_OFFLINE=1 INDRA_OCR_MODEL_DIR= \
        "$build_dir/indra/bin/python" scripts/bundle-indra.py "$app" "${helper_signing_flags[@]}"
fi
codesign "${signing_flags[@]}" "$app/Contents/MacOS/scandesk-mcp"
codesign "${signing_flags[@]}" "$app"
codesign --verify --deep --strict "$app"
printf '\n%s\n' "$app"
if $create_disk_image; then
    ln -s /Applications "$release_dir/disk-image/Applications"
    dmg="$release_dir/I-Still-Scan.dmg"
    hdiutil create -quiet -volname "I Still Scan" -srcfolder "$release_dir/disk-image" -format UDZO "$dmg"
    if [[ -n "${MACOS_SIGNING_IDENTITY:-}" ]]; then
        codesign --sign "$MACOS_SIGNING_IDENTITY" --timestamp "$dmg"
    fi
    printf '%s\n' "$dmg"
fi

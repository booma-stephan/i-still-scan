#!/bin/bash
set -euo pipefail

usage() {
    printf 'Usage: %s [--preflight | --dmg]\n' "$0"
    printf 'With no argument, package the existing unbundled ZIP release.\n'
}

mode=zip
if (( $# > 1 )); then usage >&2; exit 2; fi
case "${1:-}" in
    '') ;;
    --preflight) mode=preflight ;;
    --dmg) mode=dmg ;;
    --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
esac

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

check_credentials() {
    local available result=0
    if [[ "${DEVELOPER_ID_APPLICATION:-}" != "Developer ID Application: "* ]]; then
        printf 'Set DEVELOPER_ID_APPLICATION to the full Developer ID Application identity name.\n' >&2
        result=1
    elif ! available="$(security find-identity -v -p codesigning)" || [[ "$available" != *"\"$DEVELOPER_ID_APPLICATION\""* ]]; then
        printf 'The configured Developer ID Application identity is unavailable in this Mac’s keychain.\n' >&2
        result=1
    fi
    if [[ -z "${NOTARY_PROFILE:-}" ]]; then
        printf 'Set NOTARY_PROFILE to an authenticated notarytool keychain profile.\n' >&2
        result=1
    elif ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" --output-format json --no-progress >/dev/null; then
        printf 'Could not validate the configured notarytool profile.\n' >&2
        result=1
    fi
    return "$result"
}

if [[ "$mode" != zip ]]; then
    [[ "$(uname -m)" == arm64 ]] || fail 'The bundled Indra DMG requires Apple silicon.'
    [[ "${UNIVERSAL:-0}" != 1 ]] || fail 'The bundled Indra DMG supports arm64 only.'
fi
check_credentials
if [[ "$mode" == preflight ]]; then
    printf 'Developer ID and Apple notarization credentials are available. No package was built.\n'
    exit 0
fi

cd "$(dirname "$0")/.."
distribution="$PWD/.build/distribution"
mkdir -p "$distribution"
stage="$(mktemp -d "$distribution/.stage.XXXXXXXX")"
trap 'rm -rf -- "$stage"' EXIT

notarize() {
    local result="$stage/notary-result.json" status id submit_status=0
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait \
        --output-format json --no-progress > "$result" || submit_status=$?
    status="$(plutil -extract status raw -o - "$result" 2>/dev/null || true)"
    id="$(plutil -extract id raw -o - "$result" 2>/dev/null || true)"
    if [[ "$id" =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]]; then
        mkdir -p "$distribution/notary"
        install -m 644 "$result" "$distribution/notary/$id.json"
        if xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" "$stage/notary-log.json"; then
            install -m 644 "$stage/notary-log.json" "$distribution/notary/$id-log.json"
        fi
        printf 'Apple notarization submission: %s (%s)\n' "$id" "${status:-status unavailable}"
    fi
    [[ "$submit_status" == 0 && "$status" == Accepted ]] || fail 'Apple did not accept the notarization submission.'
}

if [[ "$mode" == dmg ]]; then
    disk_root="$stage/disk-image"
    app="$disk_root/I Still Scan.app"
    version="$(plutil -extract CFBundleShortVersionString raw -o - Packaging/Info.plist)"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail 'The app needs a numeric CFBundleShortVersionString.'
    name="I-Still-Scan-$version-arm64.dmg"
    dmg="$stage/$name"
    [[ ! -e "$distribution/$name" && ! -e "$distribution/$name.sha256" ]] || fail 'A DMG or checksum already exists for this version.'
    SCAN_DESK_APP_OUTPUT="$app" MACOS_SIGNING_IDENTITY="$DEVELOPER_ID_APPLICATION" ./scripts/build-app.sh --bundled-indra-app
    ln -s /Applications "$disk_root/Applications"
    hdiutil create -quiet -volname 'I Still Scan' -srcfolder "$disk_root" -format UDZO "$dmg"
    codesign --sign "$DEVELOPER_ID_APPLICATION" --timestamp "$dmg"
    codesign --verify --strict "$dmg"
    notarize "$dmg"
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
    spctl --assess --type open --context context:primary-signature "$dmg"
    (cd "$stage" && shasum -a 256 "$name" > "$name.sha256")
    ln "$dmg" "$distribution/$name"
    ln "$stage/$name.sha256" "$distribution/$name.sha256"
    printf '%s\n' "$distribution/$name" "$distribution/$name.sha256"
    exit 0
fi

export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
args=(-c release --only-use-versions-from-resolved-file)
if [[ "${UNIVERSAL:-0}" == 1 ]]; then args+=(--arch arm64 --arch x86_64); fi
xcrun swift build "${args[@]}"
products="$(xcrun swift build "${args[@]}" --show-bin-path)"
app="$stage/I Still Scan.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$products/ScanDesk" "$products/scandesk-mcp" "$app/Contents/MacOS/"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
install -m 644 Packaging/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
for target in "$app/Contents/MacOS/scandesk-mcp" "$app"; do
    codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$target"
done
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$stage/submission.zip"
notarize "$stage/submission.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute "$app"
ditto -c -k --keepParent "$app" "$stage/I Still Scan.zip"
mv "$stage/I Still Scan.zip" "$distribution/I Still Scan.zip"

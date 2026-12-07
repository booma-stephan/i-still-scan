#!/bin/bash
set -euo pipefail

if [[ $# != 2 || ! -d "$1/Contents" ]]; then
    printf 'Usage: %s <app-bundle> <output.dmg>\n' "$0" >&2
    exit 2
fi

if [[ -e "$2" || -L "$2" ]]; then
    printf 'The output disk image already exists: %s\n' "$2" >&2
    exit 1
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
export UV_CACHE_DIR="${UV_CACHE_DIR:-$root/.build/uv-cache}"
exec uv tool run --python 3.13 --no-build --from dmgbuild==1.6.7 dmgbuild \
    -s "$root/Packaging/dmg-settings.py" \
    -D "app=$1" -D "background=$root/Packaging/InstallerBackground.png" \
    'I Still Scan' "$2"

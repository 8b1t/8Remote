#!/usr/bin/env bash
# Local archives only. Never register a device, change a profile, upload, or notarize.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/ReleaseKit"
mkdir -p "$out/iOS" "$out/Mac" .build/ship/logs
export LC_ALL=C
project=EightRemote.xcodeproj
# A local checkout without a selected team can supply DEVELOPMENT_TEAM instead.
team="$(printenv DEVELOPMENT_TEAM || sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM = ([A-Z0-9]{10});$/\1/p' "$project/project.pbxproj" | sort -u)"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Select a single existing development team first." >&2; exit 1; }
common=(-project "$project" -configuration Release -disableAutomaticPackageResolution COMPILER_INDEX_STORE_ENABLE=NO)
case "$1" in
    ios)
        target="$out/iOS/8Remote.xcarchive"
        [[ ! -e "$target" ]] || { echo "Archive exists. Move it to a backup first."; exit 1; }
        xcodebuild -scheme EightRemoteViewer -destination 'generic/platform=iOS' -derivedDataPath .build/ship/iOS \
          -archivePath "$target" DEVELOPMENT_TEAM="$team" "${common[@]}" archive
        ;;
    mac)
        target="$out/Mac/8Remote.xcarchive"
        [[ ! -e "$target" ]] || { echo "Archive exists. Move it to a backup first."; exit 1; }
        identity=$(security find-identity -v -p codesigning | awk -v t="($team)" '/"Developer ID Application:/ && index($0, t) { print $2 }')
        [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || { echo "A unique matching Developer ID Application identity is required." >&2; exit 1; }
        # Rust panic locations can otherwise carry the absolute checkout path into
        # the distributed Mach-O. The encoded form preserves paths containing spaces.
        CARGO_ENCODED_RUSTFLAGS="--remap-path-prefix=$PWD=." \
          cargo build --locked --offline --release -p eightremote-core
        # The notices are checked against the crates this build bundled, the standard library's included.
        python3 scripts/make-mac-notices.py --check
        xcodebuild -scheme EightRemoteHost -destination 'generic/platform=macOS' -derivedDataPath .build/ship/Mac \
          -archivePath "$target" DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$identity" \
          ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp PRODUCT_NAME=8Remote PRODUCT_MODULE_NAME=EightRemoteHost \
          "${common[@]}" archive
        ;;
    *) echo "Usage: bash scripts/archive-apple.sh ios|mac" >&2; exit 2 ;;
esac

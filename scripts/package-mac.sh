#!/usr/bin/env bash
# Assemble, sign, then verify a local disk image. There is no upload or notarization here.
set -euo pipefail
cd "$(dirname "$0")/.."
mac="$PWD/ReleaseKit/Mac"
app="$mac/8Remote.xcarchive/Products/Applications/8Remote.app"
test -d "$app"
codesign --verify --strict --deep "$app"
if LC_ALL=C grep -aqF '/Users/' "$app/Contents/MacOS/8Remote"; then
    echo 'A local user path is embedded in the Mac executable. Rebuild with scripts/archive-apple.sh.' >&2
    exit 1
fi
details=$(codesign -dvvv "$app" 2>&1)
grep -q '^Identifier=com.eightremote.host$' <<< "$details"
grep -q '^Authority=Developer ID Application:' <<< "$details"
grep -q '^Timestamp=' <<< "$details"
grep -q 'flags=.*runtime' <<< "$details"
team=$(awk -F= '/^TeamIdentifier=/{print $2}' <<< "$details")
[[ "$team" =~ ^[A-Z0-9]{10}$ ]]
identity=$(security find-identity -v -p codesigning | awk -v t="($team)" '/"Developer ID Application:/ && index($0,t) { print $2 }')
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]
dest="$mac/8Remote-$version-arm64.dmg"
if [[ -e "$dest" ]]; then echo 'Keep the existing DMG as a backup before rebuilding.' >&2; exit 1; fi
work="$(mktemp -d "$mac/.packing.XXXXXXXX")"
mount="$work/inspect"
finish() {
    if [[ -d "$mount" ]] && mount | grep -qF " on $mount "; then
        hdiutil detach "$mount" -quiet || return
    fi
    rm -rf "$work"
}
trap finish EXIT
mkdir -p "$work/stage" "$mount"
ditto "$app" "$work/stage/8Remote.app"
ln -s /Applications "$work/stage/Applications"
cp release/Install.txt "$work/stage/Read Me.txt"
hdiutil create -quiet -fs HFS+ -volname '8Remote' -format UDZO -imagekey zlib-level=9 -srcfolder "$work/stage" "$work/candidate.dmg"
codesign --sign "$identity" --identifier com.eightremote.host.disk-image --timestamp "$work/candidate.dmg"
codesign --verify --strict --verbose "$work/candidate.dmg"
hdiutil verify -quiet "$work/candidate.dmg"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mount" "$work/candidate.dmg"
[[ "$(readlink "$mount/Applications")" == /Applications ]]
codesign --verify --strict --deep "$mount/8Remote.app"
cmp "$app/Contents/MacOS/8Remote" "$mount/8Remote.app/Contents/MacOS/8Remote"
cmp apple/MacHost/ThirdPartyNotices.txt "$mount/8Remote.app/Contents/Resources/ThirdPartyNotices.txt"
cmp release/Install.txt "$mount/Read Me.txt"
hdiutil detach -quiet "$mount"
mv "$work/candidate.dmg" "$dest"
(cd "$mac" && shasum -a 256 "$(basename "$dest")" > "$dest.sha256")
echo "Verified $(basename "$dest"). Notarization and stapling are still pending."

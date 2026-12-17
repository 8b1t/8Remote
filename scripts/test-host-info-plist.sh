#!/bin/bash
# The Mac Host's Info.plist explains screen recording. Xcode generates no NSScreenCaptureUsageDescription from an
# INFOPLIST_KEY_ setting, so the text lives in a partial Info.plist that the Host target merges in both
# configurations. A built product is checked with: plutil -p <app>/Contents/Info.plist
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { echo "FAIL $*" >&2; exit 1; }
plist=apple/MacHost-Info.plist
[ -f "$plist" ] || fail "$plist is missing"
plutil -lint "$plist" >/dev/null || fail "$plist is not a valid property list"
text=$(plutil -extract NSScreenCaptureUsageDescription raw "$plist" 2>/dev/null) || fail "$plist has no NSScreenCaptureUsageDescription"
[ ${#text} -ge 20 ] || fail "the screen capture text is too short"
python3 -I - <<'PY' || fail "the Host target's configurations do not both merge $plist"
import re, sys
s = open("EightRemote.xcodeproj/project.pbxproj").read()
blocks = re.findall(r"\t\t[0-9A-F]{24} /\* (Debug|Release) \*/ = \{\n\t\t\tisa = XCBuildConfiguration;\n(.*?)\n\t\t\};\n", s, re.S)
host = [(name, body) for name, body in blocks if "PRODUCT_BUNDLE_IDENTIFIER = com.eightremote.host;" in body]
ok = sorted(name for name, body in host if 'INFOPLIST_FILE = "apple/MacHost-Info.plist";' in body)
others = [name for name, body in blocks if "MacHost-Info.plist" in body and "com.eightremote.host;" not in body]
sys.exit(not (ok == ["Debug", "Release"] and not others and "INFOPLIST_KEY_NSScreenCaptureUsageDescription" not in s))
PY
grep -qE '^        INFOPLIST_FILE: apple/MacHost-Info.plist$' project.yml || fail "project.yml does not give the Host target $plist"
echo "PASS Host Info.plist: screen capture text merged into the Host target's Debug and Release configurations"

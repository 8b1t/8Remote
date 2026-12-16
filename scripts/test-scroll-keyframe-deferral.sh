#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/scroll-keyframe-deferral"
mkdir -p "$build_dir"
python3 - "$build_dir/Policy.swift" <<'PY'
from pathlib import Path
import sys
source=Path('apple/MacHost/HostVideoEncoder.swift').read_text()
start=source.index('    struct ScrollKeyframeDeferral {')
opening=source.index('{',start); depth=1; end=opening+1
while depth:
    depth += (source[end]=='{')-(source[end]=='}'); end+=1
Path(sys.argv[1]).write_text('import Foundation\nenum HostVideoEncoder {\n'+source[start:end]+'\n}\n')
PY
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Policy.swift" \
    apple/Tests/ScrollKeyframeDeferralProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

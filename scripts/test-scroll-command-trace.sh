#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/scroll-command-trace-check"
mkdir -p "$build_dir"
python3 - "$build_dir/Trace.swift" <<'PY'
from pathlib import Path
import sys
s=Path('apple/MacHost/HostSession.swift').read_text()
a=s.index('// BEGIN HostScrollCommandTraceBuffer');b=s.index('// END HostScrollCommandTraceBuffer',a)
c=s.index('private final class HostScrollCommandTrace {',b);opening=s.index('{',c);end=opening+1;depth=1
while depth:
    depth+=(s[end]=='{')-(s[end]=='}');end+=1
Path(sys.argv[1]).write_text('import Foundation\n'+s[a:b]+'\n'+s[c:end].replace('private final class','final class',1))
PY
xcrun swiftc -parse-as-library -swift-version 5 "$build_dir/Trace.swift" \
    apple/Tests/ScrollCommandTraceProbe.swift -o "$build_dir/probe"
"$build_dir/probe"

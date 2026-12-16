#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_dir="$PWD/.build/native-pipeline-policy"
mkdir -p "$build_dir"
python3 - "$build_dir/Policy.swift" <<'PY'
from pathlib import Path
import sys
capture=Path('apple/MacHost/HostCapture.swift').read_text()
encoder=Path('apple/MacHost/HostVideoEncoder.swift').read_text()
protocol=Path('apple/Shared/Protocol.swift').read_text()
def block(source, marker):
    start=source.index(marker); opening=source.index('{',start); depth=1; end=opening+1
    while depth:
        depth += (source[end]=='{')-(source[end]=='}'); end+=1
    return source[start:end]
parts=['import Foundation\nimport CoreMedia\n', 'enum RemoteError: Error { case invalid(String) }',
       block(capture,'enum HostStreamQuality:'),block(encoder,'enum HostFrameRate:'),
       block(protocol,'struct VideoCreditWindow {'),'enum HostCapture {']
for name in ['configuredEncoderDepth','configuredCreditWindow']:
    marker='    private static func '+name+'('
    parts.append(block(capture,marker).replace('private static func','static func'))
parts.append('}')
Path(sys.argv[1]).write_text('\n'.join(parts))
PY
for mode in release debug; do
    flags=(-parse-as-library -swift-version 5)
    if [[ "$mode" == debug ]]; then flags+=(-D DEBUG); fi
    xcrun swiftc "${flags[@]}" "$build_dir/Policy.swift" \
        apple/Tests/NativePipelinePolicyProbe.swift -o "$build_dir/$mode"
    "$build_dir/$mode"
done

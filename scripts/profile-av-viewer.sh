#!/bin/bash
# Profiles an already running Debug AV viewer launched with EIGHTREMOTE_AV_TRACE=1.
# The script does not launch, sign or install the viewer. Scaler results describe
# a hardware processing stage. They are not a measure of displayed FPS.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $# -lt 1 || $# -gt 2 || -z "${1:-}" ]]; then
    echo 'Usage: bash scripts/profile-av-viewer.sh <paired-device-UDID> [duration-seconds]' >&2
    exit 2
fi
duration="${2:-20}"
if [[ ! "$duration" =~ ^([5-9]|[1-5][0-9]|60)$ ]]; then
    echo 'Duration must be 5–60 seconds.' >&2
    exit 2
fi

mkdir -p .build/profiles
folder="$(mktemp -d "$PWD/.build/profiles/av-profile.XXXXXX")"
trace="$folder/viewer.trace"
xcrun xctrace record --template 'Metal System Trace' --instrument 'Points of Interest' \
    --device "$1" --all-processes --time-limit "${duration}s" --output "$trace"

export_table() {
    local predicate="$1" destination="$2" attempt result
    local pending="$destination.pending.xml"
    for attempt in 1 2 3; do
        if xcrun xctrace export --input "$trace" \
            --xpath "/trace-toc/run[@number=\"1\"]/data/table[$predicate]" --output "$pending"; then
            mv "$pending" "$destination"
            return 0
        else
            result=$?
        fi
        if [[ "$result" -ne 134 && "$result" -ne 139 ]] || [[ "$attempt" -eq 3 ]]; then
            return "$result"
        fi
        if [[ -e "$pending" ]]; then unlink "$pending"; fi
        sleep 1
    done
}

# Several tables can share an os-signpost-arg schema. Select the actual Points
# of Interest table instead of accepting whatever unrelated table Xcode picks.
export_table '@schema="os-signpost-arg" and @category="PointsOfInterest"' "$folder/poi-args.xml"
export_table '@schema="process-info"' "$folder/process-info.xml"
export_table '@schema="display-events-interval"' "$folder/scaler.xml"
export_table '@schema="display-surface-swap"' "$folder/swaps.xml"

viewer_pid="$(python3 - "$folder/process-info.xml" <<'PY'
from pathlib import Path
import runpy
import sys

analyzer = runpy.run_path('scripts/analyze-av-trace.py')
rows = analyzer['trace_rows'](Path(sys.argv[1]), 'process-info')
label = analyzer['label']
number = analyzer['number']
pids = set()
for row in rows:
    if label(row, 'process-name') != 'EightRemoteViewer':
        continue
    pid = number(row, 'pid')
    if pid is None or pid <= 0 or label(row, 'process') != f'EightRemoteViewer ({pid})':
        raise SystemExit('Unusable EightRemoteViewer process metadata')
    pids.add(pid)
if len(pids) != 1:
    raise SystemExit('Expected exactly one EightRemoteViewer process in this recording')
print(pids.pop())
PY
)"
summary="$folder/scaler-summary.json"
python3 scripts/analyze-av-trace.py --viewer-pid "$viewer_pid" \
    --signposts "$folder/poi-args.xml" --scaler "$folder/scaler.xml" --swaps "$folder/swaps.xml" \
    > "$summary.pending"
mv "$summary.pending" "$summary"
cat "$summary"
printf 'Report: %s\nScaler observations do not measure displayed FPS.\n' "$summary"

#!/bin/bash
# Uses the already signed/running viewer; does not sign, install or grant consent.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo 'Usage: bash scripts/profile-viewer.sh <paired-device-UDID> [duration-seconds]' >&2
  exit 2
fi
duration="${2:-20}"
if [[ ! "$duration" =~ ^([5-9]|[1-5][0-9]|60)$ ]]; then
  echo 'Duration must be 5–60 seconds.' >&2
  exit 2
fi
mkdir -p .build/profiles
run_dir="$(mktemp -d "$PWD/.build/profiles/viewer.XXXXXX")"
xcrun xctrace record --template 'Metal System Trace' --device "$1" \
  --attach EightRemoteViewer --time-limit "${duration}s" --output "$run_dir/viewer.trace"
python3 scripts/analyze-viewer-trace.py "$run_dir/viewer.trace"

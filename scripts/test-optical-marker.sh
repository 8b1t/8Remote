#!/usr/bin/env bash
# The fixture's camera marker must be the one scripts/analyze-glass-video.py reads:
# build the fixture, let it draw the marker into image files and decode them with the analyser.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/.build/optical-marker-test"
rm -rf "$work"
mkdir -p "$work" .build/module-cache
{
    cat apple/Tests/NativeMotionBenchmark.swift
    sed -n '/^\/\/ BEGIN ScrollResponseMarker$/,/^\/\/ END ScrollResponseMarker$/p' apple/Shared/Protocol.swift
} > "$work/main.swift"
xcrun swiftc -O -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    "$work/main.swift" -o "$work/motion-benchmark"

for sample in "0 0" "1 1" "37 5" "128 3" "255 15" "300 2" "1709 9"; do
    set -- $sample
    "$work/motion-benchmark" --write-optical-marker "$work/marker-$1-$2.png" "$1" "$2"
done
"$work/motion-benchmark" --print-optical-frame 1512 982 > "$work/frame.json"
# Values the marker cannot show are refused.
if "$work/motion-benchmark" --write-optical-marker "$work/bad.png" 0 16 2>/dev/null; then
    echo "FAIL label 16 was accepted" >&2
    exit 1
fi

python3 - "$work" <<'PY'
import json, pathlib, runpy, sys
import cv2
import numpy as np

work = pathlib.Path(sys.argv[1])
glass = runpy.run_path("scripts/analyze-glass-video.py")
for path in sorted(work.glob("marker-*.png")):
    step, label = (int(part) for part in path.stem.split("-")[1:])
    drawn = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
    expected = glass["cell_states"](step=step, label=label)
    # The fixture's drawing against the analyser's reference drawing, pixel for pixel.
    module = drawn.shape[1] / (glass["MARKER_COLUMNS"] + 2 * glass["MARKER_MARGIN"])
    assert module == int(module), f"{path.name}: module of {module} pixels is not whole"
    reference = glass["render_marker"](expected, int(module))
    assert drawn.shape == reference.shape, (path.name, drawn.shape, reference.shape)
    different = np.mean(np.abs(drawn.astype(int) - reference.astype(int)) > 64)
    assert different < 0.002, f"{path.name}: {different:.4f} of the pixels differ from the reference drawing"
    # And through the analyser's own detector, as a camera frame would go.
    frame = np.full((drawn.shape[0] + 120, drawn.shape[1] + 160), 60, np.uint8)
    frame[60:60 + drawn.shape[0], 80:80 + drawn.shape[1]] = drawn
    copies = glass["find_copies"](frame)
    assert len(copies) == 1, f"{path.name}: {len(copies)} copies found"
    levels = glass["normalise"](np.array([glass["read_cells"](frame, copies[0])]))[0]
    assert list((levels > 0.5).astype(int)) == expected, f"{path.name}: cells read {levels.round(2)}"
    print(f"PASS fixture marker step {step} label {label} matches the analyser")

frame = json.loads((work / "frame.json").read_text())
# On the 1512 x 982 point display the marker must stay right of the benchmark tiles (x 1051),
# below the header (y 42), clear of the response marker (x 151-756, y 157-314) and on screen.
margin = frame["module"] * glass["MARKER_MARGIN"]
assert frame["module"] == 57 and frame["width"] == 228 and frame["height"] == 456, frame
assert frame["x"] - margin >= 1051 + 20 and frame["x"] + frame["width"] + margin <= 1512, frame
assert frame["y"] - margin >= 42 + 20 and frame["y"] + frame["height"] + margin <= 982, frame
# On the iPad the Viewer's two control panels are centred and 720 points wide in a 1180 point
# window, so they end at x = 950. The video is either as wide as the window or, when its height
# is the limit (about 740 points), about 1139 points wide and centred.
left = frame["x"] - margin
assert left * 1180 / 1512 >= 950 + 8, frame
assert (1180 - 1139) / 2 + left * 1139 / 1512 >= 950 + 8, frame
print("PASS fixture marker placement is clear of the benchmark content and the Viewer panels")
PY

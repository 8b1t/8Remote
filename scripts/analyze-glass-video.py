#!/usr/bin/env python3
"""Measure the Mac-to-iPad image delay from a high-speed phone clip of both screens.

The guarded scroll fixture can draw an optical marker: four ArUco tags around a 4 x 4
block of large cells. Eight cells carry the scroll step as a Gray code, four carry a
static run label and four are fixed white/black references. The marker changes with
every scroll step on the Mac and, after the stream, on the iPad. This script finds both
copies in the clip, times every change and reports the delay between them.

The delays are light on the two panels as the camera saw it; no software clock enters them.
With --runs, the run list of scripts/run-glass-test.py, the script also ties the camera's clock
to the iPad's through the Metal runs' presented times and counts, for every AV frame, the
refreshes between the Viewer's displayed-buffer flag and the light. That count does depend on
the Viewer's records.

A verdict on the AV renderer is given only when that count and the glass-only comparison of
AV with Metal late latch are both decided, both inside the recorded rule's three cases, and
equal, each from at least 300 frames over eight seconds. Anything else is "Not decided".
The script has been checked on simulated panels and encoded clips only: no real clip exists yet.
"""

# Marker geometry in module units: 4 modules wide, 8 tall, origin top-left, y down.
MARKER_COLUMNS = 4
MARKER_ROWS = 8
# Each ArUco tag (DICT_4X4_50, ids 0-3) sits centred in a 2 x 2 module slot.
TAG_SLOTS = {0: (0, 0), 1: (2, 0), 2: (0, 6), 3: (2, 6)}
TAG_FRACTION = 0.8
CELL_NAMES = ("W0", "L0", "L1", "B0",
              "G0", "G1", "G2", "G3",
              "G4", "G5", "G6", "G7",
              "B1", "L2", "L3", "W1")
CELL_FIRST_ROW = 2
STEP_MODULUS = 256
LABEL_COUNT = 16


def gray_encode(step):
    value = step % STEP_MODULUS
    return value ^ (value >> 1)


def gray_decode(code):
    value = 0
    while code:
        value ^= code
        code >>= 1
    return value % STEP_MODULUS


def cell_states(step, label):
    """Return the 16 cell values (1 = white) in CELL_NAMES order."""
    if step < 0 or not 0 <= label < LABEL_COUNT:
        raise ValueError("The optical marker shows steps from 0 and labels from 0 to 15")
    code = gray_encode(step)
    states = []
    for name in CELL_NAMES:
        if name[0] == "W":
            states.append(1)
        elif name[0] == "B":
            states.append(0)
        elif name[0] == "G":
            states.append(code >> int(name[1]) & 1)
        else:
            states.append(label >> int(name[1]) & 1)
    return states


# ---------------------------------------------------------------------------------------
# Timing analysis on per-frame cell brightness (no image handling below this line).

import math

import numpy as np

WHITE_CELLS = [index for index, name in enumerate(CELL_NAMES) if name[0] == "W"]
BLACK_CELLS = [index for index, name in enumerate(CELL_NAMES) if name[0] == "B"]
GRAY_CELLS = [CELL_NAMES.index(f"G{bit}") for bit in range(8)]
LABEL_CELLS = [CELL_NAMES.index(f"L{bit}") for bit in range(4)]
REFRESH_60_MS = 1000.0 / 60.0
# White minus black reference, in 8-bit luma units, below which a frame is not read.
MINIMUM_CONTRAST = 20.0
# Largest allowed gap between the two references of one colour, as a share of the contrast.
REFERENCE_AGREEMENT = 0.35
# Hysteresis around the half level, so noise near the threshold cannot fake a change.
# Undoing the panel response amplifies noise, so the corrected signal gets a wider band.
PLAIN_BAND = (0.42, 0.58)
CORRECTED_BAND = (0.35, 0.65)
# Largest share of a change a panel may still owe after one camera frame (about 40 ms at 240 fps).
MAXIMUM_RETENTION = 0.9
# A scroll step can only move forward; a larger forward jump than this is a new run or a misread.
MAXIMUM_STEP_JUMP = 100
EXPECTED_SCROLL_HZ = (57.0, 60.0)
# An interval of this many milliseconds or more between two of the Mac's steps is a pause of the
# input. The 524 ms link outage holds input back for at most about 125 ms, which stays below it.
PAUSE_MS = 200.0
# After a pause, intervals that carry more steps than the cadence allows, with this much room for
# jitter, are the rest of a burst that caught up with held input; they are left out with the pause.
CATCH_UP_SLACK = 1.5


def normalise(raw):
    """Scale raw cell means so the black references read 0 and the white references read 1."""
    raw = np.asarray(raw, dtype=float)
    white = raw[:, WHITE_CELLS].mean(axis=1)
    black = raw[:, BLACK_CELLS].mean(axis=1)
    contrast = white - black
    usable = np.isfinite(contrast) & (contrast >= MINIMUM_CONTRAST)
    # The two white references must agree, and the two black ones: otherwise something covers the marker.
    with np.errstate(invalid="ignore"):
        for pair in (WHITE_CELLS, BLACK_CELLS):
            usable &= np.abs(raw[:, pair[0]] - raw[:, pair[1]]) <= REFERENCE_AGREEMENT * contrast
    levels = np.full(raw.shape, np.nan)
    levels[usable] = (raw[usable] - black[usable, None]) / contrast[usable, None]
    return levels


def cell_crossings(times_ms, level, gap_limit_ms, band=PLAIN_BAND):
    """Half-level crossings of one cell.

    Returns (crossings, states). Each crossing is (time_ms, direction, timed). A change that
    happened while the cell could not be read is reported with timed False at the first
    readable frame after it. States hold 0, 1 or -1 (unknown) per frame.
    """
    low, high = band
    states = np.full(len(level), -1, dtype=int)
    crossings = []
    state = -1
    before_gap = -1
    readable = []
    for index, value in enumerate(level):
        if value != value:
            continue
        if readable and times_ms[index] - times_ms[readable[-1]] > gap_limit_ms and state != -1:
            before_gap, state = state, -1
        if state == -1:
            if value <= low or value >= high:
                state = 1 if value >= high else 0
                if before_gap != -1 and state != before_gap:
                    crossings.append((float(times_ms[index]), 1 if state else -1, False))
                before_gap = -1
        elif (state == 0 and value >= high) or (state == 1 and value <= low):
            direction = 1 if state == 0 else -1
            later = index
            for earlier in reversed(readable):
                if (level[earlier] < 0.5) == (direction > 0):
                    span = level[later] - level[earlier]
                    fraction = (0.5 - level[earlier]) / span if span else 0.5
                    when = times_ms[earlier] + fraction * (times_ms[later] - times_ms[earlier])
                    break
                later = earlier
            else:
                when = times_ms[index]
            crossings.append((float(when), direction, True))
            state = 1 - state
        states[index] = state
        readable.append(index)
    return crossings, states


def estimate_response(times_ms, levels):
    """Time constants (ms) of the panel's rise and fall, read from how its cells settle.

    After a change a cell approaches its new level by a fixed share per camera frame. That
    share is taken from frame pairs in the middle of a change. 0 means it could not be read
    (too fast for the camera, or too few changes) and no correction is applied.
    """
    gaps = np.diff(times_ms)
    frame_ms = float(np.median(gaps))
    regular = np.abs(gaps / frame_ms - 1) < 0.2
    kept = {"rise_ms": [], "fall_ms": []}
    with np.errstate(invalid="ignore", divide="ignore"):
        for cell in GRAY_CELLS:
            now, then = levels[:-1, cell], levels[1:, cell]
            rising = regular & (now >= 0.5) & (then <= 0.9) & (then - now > 0.02)
            falling = regular & (now <= 0.5) & (then >= 0.1) & (now - then > 0.02)
            kept["rise_ms"].append((1 - then[rising]) / (1 - now[rising]))
            kept["fall_ms"].append(then[falling] / now[falling])
    response = {}
    for name, ratios in kept.items():
        ratios = np.concatenate(ratios)
        if len(ratios) < 12:
            response[name] = 0.0
        else:
            share = float(np.clip(np.median(ratios), 1e-6, MAXIMUM_RETENTION))
            response[name] = -frame_ms / math.log(share)
    return response


def sharpen(times_ms, levels, response):
    """Undo a first-order panel response: each cell then reads as the state the panel was driven to.

    Sample n of the result describes the interval between frames n and n + 1, so the
    returned times are the interval mid-points.
    """
    gaps = np.diff(times_ms)
    shaped = np.full(levels.shape, np.nan)
    with np.errstate(invalid="ignore"):
        for cell in GRAY_CELLS:
            now, then = levels[:-1, cell], levels[1:, cell]
            constant = np.where(then > now, response["rise_ms"], response["fall_ms"])
            share = np.where(constant > 0, np.exp(-gaps / np.where(constant > 0, constant, 1.0)), 0.0)
            shaped[:-1, cell] = (then - share * now) / (1 - share)
    middle = np.asarray(times_ms, dtype=float).copy()
    middle[:-1] += gaps / 2
    return middle, shaped


def _group(crossings, window_ms):
    groups = []
    for crossing in crossings:
        if groups and crossing[0] - groups[-1][0][0] <= window_ms:
            groups[-1].append(crossing)
        else:
            groups.append([crossing])
    return groups


def display_events(times_ms, levels, window_ms, calibrate, band=PLAIN_BAND):
    """Turn cell crossings into display updates: a list of chains of (time_ms, step, timed).

    One update of a panel can flip several Gray cells; crossings closer than window_ms
    are one update. With calibrate, the steady offset of each cell and direction inside
    an update (scan-out position, rise against fall) is measured and removed first.
    A chain ends where the step would move backwards or jump too far.
    """
    frame_ms = float(np.median(np.diff(times_ms)))
    gap_limit = 3.2 * frame_ms
    crossings = []
    states = []
    for bit, cell in enumerate(GRAY_CELLS):
        found, cell_states_ = cell_crossings(times_ms, levels[:, cell], gap_limit, band)
        states.append(cell_states_)
        crossings.extend((when, bit, direction, timed) for when, direction, timed in found)
    crossings.sort()
    states = np.array(states)
    known = np.flatnonzero((states >= 0).all(axis=0))
    if not len(known):
        return []
    first = known[0]
    word = sum(int(states[bit, first]) << bit for bit in range(8))
    crossings = [crossing for crossing in crossings if crossing[0] > times_ms[first]]

    if calibrate:
        for _ in range(2):
            residuals = {}
            for group in _group(crossings, window_ms):
                timed = [crossing for crossing in group if crossing[3]]
                if len(timed) < 2:
                    continue
                centre = sum(crossing[0] for crossing in timed) / len(timed)
                for when, bit, direction, _ in timed:
                    residuals.setdefault((bit, direction), []).append(when - centre)
            offsets = {key: float(np.median(values)) for key, values in residuals.items() if len(values) >= 3}
            crossings = sorted((when - offsets.get((bit, direction), 0.0), bit, direction, timed)
                               for when, bit, direction, timed in crossings)

    chains = [[(float(times_ms[first]), gray_decode(word), False)]]
    for group in _group(crossings, window_ms):
        for _, bit, direction, _ in group:
            word = word | 1 << bit if direction > 0 else word & ~(1 << bit)
        timed = all(crossing[3] for crossing in group)
        when = sum(crossing[0] for crossing in group) / len(group)
        previous = chains[-1][-1][1]
        advance = (gray_decode(word) - previous) % STEP_MODULUS
        if advance == 0:
            continue
        if advance > MAXIMUM_STEP_JUMP:
            chains.append([(when, gray_decode(word), False)])
        else:
            chains[-1].append((when, previous + advance, timed))
    return chains


def _first_times(chain):
    """Time at which the panel first showed each step it covered (skipped steps share a time)."""
    first = {}
    for (_, before, _), (when, after, timed) in zip(chain, chain[1:]):
        if timed:
            for step in range(before + 1, after + 1):
                first[step] = when
    return first


def pair_delays(mac_chain, ipad_chain):
    """Delay of every iPad update against the moment the Mac first showed that step."""
    shown = _first_times(mac_chain)
    if not shown or len(ipad_chain) < 2:
        return dict(steps=np.array([], int), times_ms=np.array([]), delays_ms=np.array([]),
                    position_steps=np.array([], int), position_delays_ms=np.array([]),
                    ipad_steps=np.array([], int), ipad_times_ms=np.array([]), ipad_turns=0)
    # Both counts are modulo 256, each from the first value its own chain saw: move the iPad
    # count by whole turns so that it trails the Mac. They are compared at the first iPad update
    # that the Mac chain also covers; before that the Mac's count says nothing about the iPad's.
    mac_times = np.array([when for when, _, _ in mac_chain])
    mac_steps = np.array([step for _, step, _ in mac_chain])
    covered = next((entry for entry in ipad_chain[1:] if entry[0] >= mac_times[0]), ipad_chain[-1])
    at_start = mac_steps[max(0, int(np.searchsorted(mac_times, covered[0], side="right")) - 1)]
    turns = math.floor((at_start - covered[1]) / STEP_MODULUS) * STEP_MODULUS
    steps, times, delays = [], [], []
    ipad_steps, ipad_times = [], []
    for when, step, timed in ipad_chain[1:]:
        step += turns
        if not timed:
            continue
        ipad_steps.append(step)
        ipad_times.append(when)
        if step in shown:
            steps.append(step)
            times.append(when)
            delays.append(when - shown[step])
    position_steps, position_delays = [], []
    for step in sorted(shown):
        later = int(np.searchsorted(ipad_steps, step, side="left"))
        if later < len(ipad_steps):
            position_steps.append(step)
            position_delays.append(ipad_times[later] - shown[step])
    return dict(steps=np.array(steps, int), times_ms=np.array(times), delays_ms=np.array(delays),
                position_steps=np.array(position_steps, int), position_delays_ms=np.array(position_delays),
                ipad_steps=np.array(ipad_steps, int), ipad_times_ms=np.array(ipad_times), ipad_turns=turns)


def plausible_pairing(delays_ms):
    """False when most delays are impossible for a stream (negative, or seconds long): the two
    step counts were then matched a whole turn of 256 steps apart."""
    delays = np.asarray(delays_ms, dtype=float)
    return not len(delays) or float(np.mean((delays > 0) & (delays < 2000))) >= 0.8


def _label(levels):
    readable = levels[np.isfinite(levels[:, LABEL_CELLS]).all(axis=1)]
    if not len(readable):
        return None
    bits = np.median(readable[:, LABEL_CELLS], axis=0) > 0.5
    return int(sum(int(bit) << index for index, bit in enumerate(bits)))


def _longest(chains):
    return max(chains, key=len) if chains else []


def _timeline(times_ms, levels, window_ms, calibrate, corrected):
    """The longest unbroken run of display updates of one copy, and the response removed from it."""
    if not corrected:
        return _longest(display_events(times_ms, levels, window_ms, calibrate)), None
    response = estimate_response(times_ms, levels)
    middle, shaped = sharpen(times_ms, levels, response)
    return _longest(display_events(middle, shaped, window_ms, calibrate, CORRECTED_BAND)), response


# One panel update can flip several cells a few milliseconds apart (scan-out position).
IPAD_WINDOW_MS = REFRESH_60_MS * 0.55
# The Mac changes one cell per step and may refresh every 8.3 ms: keep its updates apart.
MAC_WINDOW_MS = 4.5


# Fewer Mac updates than this in one stretch of footage is a still marker, not a run.
MINIMUM_RUN_UPDATES = 20
# Dropouts shorter than this do not end a run; a readable stretch shorter than the minimum is ignored.
BRIDGED_DROPOUT_MS = 500.0
MINIMUM_STRETCH_MS = 2000.0


def _stretches(readable, times_ms):
    """Index ranges in which both copies can be read, ignoring short dropouts."""
    frames = np.flatnonzero(readable)
    if not len(frames):
        return []
    breaks = np.flatnonzero(np.diff(times_ms[frames]) > BRIDGED_DROPOUT_MS)
    starts = np.concatenate([frames[:1], frames[breaks + 1]])
    ends = np.concatenate([frames[breaks], frames[-1:]])
    return [(int(first), int(last) + 1) for first, last in zip(starts, ends)
            if times_ms[last] - times_ms[first] >= MINIMUM_STRETCH_MS]


def _analyze_stretch(times_ms, levels, names, scroll_hz):
    # The copy that changes first is the Mac.
    wide = {name: _timeline(times_ms, levels[name], IPAD_WINDOW_MS, True, True) for name in names}
    forward = pair_delays(wide[names[0]][0], wide[names[1]][0])
    backward = pair_delays(wide[names[1]][0], wide[names[0]][0])

    def plausible(result):
        return int(np.sum((result["delays_ms"] > 0) & (result["delays_ms"] < 2000)))

    mac, ipad = (names[0], names[1]) if plausible(forward) >= plausible(backward) else (names[1], names[0])
    mac_chain, mac_response = _timeline(times_ms, levels[mac], MAC_WINDOW_MS, False, True)
    ipad_chain, ipad_response = wide[ipad]
    if len(mac_chain) - 1 < MINIMUM_RUN_UPDATES:
        return None
    paired = pair_delays(mac_chain, ipad_chain)
    aligned = plausible_pairing(paired["delays_ms"])
    if not aligned:
        paired = pair_delays([], [])
    # Steps per second over the Mac's longest unbroken chain, counted two ways. The marker counts
    # every step (modulo 256), so the plain count is exact while no input is lost: neither jitter
    # nor input that the link held back and then delivered in a burst moves it. Lost input, a pause
    # that does not catch up (0.36-0.94 s on 23 Nov), lowers it. The second count is taken while the
    # input moves: it leaves out every interval of PAUSE_MS or more, the interval before it, and
    # after it the rest of a burst that caught up, each with its steps. A real clip has the larger
    # of the two at the cadence. A clip slowed down as a whole has both below it and compressed
    # timestamps have both above it; a part slowed by a few per cent of the chain, or so much that
    # all its intervals are pauses, can still pass. The mean interval between single steps is not
    # used: on a 120 Hz Mac panel jitter made it read low, and at half speed the one-refresh steps,
    # 8.3 ms apart, became 16.7 ms and read as 60.
    expected = (scroll_hz,) if scroll_hz else EXPECTED_SCROLL_HZ
    chain_ms = np.array([when for when, _, _ in mac_chain[1:]])
    chain_steps = np.array([step for _, step, _ in mac_chain[1:]])
    gaps, advances = np.diff(chain_ms), np.diff(chain_steps)
    elapsed = float(chain_ms[-1] - chain_ms[0]) / 1000.0
    counted = float(chain_steps[-1] - chain_steps[0]) / elapsed if elapsed > 0 else 0.0
    allowed = 1 + np.floor(gaps * max(expected) * CATCH_UP_SLACK / 1000.0)
    moving = np.ones(len(gaps), bool)
    catching_up = False
    for index, (gap, advance) in enumerate(zip(gaps, advances)):
        if gap >= PAUSE_MS:
            # The interval before a pause can hold fewer steps than its time: an outage hold whose
            # input the pause lost.
            moving[index], catching_up = False, True
            moving[max(0, index - 1)] = False
        elif catching_up and advance > allowed[index]:
            moving[index] = False
        else:
            catching_up = False
    moving_s = float(gaps[moving].sum()) / 1000.0
    while_moving = float(advances[moving].sum()) / moving_s if moving_s > 0 else 0.0
    larger = max(counted, while_moving)
    rate = larger if any(abs(larger / target - 1) < 0.04 for target in expected) else None
    if rate is None:
        raise ValueError(
            f"The Mac marker advances {counted:.1f} steps per second ({while_moving:.1f} while its input moves) "
            f"from {chain_ms[0] / 1000:.1f} to {chain_ms[-1] / 1000:.1f} s of the clip, not "
            f"{' or '.join(str(v) for v in expected)}: the clip's timestamps are not real time (a slow-motion export?)")
    halfway = pair_delays(_timeline(times_ms, levels[mac], MAC_WINDOW_MS, False, False)[0],
                          _timeline(times_ms, levels[ipad], IPAD_WINDOW_MS, True, False)[0])
    timed = [(when, step) for when, step, known in mac_chain[1:] if known]
    return dict(label=_label(levels[mac]), mac=mac, ipad=ipad, start_s=float(times_ms[0]) / 1000.0,
                end_s=float(times_ms[-1]) / 1000.0, scroll_hz=rate, mac_updates=len(mac_chain) - 1,
                ipad_updates=max(0, len(ipad_chain) - 1), panel=dict(mac=mac_response, ipad=ipad_response),
                halfway_delays_ms=halfway["delays_ms"],
                mac_steps=np.array([step for _, step in timed], int), mac_times_ms=np.array([when for when, _ in timed]),
                # Where each panel stood when the marker was last readable: a capture stall leaves the iPad behind.
                final_mac_step=int(mac_chain[-1][1]),
                final_ipad_step=int(ipad_chain[-1][1] + paired["ipad_turns"]) if ipad_chain and aligned else None,
                counts_aligned=aligned, **paired)


def analyze_series(times, raw_by_copy, scroll_hz=None):
    """Analyse per-frame cell means of the two marker copies seen in one clip.

    times: frame timestamps in seconds. raw_by_copy: {name: array(frames, 16)} with NaN where
    a copy was not found. Returns dict(segments=[...]), one segment per run in the clip;
    delays are in milliseconds.

    delays_ms runs from the moment the Mac panel started to change to the moment the iPad
    panel started to change (each panel's own response removed). halfway_delays_ms runs
    between the half-way points of the two changes, which is what an eye or a plain
    brightness threshold sees and depends on both panels' speed.
    """
    if len(raw_by_copy) != 2:
        raise ValueError("The clip must show exactly two copies of the marker: the Mac and the iPad")
    times_ms = np.asarray(times, dtype=float) * 1000.0
    names = list(raw_by_copy)
    levels = {name: normalise(raw_by_copy[name]) for name in names}
    watched = GRAY_CELLS + LABEL_CELLS
    readable = np.all([np.isfinite(levels[name][:, watched]).all(axis=1) for name in names], axis=0)
    segments = []
    for first, last in _stretches(readable, times_ms):
        part = {name: levels[name][first:last] for name in names}
        segment = _analyze_stretch(times_ms[first:last], part, names, scroll_hz)
        if segment is not None:
            segments.append(segment)
    return dict(segments=segments)


def _resampled_medians(values, times_ms, seed, draws=2000, block_ms=1000.0):
    """Medians of block-bootstrap resamples: neighbouring delays share the link's state, so whole
    seconds are drawn rather than single values."""
    generator = np.random.default_rng(seed)
    blocks = np.floor((times_ms - times_ms.min()) / block_ms).astype(int)
    groups = [values[blocks == block] for block in np.unique(blocks)]
    medians = np.empty(draws)
    for draw in range(draws):
        chosen = generator.integers(0, len(groups), len(groups))
        medians[draw] = np.median(np.concatenate([groups[index] for index in chosen]))
    return medians


def summarize(delays_ms, times_ms, seed=0):
    """Centre, spread and a 95 % interval for the median of one run's delays."""
    values = np.asarray(delays_ms, dtype=float)
    if not len(values):
        return dict(count=0)
    medians = _resampled_medians(values, np.asarray(times_ms, dtype=float), seed)
    low, p05, p25, median, p75, p95, high = np.percentile(values, [0, 5, 25, 50, 75, 95, 100])
    return dict(count=int(len(values)), median_ms=float(median), mean_ms=float(values.mean()),
                p05_ms=float(p05), p25_ms=float(p25), p75_ms=float(p75), p95_ms=float(p95),
                minimum_ms=float(low), maximum_ms=float(high),
                median_interval_ms=(float(np.percentile(medians, 2.5)), float(np.percentile(medians, 97.5))))


# A difference counts as a whole number of 60 Hz refreshes only if its whole interval lies this
# close to one. The margin covers what can differ between two clips: camera sampling phase,
# rolling shutter after the phone moved, and run-to-run link conditions.
REFRESH_TOLERANCE_MS = 6.0
# The least a run must hold before anything is decided from it: paired iPad frames, and the
# one-second blocks they fall in (the interval comes from resampling whole seconds, so a run
# inside one second would get an interval of no width). A guarded run has about 1,400 and 30.
MINIMUM_DECIDING_PAIRS = 300
MINIMUM_DECIDING_SECONDS = 8


def _enough(delays_ms, times_ms):
    seconds = len(np.unique(np.floor(np.asarray(times_ms, dtype=float) / 1000.0))) if len(times_ms) else 0
    return len(delays_ms) >= MINIMUM_DECIDING_PAIRS and seconds >= MINIMUM_DECIDING_SECONDS


def compare(reference, other, seed=0):
    """Median delay of one run minus another's, with a 95 % interval, and as whole refreshes."""
    spread = (_resampled_medians(other["delays_ms"], other["times_ms"], seed + 1)
              - _resampled_medians(reference["delays_ms"], reference["times_ms"], seed))
    difference = float(np.median(other["delays_ms"]) - np.median(reference["delays_ms"]))
    low, high = float(np.percentile(spread, 2.5)), float(np.percentile(spread, 97.5))
    nearest = round(difference / REFRESH_60_MS)
    because = None
    if not (_enough(reference["delays_ms"], reference["times_ms"]) and _enough(other["delays_ms"], other["times_ms"])):
        because = (f"too little of a run was paired (at least {MINIMUM_DECIDING_PAIRS} iPad frames over "
                   f"{MINIMUM_DECIDING_SECONDS} seconds are needed in each)")
    elif max(abs(low - nearest * REFRESH_60_MS), abs(high - nearest * REFRESH_60_MS)) >= REFRESH_TOLERANCE_MS:
        because = "the difference is not a whole number of refreshes"
    return dict(difference_ms=difference, interval_ms=(low, high), refreshes=int(nearest) if because is None else None,
                undecided_because=because, pairs=[int(len(reference["delays_ms"])), int(len(other["delays_ms"]))],
                halfway_difference_ms=float(np.median(other["halfway_delays_ms"])
                                            - np.median(reference["halfway_delays_ms"])))


# ---------------------------------------------------------------------------------------
# Joining the clip with the Viewer's own records.

AV_LABEL, LATE_LATCH_LABEL = 1, 3
MODE_NAMES = {1: "AV", 2: "Metal arrival", 3: "Metal late latch"}


def mode_of(label):
    """The Viewer mode a marker label stands for. The runner gives a repeated trial its label
    plus four, so that every stretch of a clip has its own label and its own records."""
    return None if label is None else label % 4


def mode_name(label):
    name = MODE_NAMES.get(mode_of(label))
    return f"label {label}" if name is None else name + (" (repeat)" if label >= 4 else "")




def _robust_line(x, y):
    """Straight line through the bulk of the points: (offset, slope, mask of the points it kept)."""
    keep = np.ones(len(x), dtype=bool)
    for _ in range(4):
        slope, offset = np.polyfit(x[keep], y[keep], 1)
        residual = y - (offset + slope * x)
        centre = np.median(residual[keep])
        spread = max(0.5, 1.4826 * float(np.median(np.abs(residual[keep] - centre))))
        keep = np.abs(residual - centre) < 4 * spread
    return float(offset), float(slope), keep


# A step's camera time and Viewer time agree with a line when they are this close to it. The
# iPad shows frames on a 16.7 ms grid, so a wrong turn of the step counter or another run's
# records put most points a whole refresh or more away.
BRIDGE_BAND_MS = 2.0
BRIDGE_RATE_LIMIT = 500e-6
# Over Metal runs that lie half a minute or more apart the fitted rate is far better known.
BRIDGE_RATE_LIMIT_LONG = 150e-6


def _trace_pairs(segment, shown, base_ns, glass=None):
    """Camera time, Viewer time and step number of the steps on which the clip and a trace agree.

    The clip counts steps modulo 256 from the first one it saw, so a clip that starts
    mid-run can be whole turns behind the trace. Every turn is scored the same way: by the
    steps that lie within BRIDGE_BAND_MS of one straight line of slope one (a Metal run), or
    within a tenth of a second of glass, a function from camera ms to Viewer ms, once the
    clocks are tied (an AV run). The best turn must hold most of the steps and clearly more
    than the next one; otherwise nothing is returned.
    """
    scored = []
    for turn in range(0, 8 * STEP_MODULUS, STEP_MODULUS):
        chosen = [(when, (shown[int(step) + turn] - base_ns) / 1e6, int(step) + turn)
                  for step, when in zip(segment["ipad_steps"], segment["ipad_times_ms"]) if int(step) + turn in shown]
        if len(chosen) < 30:
            continue
        camera, viewer = np.array([row[0] for row in chosen]), np.array([row[1] for row in chosen])
        steps = np.array([row[2] for row in chosen])
        if glass is None:
            offset, slope, _ = _robust_line(camera, viewer)
            agree = np.abs(viewer - offset - slope * camera) < BRIDGE_BAND_MS
            if abs(slope - 1) > BRIDGE_RATE_LIMIT:
                agree = np.zeros(len(camera), dtype=bool)
        else:
            agree = np.abs(viewer - glass(camera)) < 100.0
        scored.append((int(agree.sum()), len(chosen), camera[agree], viewer[agree], steps[agree]))
    if not scored:
        return None
    scored.sort(key=lambda item: -item[0])
    agreeing, total, camera, viewer, steps = scored[0]
    runner_up = scored[1][0] if len(scored) > 1 else 0
    if agreeing < 0.6 * total or agreeing < 1.15 * runner_up:
        return None
    return agreeing, camera, viewer, [int(step) for step in steps]


def flag_to_glass(segments, traces):
    """Count the whole refreshes between the AV displayed-buffer flag and light on the panel.

    segments: the runs of one continuous clip. traces: {label: dict(display=..., reads=...)}
    with each run's scroll-display-trace and, for AV, its av-display-reads.

    A Metal run's trace holds the presented time of every step, and the clip holds the moment
    the panel started to show it. Together they give the Viewer's clock as a line in the
    camera's clock. That line turns every AV change seen by the camera into Viewer time,
    where it is compared with the refresh at which the AV flag flipped. Display-link timestamps
    and Metal presented times lie on the same refresh grid on the iPad, so the result is a whole
    number in the presented time's own convention: 0 means an AV frame lights the panel at the
    refresh where its flag flips, as a Metal drawable does at its presented time.

    Nothing is counted unless the Metal runs tie the clocks over enough steps and time and agree
    with each other, and enough AV frames lie on that line.
    """
    usable = [segment for segment in segments if segment["label"] in traces and len(segment["ipad_steps"])]
    av_runs = [segment for segment in usable
               if mode_of(segment["label"]) == AV_LABEL and traces[segment["label"]].get("reads")]
    metal_runs = [segment for segment in usable if mode_of(segment["label"]) != AV_LABEL]
    if not av_runs or not metal_runs or len({segment.get("clip") for segment in av_runs + metal_runs}) != 1:
        raise ValueError("Counting refreshes needs an AV run with its display-read log and a Metal run "
                         "in the same continuous clip")
    base_ns = min(int(row["observedNs"]) for segment in usable
                  for row in traces[segment["label"]]["display"]["observations"])
    tied = []
    for segment in metal_runs:
        shown = {int(row["markerOrdinal"]): int(row["observedNs"])
                 for row in traces[segment["label"]]["display"]["observations"]}
        found = _trace_pairs(segment, shown, base_ns)
        if found is not None:
            tied.append((np.asarray(found[1]), np.asarray(found[2])))
    camera = np.concatenate([part[0] for part in tied]) if tied else np.array([])
    viewer = np.concatenate([part[1] for part in tied]) if tied else np.array([])
    spans = sum(float(part[0].max() - part[0].min()) for part in tied)
    if len(camera) < MINIMUM_DECIDING_PAIRS or spans < MINIMUM_DECIDING_SECONDS * 1000.0:
        raise ValueError("Too few steps of the Metal runs agree between the clip and the Viewer's records to tie "
                         f"the camera's clock to the iPad's (at least {MINIMUM_DECIDING_PAIRS} over "
                         f"{MINIMUM_DECIDING_SECONDS} seconds are needed)")
    offset, slope, keep = _robust_line(camera, viewer)
    # Two real clocks differ by tens of parts per million. Records of another attempt or another
    # clip shift one run against the other, which shows as a far larger rate once the runs are
    # half a minute apart, or as one run lying off the common line.
    extent_ms = float(camera.max() - camera.min())
    limit = BRIDGE_RATE_LIMIT if extent_ms < 30_000.0 else BRIDGE_RATE_LIMIT_LONG
    apart = [abs(float(np.median(part_viewer - offset - slope * part_camera))) for part_camera, part_viewer in tied]
    if abs(slope - 1) > limit or max(apart) > BRIDGE_BAND_MS:
        raise ValueError(f"The Metal runs do not agree on the iPad's clock (together they put it {(slope - 1) * 1e6:+.0f} ppm "
                         f"off the camera's, with one run {max(apart):.1f} ms off the common line): check that the run "
                         "list belongs to this clip and that the clip is the original, real-time file")
    residual = np.abs((viewer - offset - slope * camera)[keep])

    def glass(camera_ms):
        return offset + slope * np.asarray(camera_ms)

    counts, waits, by_second, flag_waits, camera_times = [], [], [], [], []
    refresh_ms = None
    for segment in av_runs:
        record = traces[segment["label"]]
        shown = {int(row["markerOrdinal"]): int(row["observedNs"]) for row in record["display"]["observations"]}
        found = _trace_pairs(segment, shown, base_ns, glass)
        if found is None:
            continue
        ticks = np.array(record["reads"]["ticks"], dtype=np.int64)
        consecutive = np.diff(ticks[:, 0]) == 1
        refresh_ms = float(np.median(np.diff(ticks[:, 1])[consecutive])) / 1e6
        queued = {int(row[0]): int(row[2]) for row in record["reads"]["enqueues"]}
        first_reads, refreshes = ticks[:, 3], ticks[:, 1]
        for camera_ms, _, step in zip(*found[1:]):
            observed = shown[step]
            row = int(np.searchsorted(first_reads, observed, side="right")) - 1
            if row < 1 or not 0 <= observed - first_reads[row] < 1_000_000 or ticks[row, 4] == 0:
                continue
            ordinal = int(ticks[row, 4])
            # The trace row comes from a tick's own read. The second read of the tick before may
            # have seen the same buffer already. On the iPad the flag flips at a refresh instant
            # (reads before it never show the new buffer, reads after it always do), so the flip
            # is the last refresh at or before the first read that showed the buffer.
            early = ticks[row - 1, 6] == ordinal
            seen_ns = ticks[row - 1, 5] if early else ticks[row, 3]
            before = int(np.searchsorted(refreshes, seen_ns, side="right")) - 1
            if before < 0:
                continue
            flag_ns = refreshes[before]
            on_glass = float(glass(camera_ms))
            counts.append((on_glass - (flag_ns - base_ns) / 1e6) / refresh_ms)
            camera_times.append(float(camera_ms))
            flag_waits.append(on_glass - (flag_ns - base_ns) / 1e6)
            by_second.append(bool(early))
            if ordinal in queued:
                waits.append(on_glass - (queued[ordinal] - base_ns) / 1e6)
    seconds = len({int(wait_key) for wait_key in np.floor(np.array(camera_times) / 1000.0)}) if camera_times else 0
    if len(counts) < MINIMUM_DECIDING_PAIRS or seconds < MINIMUM_DECIDING_SECONDS:
        raise ValueError("Too few AV frames could be matched between the clip and the Viewer's display-read log "
                         f"(at least {MINIMUM_DECIDING_PAIRS} over {MINIMUM_DECIDING_SECONDS} seconds are needed)")
    counts = np.array(counts)
    median = float(np.median(counts))
    nearest = int(round(median))
    share = float(np.mean(np.abs(counts - nearest) < 0.3))
    decided = abs(median - nearest) < 0.25 and share >= 0.8
    return dict(
        refreshes=nearest if decided else None, refreshes_median=median, frames=int(len(counts)),
        share_at_that_count=share, refresh_ms=refresh_ms,
        shares={str(count): float(np.mean(np.abs(counts - count) < 0.3)) for count in (-1, 0, 1, 2, 3)},
        flag_to_glass_median_ms=float(np.median(flag_waits)), seen_by_second_read=float(np.mean(by_second)),
        enqueue_to_glass_median_ms=float(np.median(waits)) if waits else None,
        bridge=dict(pairs=int(keep.sum()), dropped=int((~keep).sum()), rate_ppm=(slope - 1) * 1e6,
                    residual_median_ms=float(np.median(residual)), residual_p95_ms=float(np.percentile(residual, 95))))


# ---------------------------------------------------------------------------------------
# Finding the marker in a camera frame and reading its cells.

import cv2

# White border drawn around the whole marker, in modules. The tags need it to be found.
MARKER_MARGIN = 0.25
# A cell is drawn smaller than its module and only its centre is measured, so blur, a small
# error in the fitted position and light from neighbouring cells stay out of the reading.
CELL_INSET = 0.1
SAMPLE_INSET = 0.3
MINIMUM_SAMPLE_PIXELS = 12
_DICTIONARY = cv2.aruco.getPredefinedDictionary(cv2.aruco.DICT_4X4_50)
_PARAMETERS = cv2.aruco.DetectorParameters()
_PARAMETERS.cornerRefinementMethod = cv2.aruco.CORNER_REFINE_SUBPIX
_DETECTOR = cv2.aruco.ArucoDetector(_DICTIONARY, _PARAMETERS)


def tag_bits(tag_id):
    """The 6 x 6 modules of one tag including its black border; 1 is white."""
    return (cv2.aruco.generateImageMarker(_DICTIONARY, tag_id, 6) > 127).astype(np.uint8)


def tag_corners(tag_id):
    """Corners of a tag in marker module coordinates, in the detector's order (clockwise from top-left)."""
    column, row = TAG_SLOTS[tag_id]
    low, high = 1 - TAG_FRACTION, 1 + TAG_FRACTION
    return np.float32([[column + low, row + low], [column + high, row + low],
                       [column + high, row + high], [column + low, row + high]])


def render_marker(values, module_pixels, white=255, black=0):
    """Reference drawing of the marker, which the fixture on the Mac reproduces.

    values are the 16 cell levels in CELL_NAMES order, 0 (black) to 1 (white). Every edge is
    rounded to a whole pixel on its own, exactly as the fixture does.
    """
    module = module_pixels

    def edge(position):
        return pad + int(math.floor(position * module + 0.5))

    pad = int(math.floor(MARKER_MARGIN * module + 0.5))
    image = np.full((MARKER_ROWS * module + 2 * pad, MARKER_COLUMNS * module + 2 * pad), white, np.uint8)
    bit = 2 * TAG_FRACTION / 6
    for tag_id, (slot_column, slot_row) in TAG_SLOTS.items():
        for row, line in enumerate(tag_bits(tag_id)):
            for column, is_white in enumerate(line):
                if not is_white:
                    left, top = slot_column + 1 - TAG_FRACTION + column * bit, slot_row + 1 - TAG_FRACTION + row * bit
                    image[edge(top):edge(top + bit), edge(left):edge(left + bit)] = black
    for index, value in enumerate(values):
        column, row = index % MARKER_COLUMNS, CELL_FIRST_ROW + index // MARKER_COLUMNS
        image[edge(row + CELL_INSET):edge(row + 1 - CELL_INSET),
              edge(column + CELL_INSET):edge(column + 1 - CELL_INSET)] = int(round(black + float(value) * (white - black)))
    return image


def _project(homography, points):
    points = np.float32(points).reshape(-1, 1, 2)
    return cv2.perspectiveTransform(points, homography).reshape(-1, 2)


def find_copies(gray):
    """Locate every copy of the marker in a frame.

    Returns homographies (marker module coordinates to image pixels), ordered left to right,
    or top to bottom when the copies are stacked. A copy needs at least two of its four tags.
    """
    corners, ids, _ = _DETECTOR.detectMarkers(gray)
    if ids is None:
        return []
    found = []
    for outline, tag_id in zip(corners, ids.flatten()):
        if int(tag_id) not in TAG_SLOTS:
            continue
        outline = outline.reshape(4, 2).astype(np.float32)
        single = cv2.getPerspectiveTransform(tag_corners(int(tag_id)), outline)
        centre, left, right = _project(single, [(2, 4), (0, 4), (4, 4)])
        found.append(dict(tag=int(tag_id), outline=outline, centre=centre, width=float(np.linalg.norm(right - left))))
    groups = []
    for item in sorted(found, key=lambda entry: -entry["width"]):
        for group in groups:
            centre = np.mean([member["centre"] for member in group], axis=0)
            width = np.mean([member["width"] for member in group])
            if np.linalg.norm(item["centre"] - centre) < 0.5 * width and all(m["tag"] != item["tag"] for m in group):
                group.append(item)
                break
        else:
            groups.append([item])
    copies = []
    for group in groups:
        if len(group) < 2:
            continue
        model = np.concatenate([tag_corners(member["tag"]) for member in group])
        image = np.concatenate([member["outline"] for member in group])
        homography, _ = cv2.findHomography(model, image, 0)
        if homography is not None:
            copies.append(homography)
    centres = [_project(homography, [(2, 4)])[0] for homography in copies]
    if len(copies) > 1:
        spread = np.ptp(np.array(centres), axis=0)
        axis = 0 if spread[0] >= spread[1] else 1
        copies = [copies[index] for index in np.argsort([centre[axis] for centre in centres])]
    return copies


def cell_pixels(homography, shape):
    """Flat pixel indices of the measured centre of each of the 16 cells."""
    height, width = shape
    pixels = []
    for index in range(len(CELL_NAMES)):
        column, row = index % MARKER_COLUMNS, CELL_FIRST_ROW + index // MARKER_COLUMNS
        low, high = SAMPLE_INSET, 1 - SAMPLE_INSET
        outline = _project(homography, [(column + low, row + low), (column + high, row + low),
                                        (column + high, row + high), (column + low, row + high)])
        left, top = np.floor(outline.min(axis=0)).astype(int)
        right, bottom = np.ceil(outline.max(axis=0)).astype(int) + 1
        if left < 0 or top < 0 or right > width or bottom > height:
            pixels.append(np.array([], dtype=np.int64))
            continue
        mask = np.zeros((bottom - top, right - left), np.uint8)
        cv2.fillConvexPoly(mask, np.round(outline - (left, top)).astype(np.int32), 1)
        rows, columns = np.nonzero(mask)
        pixels.append((rows + top) * width + columns + left)
    return pixels


def read_cells(gray, homography, pixels=None):
    """Mean brightness of each cell centre; NaN where a cell is too small or outside the frame."""
    if pixels is None:
        pixels = cell_pixels(homography, gray.shape)
    flat = gray.reshape(-1)
    return [float(flat[chosen].mean()) if len(chosen) >= MINIMUM_SAMPLE_PIXELS else float("nan") for chosen in pixels]


# ---------------------------------------------------------------------------------------
# Clips, report and command line.

import argparse
import json
import re
import sys
from pathlib import Path

# Labels the runner gives the fixture for each Viewer mode.
# The marker is looked for again this often; in between, its last position is used.
DETECT_EVERY = 12
MINIMUM_FRAME_RATE = 200.0
SIDES = ("first", "second")


def read_clip(path, frame_rate=None, note=None):
    """Read every frame of a clip. Returns (times in seconds, {side: cell means}, facts).

    The two copies are told apart by position (left/right, or top/bottom), never by content.
    With frame_rate the file's own timestamps are ignored and frames are taken as evenly
    spaced at that rate, which is what an exported slow-motion clip needs.
    """
    capture = cv2.VideoCapture(str(path), cv2.CAP_FFMPEG)
    if not capture.isOpened():
        raise ValueError(f"{path}: the clip cannot be opened")
    stated = capture.get(cv2.CAP_PROP_FPS)
    times, rows = [], ([], [])
    copies, pixels, centres = [None, None], [None, None], [None, None]
    seen = [0, 0, 0]
    blank = [float("nan")] * len(CELL_NAMES)
    index = 0
    while True:
        available, frame = capture.read()
        if not available:
            break
        gray = frame if frame.ndim == 2 else cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
        if index % DETECT_EVERY == 0:
            found = find_copies(gray)
            if len(found) > 2:
                widths = [np.linalg.norm(np.subtract(*_project(h, [(0, 4), (4, 4)]))) for h in found]
                keep = sorted(np.argsort(widths)[-2:])
                found = [found[position] for position in keep]
            located = [_project(homography, [(2, 4)])[0] for homography in found]
            if len(found) == 2:
                slots = [0, 1]
            elif len(found) == 1 and centres[0] is not None and centres[1] is not None:
                slots = [int(np.linalg.norm(located[0] - centres[1]) < np.linalg.norm(located[0] - centres[0]))]
            else:
                slots = list(range(len(found)))
            copies, pixels = [None, None], [None, None]
            for slot, homography, centre in zip(slots, found, located):
                copies[slot], centres[slot] = homography, centre
                pixels[slot] = cell_pixels(homography, gray.shape)
            seen[len(found)] += 1
        for slot in (0, 1):
            rows[slot].append(read_cells(gray, copies[slot], pixels[slot]) if copies[slot] is not None else blank)
        times.append(index / frame_rate if frame_rate else capture.get(cv2.CAP_PROP_POS_MSEC) / 1000.0)
        index += 1
        if note and index % 2400 == 0:
            note(f"{Path(path).name}: {index} frames read")
    capture.release()
    if index < 2:
        raise ValueError(f"{path}: the clip has no readable frames")
    times = np.array(times)
    if not frame_rate and not np.all(np.diff(times) > 0):
        raise ValueError(f"{path}: frame timestamps do not increase; pass --frame-rate with the camera's true rate")
    intervals = np.diff(times)
    facts = dict(path=str(path), frames=index, duration_s=float(times[-1] - times[0]),
                 frame_rate=float((index - 1) / (times[-1] - times[0])), stated_frame_rate=float(stated),
                 # Phones sometimes skip frames in high-speed modes; the file's timestamps show it.
                 skipped_frame_share=float(np.mean(intervals > 1.5 * np.median(intervals))),
                 checks_with_no_copy=seen[0], checks_with_one_copy=seen[1], checks_with_both_copies=seen[2],
                 # With a stated frame rate the times are frame numbers: skipped frames cannot be seen.
                 forced_frame_rate=bool(frame_rate))
    return times, {SIDES[0]: np.array(rows[0]), SIDES[1]: np.array(rows[1])}, facts


def analyze_clip(path, scroll_hz=None, frame_rate=None, note=None):
    """Runs found in one clip, as analyze_series segments with the clip's name attached."""
    times, raw, facts = read_clip(path, frame_rate, note)
    name = Path(path).name
    if not facts["checks_with_both_copies"]:
        if facts["checks_with_one_copy"]:
            raise ValueError(f"{name}: only one copy of the marker was found. Both screens, the Mac and the iPad, "
                             "must be in the picture with all four corner tags of each marker visible.")
        raise ValueError(f"{name}: no frame shows the marker. Both screens must be in the picture, in focus, "
                         "with all four corner tags of each marker visible, while a run is in progress.")
    # One camera frame must be a fraction of an iPad refresh, the thing being counted.
    slow = (f"{name}: the clip has {facts['frame_rate']:.0f} frames per second. This test needs a high-speed clip "
            f"of at least {MINIMUM_FRAME_RATE:.0f}; film in the phone's 240 fps slow-motion mode and transfer the original file.")
    low = facts["frame_rate"] < MINIMUM_FRAME_RATE
    try:
        segments = analyze_series(times, raw, scroll_hz)["segments"]
    except ValueError as problem:
        if "not real time" in str(problem) and not frame_rate:
            raise ValueError(f"{name}: {problem}. Export the original clip, or pass --frame-rate with the "
                             "camera's true rate (for example --frame-rate 240).") from None
        raise ValueError(slow if low else f"{name}: {problem}") from None
    if low:
        raise ValueError(slow)
    if not segments:
        raise ValueError(f"{name}: the marker is visible but never changes. Record while a guarded scroll run is in progress.")
    for segment in segments:
        segment["clip"] = name
    return segments, facts


def _pooled(segments):
    """Join the runs that share a label; each keeps its own seconds for the resampling."""
    parts = dict(delays_ms=[], times_ms=[], halfway_delays_ms=[])
    for position, segment in enumerate(segments):
        parts["delays_ms"].append(segment["delays_ms"])
        parts["times_ms"].append(segment["times_ms"] - segment["times_ms"].min() + position * 1e7)
        parts["halfway_delays_ms"].append(segment["halfway_delays_ms"])
    return {key: np.concatenate(values) for key, values in parts.items()}


def run_list_cadence(path):
    """Scroll steps per second of the runs in a run list, from its Host spec's hz, or None.

    A list that is not an object, a Host spec that is not text, a second hz and a cadence that is
    not positive are refused.
    """
    listing = json.loads(Path(path).read_text())
    if not isinstance(listing, dict):
        raise ValueError(f"{path}: not a run list written by the glass-test runner")
    host = listing.get("host")
    if host is None:
        return None
    if not isinstance(host, str):
        raise ValueError(f"{path}: the run list's Host spec is not text")
    found = re.findall(r"(?:^|\s)hz=([0-9]+(?:\.[0-9]+)?)(?=\s|$)", host)
    if len(found) > 1:
        raise ValueError(f"{path}: the run list's Host spec states more than one hz")
    if not found:
        return None
    if float(found[0]) <= 0:
        raise ValueError(f"{path}: the run list's cadence must be positive")
    return float(found[0])


def load_run_records(path):
    """Viewer records of the runs in a clip, from the runner's list: {label: dict(display, reads)}."""
    listing = json.loads(Path(path).read_text())
    if not isinstance(listing, dict) or listing.get("version") != 1 or not isinstance(listing.get("runs"), list):
        raise ValueError(f"{path}: not a run list written by the glass-test runner")
    records = {}
    for run in listing["runs"]:
        if run.get("status") != 0:
            continue
        archive = Path(path).parent / run["archive"]
        display = archive / "scroll-display-trace.json"
        if not display.is_file():
            raise ValueError(f"{display}: the run's display trace is missing")
        reads = archive / "av-display-reads.json"
        records[int(run["label"])] = dict(display=json.loads(display.read_text()),
                                          reads=json.loads(reads.read_text()) if reads.is_file() else None)
    return records


# The Mac's last change must be this old at the end of a stretch before an iPad that is still
# a step behind is called a withheld update: during a scroll the iPad always trails.
SETTLED_SECONDS = 0.5


def last_update_withheld(run):
    """True when the scroll had ended and the iPad still showed an earlier step than the Mac."""
    return (run["final_ipad_step"] is not None and run["final_ipad_step"] < run["final_mac_step"]
            and run["end_s"] - run["mac_last_change_s"] >= SETTLED_SECONDS)


def build_report(segments, clips, records=None):
    """The report for one or more clips. With records (the runner's run list), only runs the
    runner validated are used: a failed attempt that the runner repeated stays out."""
    validated = None if records is None else set(records)
    runs = []
    for segment in segments:
        where = dict(first="left or top", second="right or bottom").get(segment["mac"], segment["mac"])
        runs.append(dict(
            clip=segment["clip"], label=segment["label"], mode=mode_name(segment["label"]),
            used=validated is None or segment["label"] in validated, counts_aligned=segment.get("counts_aligned", True),
            start_s=segment["start_s"], end_s=segment["end_s"], scroll_hz=segment["scroll_hz"], mac_copy=where,
            mac_updates=segment["mac_updates"], ipad_updates=segment["ipad_updates"],
            final_mac_step=segment["final_mac_step"], final_ipad_step=segment["final_ipad_step"],
            mac_last_change_s=float(segment["mac_times_ms"][-1]) / 1000.0 if len(segment["mac_times_ms"]) else segment["start_s"],
            # Every change the camera saw on each panel, as [milliseconds into the clip, step].
            events=dict(mac=[[round(float(when), 2), int(step)]
                             for when, step in zip(segment["mac_times_ms"], segment["mac_steps"])],
                        ipad=[[round(float(when), 2), int(step)]
                              for when, step in zip(segment["ipad_times_ms"], segment["ipad_steps"])]),
            delay=summarize(segment["delays_ms"], segment["times_ms"]),
            halfway_delay=summarize(segment["halfway_delays_ms"], np.arange(len(segment["halfway_delays_ms"])) * 20.0),
            position_delay=summarize(segment["position_delays_ms"], np.arange(len(segment["position_delays_ms"])) * 17.5),
            panel=segment["panel"]))
    used = [segment for segment in segments if validated is None or segment["label"] in validated]
    by_mode = {}
    for segment in used:
        if len(segment["delays_ms"]):
            by_mode.setdefault(mode_of(segment["label"]), []).append(segment)
    reference = next((mode for mode in (LATE_LATCH_LABEL, 2) if mode in by_mode), None)
    comparisons = []
    if reference is not None:
        for mode in sorted(by_mode):
            if mode != reference:
                result = compare(_pooled(by_mode[reference]), _pooled(by_mode[mode]))
                # reference_label and label are modes (1 AV, 2 Metal arrival, 3 Metal late latch);
                # the marker labels that fed each side are listed beside them.
                comparisons.append(dict(reference_label=reference, label=mode,
                                        reference_labels=sorted({item["label"] for item in by_mode[reference]}),
                                        labels=sorted({item["label"] for item in by_mode[mode]}), **result))
    counted = None
    if records:
        if any(clip.get("forced_frame_rate") for clip in clips):
            counted = dict(refreshes=None, problem="with --frame-rate the camera's skipped frames cannot be seen, so its "
                                                   "clock cannot be tied to the iPad's; use the original real-time file")
        else:
            try:
                counted = flag_to_glass(used, records)
            except ValueError as problem:
                counted = dict(refreshes=None, problem=str(problem))
    return dict(tool="analyze-glass-video", version=2, clips=clips, runs=runs, comparisons=comparisons,
                flag_to_glass=counted, verdict=verdict(comparisons, counted))


VERDICTS = {
    0: "AV puts a frame on the glass one refresh before Metal late latch: the displayed-buffer flag is the "
       "glass (0 refreshes). By the recorded rule: keep AV.",
    1: "AV and Metal late latch reach the glass in the same refresh: 1 refresh after the flag. "
       "By the recorded rule: keep AV.",
    2: "AV reaches the glass one refresh after Metal late latch: 2 refreshes after the flag. By the recorded "
       "rule: restore Metal, move late latch out of Debug and reconsider the 120 fps preset.",
}


def verdict(comparisons, counted=None):
    """Whole refreshes between the AV displayed-buffer flag and the glass.

    The verdict decides which renderer stays, so it is given only when two measurements are
    both decided, both inside the three cases of the recorded rule, and equal: the count from
    the Viewer's records tied to the clip, and AV's delay against Metal late latch on the glass
    alone. Anything else is "Not decided", with the reason.
    """
    def undecided(reason):
        return dict(flag_to_glass_refreshes=None, text=f"Not decided: {reason}")

    chosen = next((item for item in comparisons
                   if (item["reference_label"], item["label"]) == (LATE_LATCH_LABEL, AV_LABEL)), None)
    if chosen is None:
        return undecided("the clip needs one run with AV (label 1) and one with Metal late latch (label 3).")
    if counted is None:
        return undecided("a verdict needs the Viewer's records as the second measurement. Pass --runs with the run "
                         "list of the same test.")
    if counted.get("problem"):
        return undecided(f"the Viewer's records could not be used ({counted['problem']}).")
    from_records = counted.get("refreshes")
    if from_records is None:
        return undecided(f"the Viewer's records put the light {counted['refreshes_median']:.2f} refreshes after the flag "
                         "(median), which is not a whole number shared by most frames.")
    if chosen["refreshes"] is None:
        low, high = chosen["interval_ms"]
        return undecided(f"AV minus Metal late latch on the glass is {chosen['difference_ms']:+.1f} ms (95 % interval "
                         f"{low:+.1f} to {high:+.1f}); {chosen.get('undecided_because') or 'not a whole number of refreshes'}. "
                         "Repeat with the phone fixed and all runs in one clip.")
    against_latch = chosen["refreshes"] + 1
    if from_records != against_latch:
        return undecided(f"the two measurements disagree. The Viewer's records put the light {from_records} refreshes "
                         f"after the flag; AV against Metal late latch on the glass says {against_latch}. Check the clip "
                         "and the run list before using either.")
    if from_records not in VERDICTS:
        return undecided(f"both measurements put the light {from_records} refreshes after the flag, outside the three "
                         "cases the recorded rule covers.")
    pairs = chosen.get("pairs") or [0, 0]
    return dict(flag_to_glass_refreshes=from_records,
                text=f"{VERDICTS[from_records]} Both measurements agree: {counted['frames']} AV frames by the Viewer's "
                     f"records, and {pairs[1]} AV against {pairs[0]} late-latch frames on the glass.")


def print_report(report, out):
    for clip in report["clips"]:
        print(f"Clip {Path(clip['path']).name}: {clip['frames']} frames, {clip['duration_s']:.1f} s, "
              f"{clip['frame_rate']:.1f} frames per second", file=out)
        if clip["skipped_frame_share"] > 0.02:
            print(f"  the camera skipped {100 * clip['skipped_frame_share']:.0f} % of its frames; times come from "
                  "the file's own timestamps, so this costs precision but not correctness", file=out)
    for number, run in enumerate(report["runs"], start=1):
        delay, halfway, position = run["delay"], run["halfway_delay"], run["position_delay"]
        print(f"\nRun {number}: label {run['label']} ({run['mode']}), {run['start_s']:.1f}-{run['end_s']:.1f} s of "
              f"{run['clip']}, Mac copy on the {run['mac_copy']}, {run['scroll_hz']:.1f} steps per second", file=out)
        if not run.get("used", True):
            print("  not used: the run list does not hold a validated run with this label", file=out)
        if not run.get("counts_aligned", True):
            print("  the Mac's and the iPad's step counts could not be aligned (a whole turn of 256 steps apart); "
                  "this run is not used", file=out)
            continue
        if not delay["count"]:
            print("  no iPad change could be paired with a Mac change", file=out)
            continue
        low, high = delay["median_interval_ms"]
        print(f"  Mac to iPad, start of change to start of change: median {delay['median_ms']:.1f} ms "
              f"(95 % interval {low:.1f}-{high:.1f}), 5th-95th percentile {delay['p05_ms']:.1f}-{delay['p95_ms']:.1f}, "
              f"{delay['count']} iPad frames", file=out)
        if halfway["count"]:
            print(f"  between the half-way points of both changes: median {halfway['median_ms']:.1f} ms", file=out)
        if position["count"]:
            print(f"  per scroll step, waiting for skipped steps included: median {position['median_ms']:.1f} ms, "
                  f"95th percentile {position['p95_ms']:.1f}, {position['count']} steps", file=out)
        mac, ipad = run["panel"]["mac"], run["panel"]["ipad"]
        print(f"  panel response removed (rise/fall): Mac {mac['rise_ms']:.0f}/{mac['fall_ms']:.0f} ms, "
              f"iPad {ipad['rise_ms']:.0f}/{ipad['fall_ms']:.0f} ms", file=out)
        if last_update_withheld(run):
            print(f"  the iPad stopped at step {run['final_ipad_step']} while the Mac showed {run['final_mac_step']}: "
                  "the last update did not reach the iPad while the marker was in view", file=out)
    for item in report["comparisons"]:
        names = [MODE_NAMES.get(mode, f"mode {mode}") for mode in (item["label"], item["reference_label"])]
        low, high = item["interval_ms"]
        whole = (item.get("undecided_because") or "not a whole number of refreshes") if item["refreshes"] is None \
            else f"{item['refreshes']:+d} refreshes at 60 Hz"
        whole = whole.replace("+1 refreshes", "+1 refresh").replace("-1 refreshes", "-1 refresh")
        print(f"\n{names[0]} minus {names[1]}: {item['difference_ms']:+.1f} ms (95 % interval {low:+.1f} to {high:+.1f}), "
              f"{whole}", file=out)
    counted = report.get("flag_to_glass")
    if counted and counted.get("problem"):
        print(f"\nViewer records could not be used: {counted['problem']}", file=out)
    elif counted:
        tie = counted["bridge"]
        shares = ", ".join(f"{100 * share:.0f} % at {count}" for count, share in counted["shares"].items() if share >= 0.01)
        print(f"\nFrom the Viewer's records, {counted['frames']} AV frames: light follows the flag by "
              f"{counted['refreshes_median']:.2f} refreshes (median; {shares}), {counted['flag_to_glass_median_ms']:.1f} ms. "
              f"The flag was first seen by the second read in {100 * counted['seen_by_second_read']:.0f} % of frames.", file=out)
        if counted["enqueue_to_glass_median_ms"] is not None:
            print(f"  enqueue to light: median {counted['enqueue_to_glass_median_ms']:.1f} ms", file=out)
        print(f"  clocks tied through {tie['pairs']} Metal frames ({tie['dropped']} set aside): "
              f"median misfit {tie['residual_median_ms']:.2f} ms, 95th percentile {tie['residual_p95_ms']:.2f} ms, "
              f"iPad clock {tie['rate_ppm']:+.0f} ppm against the camera", file=out)
    print(f"\nVerdict: {report['verdict']['text']}", file=out)
    print("\nIn simulation the absolute delays stayed within about 5 ms of the truth (panel response, rolling shutter, "
          "where the marker sits in each panel's scan) and differences between runs within 1 ms. Neither has been "
          "measured on a real clip.", file=out)


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("clips", nargs="+", type=Path, help="high-speed clips that show the Mac and the iPad")
    parser.add_argument("--scroll-hz", type=float,
                        help="scroll steps per second of the run (default: the run list's cadence, else 57 or 60)")
    parser.add_argument("--frame-rate", type=float,
                        help="true camera frame rate; ignores the file's timestamps (for exported slow-motion clips)")
    parser.add_argument("--runs", type=Path,
                        help="run list written by scripts/run-glass-test.py; adds the refresh count from the Viewer's records")
    parser.add_argument("--json", type=Path, help="also write the full report to this file")
    options = parser.parse_args(arguments)
    segments, clips = [], []
    records = None
    try:
        scroll_hz = options.scroll_hz
        if options.runs:
            records = load_run_records(options.runs)
            scroll_hz = scroll_hz or run_list_cadence(options.runs)
        for clip in options.clips:
            found, facts = analyze_clip(clip, scroll_hz, options.frame_rate,
                                        lambda text: print(text, file=sys.stderr))
            segments.extend(found)
            clips.append(facts)
    except ValueError as problem:
        print(f"analyze-glass-video: {problem}", file=sys.stderr)
        return 2
    report = build_report(segments, clips, records)
    print_report(report, sys.stdout)
    if options.json:
        options.json.write_text(json.dumps(report, indent=1, allow_nan=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

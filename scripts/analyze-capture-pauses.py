#!/usr/bin/env python3
"""Count screen updates that the capture stream held back until the screen changed again.

In a guarded scroll run the fixture stamps every draw, and the Viewer records, for every
scroll step, the capture time of the first frame that showed it. When the fixture's draws
pause (a link outage, or the fixture's own --draw-pause mode), the draw before the pause is
the last update before a still screen. It is counted as lost when no frame captured before
the next draw showed it: the stream delivered it only together with the next change. The
last draw of the run is reported separately, because nothing changes after it.

A capture pause probe (scripts/run-capture-pause-probe.py) needs no Viewer record: the Host
itself logs the marker value of every picture the capture hands it, so a run folder that holds
host-capture-markers.json is judged from that, before any Host replacement, encoding or network.

This reads saved traces only. It says what the stream delivered, not why.
"""
import argparse
import json
import math
import sys
from pathlib import Path

DEFAULT_PAUSE_MS = 60.0


def classify_pauses(drawn, confirmed_at, pause_ms=DEFAULT_PAUSE_MS):
    """Judge every draw that is followed by a pause.

    drawn: (step, draw time in microseconds) in order. confirmed_at: {step: capture time in
    microseconds of the first frame that showed that step or a later one}; both on the Mac's
    uptime clock. A step the Viewer never confirmed is set aside.
    """
    found = []
    for (step, when), (_, following) in zip(drawn, drawn[1:]):
        pause = (following - when) / 1000.0
        if pause < pause_ms or step not in confirmed_at:
            continue
        captured = confirmed_at[step]
        found.append(dict(step=step, pause_ms=pause, delay_ms=(captured - when) / 1000.0, lost=captured >= following))
    return found


def final_step(drawn, confirmed_at):
    step = drawn[-1][0]
    return dict(step=step, shown=step in confirmed_at)


def _tail(count, total, share):
    """Probability of at most `count` successes in `total` trials."""
    if share <= 0:
        return 1.0
    if share >= 1:
        return 1.0 if count >= total else 0.0
    terms = [math.lgamma(total + 1) - math.lgamma(k + 1) - math.lgamma(total - k + 1)
             + k * math.log(share) + (total - k) * math.log1p(-share) for k in range(count + 1)]
    top = max(terms)
    return min(1.0, math.exp(top) * sum(math.exp(term - top) for term in terms))


def _solve(function, target):
    low, high = 0.0, 1.0
    for _ in range(60):
        middle = (low + high) / 2
        if function(middle) > target:
            low = middle
        else:
            high = middle
    return (low + high) / 2


def rate(lost, pauses, confidence=0.95):
    """Share of pauses with a lost update and its exact (Clopper-Pearson) interval."""
    if pauses == 0:
        return dict(share=None, interval=None)
    alpha = (1 - confidence) / 2
    # Lower bound: the share at which this many or more would be seen with probability alpha.
    low = 0.0 if lost == 0 else _solve(lambda share: _tail(lost - 1, pauses, share), 1 - alpha)
    high = 1.0 if lost == pauses else _solve(lambda share: _tail(lost, pauses, share), alpha)
    return dict(share=lost / pauses, interval=(low, high))


# A pause is set aside when a Host sample this close to it (seconds) counted a raw-frame replacement.
REPLACEMENT_MARGIN_S = 0.08


def replacement_windows(samples, frames):
    """Uptime spans (seconds) of the Host's metric samples that counted raw-frame replacements.

    The samples only carry seconds since capture start. The frame trace gives the uptime at
    which each frame was handed to the network, and each sample its running count of sent
    frames, so the n-th sent frame dates the end of the sample that counted n.
    """
    handled = sorted(frame["localSendHandledNs"] for frame in frames if frame.get("localSendHandledNs"))
    # Each estimate is early by the time from the sample's last sent frame to its end, so the
    # latest one is the closest, and a sample in which nothing was sent says nothing.
    offsets, before = [], 0
    for sample in samples:
        total = sample.get("totalSentFrames", 0)
        if before < total <= len(handled):
            offsets.append(handled[total - 1] / 1e9 - sample["elapsedSeconds"])
        before = max(before, total)
    if not offsets:
        return None
    offset = max(offsets)
    return [(offset + sample["elapsedSeconds"] - sample["sampleSeconds"], offset + sample["elapsedSeconds"])
            for sample in samples if sample.get("rawReplacements", 0)]


# 1: a picture came back and the stream had still delivered nothing shown at or after the request.
OUTCOMES = {1: "stream_still_silent", 2: "failed", 3: "superseded", 4: "rejected", 5: "watched_only", 6: "unanswered"}


def load_repair_events(path):
    """Rows of a Host repair log. A truncated log or one of an unknown version is refused."""
    log = json.loads(Path(path).read_text())
    if (not isinstance(log, dict) or log.get("version") not in (1, 2, 3) or log.get("omitted") != 0
            or not isinstance(log.get("events"), list)):
        raise ValueError("the Host's repair log is truncated, malformed or of an unknown version")
    return log["events"]


def _pixel_format(code):
    """The four-character name of a pixel format code, or its number when it is not text."""
    name = code.to_bytes(4, "big")
    return name.decode("ascii") if all(32 < byte < 127 for byte in name) else str(code)


def repair_summary(events, drawn, confirmed_at):
    """What the Host's capture requests did.

    events: rows of the Host's repair log, [request ns, finish ns, outcome, marker + 1], from
    log version 2 also [width, height, pixel format code, colour tags matched] of the returned
    picture (zeros when none came back), and from version 3 its content checksum. That checksum
    is not compared with stream pictures: a one-shot capture is not bit-identical to a stream
    frame of the same screen (5 of 5 comparable cases on 23 Nov 2026). No picture is ever shown:
    the request itself makes the stream deliver. A request released a withheld update when it
    was superseded and the first frame that showed the step is stamped after the request.
    """
    counts = dict(requested=len(events), stream_still_silent=0, superseded=0, failed=0, rejected=0, watched_only=0,
                  unanswered=0, stream_released_a_withheld_update=0, showed_the_step_on_screen=0)
    pictures = {}
    times = [when for _, when in drawn]
    for row in events:
        if (not isinstance(row, list) or len(row) not in (4, 8, 9)
                or any(type(value) is not int or value < 0 for value in row)
                or row[2] not in OUTCOMES or (len(row) >= 8 and (row[6] >= 2 ** 32 or row[7] > 1))
                or (len(row) == 9 and row[8] >= 2 ** 32)):
            raise ValueError("Unexpected repair log row")
        requested_ns, _, outcome, marker = row[:4]
        if len(row) >= 8 and row[4]:
            kind = (row[4], row[5], _pixel_format(row[6]), bool(row[7]))
            pictures[kind] = pictures.get(kind, 0) + 1
        counts[OUTCOMES[outcome]] += 1
        stamp = requested_ns // 1000
        index = max((position for position, when in enumerate(times) if when <= stamp), default=None)
        if index is None:
            continue
        step = drawn[index][0]
        if marker == step * 3 + 1:
            counts["showed_the_step_on_screen"] += 1
        confirmed = confirmed_at.get(step)
        if outcome == 3 and confirmed is not None and confirmed > stamp:
            counts["stream_released_a_withheld_update"] += 1
    counts["pictures"] = [dict(width=width, height=height, pixel_format=name, colour_tags_match=tags, count=count)
                          for (width, height, name, tags), count in sorted(pictures.items(), key=lambda item: (-item[1], item[0]))]
    return counts


# A draw this recent may simply not have reached the Host yet when a repair was asked for.
IN_FLIGHT_MS = 30.0


def shown_at(rows):
    """From the Host's capture marker trace: {step: first picture that showed it or a later one}.

    rows: [presentation time in microseconds, arrival in nanoseconds, marker value + 1 (0 when
    the picture shows no marker), a reserved 0] and, from trace version 2, a checksum of the
    picture's content; in the order the Host accepted them. The reserved field was 1 for an
    encoded repair picture in builds that could make one; none ever did, and such a row is refused.
    """
    shown, newest = {}, 0
    for presented, arrived_ns, marker, reserved in (row[:4] for row in rows):
        if reserved:
            raise ValueError("the capture trace holds a repair picture, which this analysis does not judge")
        if marker <= 0:
            continue
        step = (marker - 1) // 3
        for fresh in range(newest + 1, step + 1):
            shown[fresh] = dict(presented_us=presented, arrived_us=arrived_ns // 1000)
        newest = max(newest, step)
    return shown


def requests_in_context(events, drawn, shown):
    """What the capture had handed over when each request was made.

    Judged by the oldest draw that no picture had shown by then. update_missing: that draw was
    at least IN_FLIGHT_MS old. update_in_flight: it was younger. nothing_missing: every draw
    had been shown.
    """
    at = dict(update_missing=0, update_in_flight=0, nothing_missing=0)
    arrived_in = dict(stream_frame=0, never=0)
    after_draw, waited, oldest_age = [], [], []
    for row in events:
        requested_us = row[0] // 1000
        earlier = [(step, when) for step, when in drawn if when <= requested_us]
        if not earlier:
            at["nothing_missing"] += 1
            continue
        after_draw.append((requested_us - earlier[-1][1]) / 1000)
        unshown = [(step, when) for step, when in earlier
                   if step not in shown or shown[step]["arrived_us"] > requested_us]
        if not unshown:
            at["nothing_missing"] += 1
            continue
        step, when = unshown[0]
        if (requested_us - when) / 1000 < IN_FLIGHT_MS:
            at["update_in_flight"] += 1
            continue
        at["update_missing"] += 1
        oldest_age.append((requested_us - when) / 1000)
        entry = shown.get(step)
        if entry is None:
            arrived_in["never"] += 1
        else:
            arrived_in["stream_frame"] += 1
            waited.append((entry["arrived_us"] - requested_us) / 1000)
    return dict(at_request=at, request_after_draw_ms=after_draw, oldest_missing_draw_before_request_ms=oldest_age,
                missing_update_arrived_after_request_ms=waited, missing_update_arrived_in=arrived_in)


# A picture this soon after a capture request is taken to be its consequence. In the runs of
# 23 Nov 2026 the stream's own frame came 20-50 ms after a request; the capture itself took
# 32-67 ms inside a scroll and up to 253 ms at a window change.
NEXT_PICTURE_MS = 200.0


def pictures_after_requests(events, rows):
    """Whether the first stream picture after each request showed new content (trace version 2).

    Compares the content checksum of the last picture the Host had before the request with that
    of the first one that arrived within NEXT_PICTURE_MS after it, or before the capture
    returned if that took longer. This also judges requests made where no marker is on screen.
    A change that touches none of the checked rows reads as "same". New content after a request
    does not show that the request was needed: it may have arrived anyway.
    """
    found = dict(new_content=0, same_content=0, none=0)
    waits = []
    arrivals = [row[1] for row in rows]
    for event in events:
        requested_ns = event[0]
        window = max(NEXT_PICTURE_MS, (event[1] - requested_ns) / 1e6)
        position = sum(arrival <= requested_ns for arrival in arrivals)
        later = rows[position] if position < len(rows) else None
        if position == 0 or later is None or (later[1] - requested_ns) / 1e6 > window:
            found["none"] += 1
            continue
        found["new_content" if later[4] != rows[position - 1][4] else "same_content"] += 1
        waits.append((later[1] - requested_ns) / 1e6)
    return dict(next_picture=found, next_picture_after_request_ms=waits)


def callbacks_before_requests(events, callbacks):
    """For each request: idle callbacks since the last complete frame, and the silence before it (ms)."""
    idle_counts, silences = [], []
    for event in events:
        earlier = [(arrival, status) for arrival, status in callbacks if arrival <= event[0]]
        if not earlier:
            continue
        count = 0
        for _, status in reversed(earlier):
            if status == 1:
                break
            count += status == 2
        idle_counts.append(count)
        silences.append((event[0] - earlier[-1][0]) / 1e6)
    return dict(idle_callbacks_before_request=idle_counts, silence_before_request_ms=silences)


def _released_by_request(row, shown, times, events, mode):
    """True when a capture request was made between a draw and the arrival of its update."""
    if mode != "on":
        return False
    begin, arrival = times[row["step"]] * 1000, shown[row["step"]]["arrived_us"] * 1000
    return any(event[2] != 5 and begin < event[0] <= arrival for event in events)


def silence_threshold_ms(capture_interval_seconds):
    """The Host watch's threshold: four idle periods plus 10 ms; idle callbacks come no faster than every 12.5 ms."""
    return 4 * max(capture_interval_seconds * 1000, 12.5) + 10


def replay_watch(callbacks, silence_ms=60.0, settle=4):
    """Replay the Host's stream silence rule on recorded callbacks.

    callbacks: [arrival ns, status] with 1 a complete frame and 2 an idle callback. A burst of
    frames ends "settled" when `settle` idle callbacks in cadence follow it (each within half the
    silence of the callback before), and with a decision when no callback arrives for
    `silence_ms` before that. This is the rule alone: the watch's trust, startup grace, spacing
    and ceiling only remove decisions. A silence still open when the record ends is not counted.
    Returns (decision times in ns, number of settled ends).
    """
    silence = round(silence_ms * 1_000_000)
    decisions, settled, armed, idle, last = [], 0, False, 0, 0
    for arrival, status in callbacks:
        if armed and arrival - last >= silence:
            decisions.append(last + silence)
            armed = False
        if status == 1:
            armed, idle, last = True, 0, arrival
        elif status == 2:
            if armed:
                idle = idle + 1 if arrival - last <= silence // 2 else 0
                last = arrival
                if idle >= settle:
                    armed = False
                    settled += 1
        else:
            armed = False
    return decisions, settled


def watch_decisions(callbacks, silence_ms=60.0, settle=4):
    """Decision times (ns) of the replayed rule; see replay_watch."""
    return replay_watch(callbacks, silence_ms, settle)[0]


def _table(value, width):
    return isinstance(value, list) and all(isinstance(row, list) and len(row) == width
                                           and all(type(item) is int and item >= 0 for item in row) for row in value)


def analyze_census(folder):
    """Summary of a session without the fixture: ordinary screen content, callbacks and content checks only."""
    folder = Path(folder)
    markers = json.loads((folder / "host-capture-markers.json").read_text())
    rows, callbacks = markers.get("rows"), markers.get("callbacks")
    if (markers.get("version") != 3 or markers.get("omitted") != 0 or markers.get("omittedCallbacks") != 0
            or not _table(rows, 5) or not _table(callbacks, 2) or len(callbacks) < 2):
        raise ValueError("the Host's capture trace is truncated, malformed or too old for a census")
    host = json.loads((folder / "host-performance.json").read_text())[0]
    settings = json.loads((folder / "probe.json").read_text())
    if markers.get("runID") != settings.get("run") or any(row[3] for row in rows):
        raise ValueError("the Host's capture trace is from another run or holds a repair picture")
    interval = host.get("configuredCaptureIntervalSeconds") or 0
    silence = silence_threshold_ms(interval)
    decisions, settled = replay_watch(callbacks, silence)
    repairs = None
    repair_log = folder / "host-capture-repairs.json"
    if repair_log.is_file():
        events = load_repair_events(repair_log)
        repairs = repair_summary(events, [], {})
        repairs.update(pictures_after_requests(events, rows))
        repairs.update(callbacks_before_requests(events, callbacks))
    return dict(name=folder.name, source="host capture trace, no fixture", census=True,
                minutes=(callbacks[-1][0] - callbacks[0][0]) / 60e9,
                pictures=len(rows), complete_callbacks=sum(status == 1 for _, status in callbacks),
                idle_callbacks=sum(status == 2 for _, status in callbacks),
                burst_ends=dict(settled=settled, silent=len(decisions)), silence_ms=round(silence, 1),
                width=host.get("width"), realtime=host.get("encoderRealTime"),
                capture_interval_fps=round(1 / interval) if interval else None,
                repair_mode=settings.get("repairMode"), repair=repairs is not None, repairs=repairs)


def analyze_probe_run(folder, pause_ms=DEFAULT_PAUSE_MS):
    """Summary of one capture pause probe run, judged from the Host's capture marker trace."""
    folder = Path(folder)
    fixture = json.loads((folder / "fixture-command-trace.json").read_text())
    markers = json.loads((folder / "host-capture-markers.json").read_text())
    if fixture.get("complete") is not True:
        raise ValueError("the fixture did not complete its scroll")
    rows = markers.get("rows")
    columns = {1: 4, 2: 5, 3: 5}.get(markers.get("version"))
    if (columns is None or markers.get("omitted") != 0 or markers.get("runID") != fixture.get("runID")
            or not _table(rows, columns)):
        raise ValueError("the Host's capture trace is truncated, malformed or from another run")
    callbacks = dropped = None
    if markers["version"] == 3:
        callbacks, dropped = markers.get("callbacks"), markers.get("dropped")
        if (markers.get("omittedCallbacks") != 0 or markers.get("omittedDropped") != 0
                or not _table(callbacks, 2) or not _table(dropped, 4)):
            raise ValueError("the Host's capture trace lost callbacks or dropped pictures, or they are malformed")
    drawn = [(row["pixels"] // 3, row["uptimeNs"] // 1000) for row in fixture["drawn"] if row["pixels"] % 3 == 0]
    times = dict(drawn)
    # The Host writes the trace when a capture ends, so it must be the capture that ran through
    # the scroll: begun before the first draw, and still receiving at the draw before the last
    # (the last one itself may be the update the stream withheld).
    if len(drawn) < 2 or not rows or rows[0][1] // 1000 > drawn[0][1] or rows[-1][1] // 1000 < drawn[-2][1]:
        raise ValueError("the Host's capture trace does not cover the scroll")
    shown = shown_at(rows)
    confirmed_at = {step: entry["presented_us"] for step, entry in shown.items()}
    judged = classify_pauses(drawn, confirmed_at, pause_ms)
    # A picture whose marker could not be read (something covered it) hides the step it carried:
    # the step is then first read in a later picture and would pass for a withheld update. Such
    # pictures are counted, and a pause in which one arrived before its step was read is set aside.
    blank = [row[1] // 1000 for row in rows if row[2] == 0 and drawn[0][1] <= row[1] // 1000 <= drawn[-1][1]]
    clear = [row for row in judged
             if not any(times[row["step"]] < arrival < shown[row["step"]]["arrived_us"] for arrival in blank)]
    unreadable, judged = len(judged) - len(clear), clear
    last = final_step(drawn, confirmed_at)
    host = json.loads((folder / "host-performance.json").read_text())[0]
    settings = json.loads((folder / "probe.json").read_text())
    repair_log = folder / "host-capture-repairs.json"
    repairs, events = None, []
    if repair_log.is_file():
        events = load_repair_events(repair_log)
        repairs = repair_summary(events, drawn, confirmed_at)
        repairs.update(requests_in_context(events, drawn, shown))
        if columns == 5:
            repairs.update(pictures_after_requests(events, rows))
        if callbacks is not None:
            repairs.update(callbacks_before_requests(events, callbacks))
    interval = host.get("configuredCaptureIntervalSeconds") or 0
    # "watch": the watch logged its decisions and made no capture request.
    mode = settings.get("repairMode") or ("on" if repairs is not None or settings.get("repair") else "off")
    extra = {}
    if callbacks is not None:
        silence = silence_threshold_ms(interval)
        decisions = watch_decisions(callbacks, silence)
        rule = dict(silence_ms=round(silence, 1), withheld_with_a_decision=0, withheld_without=0,
                    delivered_with_a_decision=0, delivered_without=0, decisions_outside_pauses=0)
        after_draw, inside = [], set()
        for row in judged:
            begin = times[row["step"]] * 1000
            end = begin + round(row["pause_ms"] * 1_000_000)
            found = [index for index, when in enumerate(decisions) if begin <= when < end]
            inside.update(found)
            # Withheld: not delivered before the next draw, or delivered only after a capture request.
            kind = "withheld" if row["lost"] or _released_by_request(row, shown, times, events, mode) else "delivered"
            rule[f"{kind}_with_a_decision" if found else f"{kind}_without"] += 1
            if found and kind == "withheld":
                after_draw.append((decisions[found[0]] - begin) / 1e6)
        rule["decisions_outside_pauses"] = len(decisions) - len(inside)
        # A dropped picture with a marker is compared with the newest step accepted before it.
        # One without a marker cannot be judged this way and is counted apart.
        newer = 0
        accepted = sorted((row[1], row[2]) for row in rows)
        for _, arrival, marker, _ in dropped:
            newest = max([value for when, value in accepted if when <= arrival], default=0)
            newer += marker > newest > 0
        extra = dict(watch_rule=rule, watch_rule_decision_after_draw_ms=after_draw,
                     dropped_pictures=dict(total=len(dropped), without_marker=sum(row[2] == 0 for row in dropped),
                                           newer_than_anything_accepted=newer))
    return dict(extra, name=folder.name, source="host capture trace", pauses=len(judged), lost=sum(row["lost"] for row in judged),
                lost_steps=[row["step"] for row in judged if row["lost"]],
                set_aside_for_host_replacement=None, set_aside_for_unreadable_marker=unreadable,
                pictures_without_marker_in_scroll=len(blank),
                delays_ms=[round(row["delay_ms"], 3) for row in judged],
                arrival_ms=[round((shown[row["step"]]["arrived_us"] - times[row["step"]]) / 1000, 3) for row in judged],
                final_step=last["step"], final_shown=last["shown"],
                width=host.get("width"), realtime=host.get("encoderRealTime"),
                capture_interval_fps=round(1 / interval) if interval else None,
                queue_depth=settings.get("captureQueueDepth"), draw_pause=settings.get("drawPause"),
                repair_mode=mode, repair=mode == "on", repairs=repairs)


def analyze_run(folder, pause_ms=DEFAULT_PAUSE_MS):
    """Summary of one run folder: a probe run, or a guarded run that names its archive in archive-path.txt."""
    folder = Path(folder)
    if (folder / "host-capture-markers.json").is_file():
        if not (folder / "fixture-command-trace.json").is_file():
            return analyze_census(folder)
        return analyze_probe_run(folder, pause_ms)
    archive = Path((folder / "archive-path.txt").read_text().strip())
    fixture = json.loads((folder / "fixture-command-trace.json").read_text())
    drawn = [(row["pixels"] // 3, row["uptimeNs"] // 1000) for row in fixture["drawn"] if row["pixels"] % 3 == 0]
    commands = json.loads((archive / "scroll-command-trace.json").read_text())["commands"]
    confirmed_at = {row["ordinal"]: row["packetTimestampUs"] for row in commands if row.get("packetTimestampUs")}
    samples = json.loads((archive / "host-performance.json").read_text())
    host = samples[0]
    provenance = folder / "provenance.json"
    settings = json.loads(provenance.read_text()) if provenance.is_file() else {}
    judged = classify_pauses(drawn, confirmed_at, pause_ms)
    # A frame the Host itself replaced before encoding is not the stream's loss.
    trace = folder / "host-frame-trace.json"
    windows = replacement_windows(samples, json.loads(trace.read_text())["trace"]["frames"]) if trace.is_file() else None
    set_aside = None
    if windows is not None:
        times = dict(drawn)
        kept = []
        for row in judged:
            start = times[row["step"]] / 1e6 - REPLACEMENT_MARGIN_S
            end = start + row["pause_ms"] / 1000.0 + 2 * REPLACEMENT_MARGIN_S + 0.03
            if not any(low <= end and high >= start for low, high in windows):
                kept.append(row)
        set_aside = len(judged) - len(kept)
        judged = kept
    last = final_step(drawn, confirmed_at)
    repair_log = folder / "host-capture-repairs.json"
    repairs = repair_summary(load_repair_events(repair_log), drawn, confirmed_at) if repair_log.is_file() else None
    interval = host.get("configuredCaptureIntervalSeconds") or 0
    return dict(name=folder.name, pauses=len(judged), lost=sum(row["lost"] for row in judged),
                lost_steps=[row["step"] for row in judged if row["lost"]],
                set_aside_for_host_replacement=set_aside,
                delays_ms=[round(row["delay_ms"], 3) for row in judged],
                final_step=last["step"], final_shown=last["shown"],
                width=host.get("width"), realtime=host.get("encoderRealTime"),
                capture_interval_fps=round(1 / interval) if interval else None,
                queue_depth=settings.get("captureQueueDepth"), draw_pause=settings.get("drawPause"),
                repair=bool(settings.get("captureRepair")) or repairs is not None, repairs=repairs)


def _line(label, rows):
    total, lost = sum(row["pauses"] for row in rows), sum(row["lost"] for row in rows)
    short = sum(not row["final_shown"] for row in rows)
    result = rate(lost, total)
    if result["share"] is None:
        return f"{label}: {len(rows)} runs, no pauses; {short} ended one step short"
    low, high = result["interval"]
    return (f"{label}: {len(rows)} runs, {lost} of {total} last updates before a pause lost "
            f"({100 * result['share']:.1f} %, 95 % interval {100 * low:.1f}-{100 * high:.1f} %); "
            f"{short} of {len(rows)} runs ended one step short")


def _print_repairs(done):
    print(f"    capture requests: {done['requested']}; {done['superseded']} superseded by a stream frame "
          f"({done['stream_released_a_withheld_update']} of them a withheld update the stream then delivered); "
          f"{done['stream_still_silent']} answered with the stream still silent; "
          f"{done['failed']} failed, {done['rejected']} in another format; "
          f"{done['showed_the_step_on_screen']} returned pictures showed the newest drawn step")
    if done["watched_only"] or done["unanswered"]:
        print(f"    {done['watched_only']} decisions were only logged (watch-only mode); {done['unanswered']} requests were never answered")
    for picture in done["pictures"]:
        print(f"    {picture['count']} returned pictures were {picture['width']}x{picture['height']} "
              f"{picture['pixel_format']}, colour tags {'as' if picture['colour_tags_match'] else 'NOT as'} the stream's")
    if "at_request" in done:
        at, where = done["at_request"], done["missing_update_arrived_in"]
        print(f"    when asked: {at['update_missing']} had an update missing, {at['update_in_flight']} had one on its way, "
              f"{at['nothing_missing']} had nothing missing")
        waits = sorted(done["missing_update_arrived_after_request_ms"])
        if waits:
            print(f"    a missing update then reached the Host {waits[len(waits) // 2]:.0f} ms after the request at the median "
                  f"(longest {waits[-1]:.0f} ms), in a stream frame; {where['never']} never arrived")
    if "next_picture" in done:
        after = done["next_picture"]
        print(f"    the first picture after a request showed new content {after['new_content']} times, "
              f"the same content {after['same_content']} times; no picture followed {after['none']} times")
    if "idle_callbacks_before_request" in done:
        counts = done["idle_callbacks_before_request"]
        print(f"    idle callbacks between the last frame and the request: "
              + ", ".join(f"{value}: {counts.count(value)}" for value in sorted(set(counts))))


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("runs", nargs="+", type=Path, help="run folders under .build/real-scroll-renderers")
    parser.add_argument("--pause-ms", type=float, default=DEFAULT_PAUSE_MS, help="shortest gap between draws that counts as a pause")
    parser.add_argument("--json", type=Path, help="also write the per-run summaries to this file")
    options = parser.parse_args(arguments)
    rows = []
    for folder in options.runs:
        try:
            rows.append(analyze_run(folder, options.pause_ms))
        except (OSError, KeyError, ValueError, IndexError, TypeError) as problem:
            print(f"{folder.name}: skipped ({type(problem).__name__}: {problem})", file=sys.stderr)
    censuses = [row for row in rows if row.get("census")]
    rows = [row for row in rows if not row.get("census")]
    for row in rows:
        ending = "" if row["final_shown"] else "  ENDED ONE STEP SHORT"
        print(f"{row['name']}: capture 1/{row['capture_interval_fps']} s, queue depth {row['queue_depth'] or 'default'}, "
              f"{row['lost']} of {row['pauses']} lost{ending}")
        if row.get("pictures_without_marker_in_scroll"):
            print(f"    {row['pictures_without_marker_in_scroll']} pictures inside the scroll had no readable marker; "
                  f"{row['set_aside_for_unreadable_marker']} pauses were set aside for that")
        if row["repairs"]:
            _print_repairs(row["repairs"])
    for row in censuses:
        ends = row["burst_ends"]
        print(f"{row['name']}: census: no fixture, {row['minutes']:.1f} minutes, {row['pictures']} pictures, "
              f"capture 1/{row['capture_interval_fps']} s")
        print(f"    {ends['settled'] + ends['silent']} bursts of screen updates ended: {ends['settled']} with an idle tail, "
              f"{ends['silent']} in silence (the watch rule would decide)")
        if row["repairs"]:
            _print_repairs(row["repairs"])
    groups = {}
    for row in rows:
        mode = row.get("repair_mode") or ("on" if row["repair"] else "off")
        groups.setdefault((row["capture_interval_fps"], row["queue_depth"], mode), []).append(row)
    for (fps, depth, mode), members in sorted(groups.items(), key=lambda item: str(item[0])):
        label = (f"capture 1/{fps} s, queue depth {depth or 'default'}"
                 + {"on": ", repair on", "watch": ", decisions logged only"}.get(mode, ""))
        print(_line(label, members))
        replayed = [row["watch_rule"] for row in members if "watch_rule" in row]
        if replayed:
            total = {key: sum(rule[key] for rule in replayed) for key in replayed[0] if key != "silence_ms"}
            share = "" if len(replayed) == len(members) else f" ({len(replayed)} of these {len(members)} runs recorded its callbacks)"
            print(f"    the watch rule, replayed on the recorded callbacks (silence {replayed[0]['silence_ms']:.0f} ms): "
                  f"a decision in {total['withheld_with_a_decision']} of "
                  f"{total['withheld_with_a_decision'] + total['withheld_without']} withheld pauses and in "
                  f"{total['delivered_with_a_decision']} of {total['delivered_with_a_decision'] + total['delivered_without']} "
                  f"delivered ones; {total['decisions_outside_pauses']} decisions outside pauses{share}")
            dropped = [row["dropped_pictures"] for row in members if "dropped_pictures" in row]
            newer = sum(item["newer_than_anything_accepted"] for item in dropped)
            blank = sum(item["without_marker"] for item in dropped)
            print(f"    stream pictures dropped as older: {sum(item['total'] for item in dropped)}"
                  + (f" ({blank} without a marker, which cannot be judged)" if blank else "")
                  + (f", {newer} OF THEM SHOWED A NEWER STEP THAN ANY ACCEPTED PICTURE" if newer else ""))
    if options.json:
        lost, total = sum(row["lost"] for row in rows), sum(row["pauses"] for row in rows)
        options.json.write_text(json.dumps(dict(
            version=1, pause_ms=options.pause_ms, runs=rows, censuses=censuses,
            total=dict(runs=len(rows), pauses=total, lost=lost, rate=rate(lost, total),
                       runs_ending_short=sum(not row["final_shown"] for row in rows))), indent=1) + "\n")
    return 0 if rows or censuses else 1


if __name__ == "__main__":
    sys.exit(main())

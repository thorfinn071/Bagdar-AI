"""Summarize resolution trials from Bagdar Field Logging JSONL files."""

import argparse
from bisect import bisect_right
from collections import defaultdict
import json
import math
from pathlib import Path
from statistics import median


FEEDBACK_CLOCK = 'dart_feedback_elapsed'

# The app reopens the camera at this preset while it reads text; those frames
# and windows are not part of the navigation preset under trial.
READING_PRESET = 'high'


def event_data(entry, line):
    data = entry.get('data')
    if not isinstance(data, dict):
        raise ValueError(f'line {line}: {entry["event"]} requires a data object')
    return data


def feedback_point(data, line):
    at_us = data.get('at_us')
    if type(at_us) is not int or at_us < 0:
        raise ValueError(f'line {line}: invalid feedback timestamp')
    return at_us, line


def number(value):
    if type(value) in (int, float) and math.isfinite(value) and value >= 0:
        return value
    return None


def valid_median(values):
    samples = [sample for value in values if (sample := number(value)) is not None]
    return median(samples) if samples else None


def perception_summary(windows):
    def stage_p95(window, stage):
        stages = window.get('stages')
        if not isinstance(stages, dict):
            return None
        measured = stages.get(stage)
        return measured.get('p95Ms') if isinstance(measured, dict) else None

    blur = callbacks = measured_windows = 0
    for window in windows:
        counts = window.get('counts')
        if not isinstance(counts, dict):
            continue
        skipped = counts.get('skippedBlur')
        seen = counts.get('cameraCallbacks')
        if type(skipped) is int and type(seen) is int and 0 <= skipped <= seen:
            blur += skipped
            callbacks += seen
            measured_windows += 1

    return {
        'windows_used': len(windows),
        'median_fps': {
            metric: valid_median(window.get(field) for window in windows)
            for metric, field in (
                ('camera_callbacks', 'cameraCallbackFps'),
                ('accepted_yolo', 'acceptedYoloFps'),
                ('accepted_depth', 'acceptedDepthFps'),
            )
        },
        'median_window_p95_ms': {
            stage: valid_median(stage_p95(window, stage) for window in windows)
            for stage in ('callbackToYoloTracks', 'callbackToDepthDecision')
        },
        'blur_drops': {
            'measured_windows': measured_windows,
            'skipped': blur,
            'camera_callbacks': callbacks,
            'fraction': blur / callbacks if callbacks else None,
        },
    }


def speech_summary(dispatches, starts, commands):
    first_start = {}
    unmatched = repeats = 0
    for action_id, points in starts.items():
        boundaries = sorted(dispatches.get(action_id, []))
        for start in sorted(points):
            index = bisect_right(boundaries, start) - 1
            if index < 0:
                unmatched += 1
                continue
            dispatch = boundaries[index]
            if dispatch in first_start:
                repeats += 1
            else:
                first_start[dispatch] = start

    durations_ms = sorted(
        (start[0] - dispatch[0]) / 1000 for dispatch, start in first_start.items()
    )
    by_source = defaultdict(lambda: {'commands_logged': 0, 'commands_with_start': 0})
    for point, command in commands.items():
        counts = by_source[command['source']]
        counts['commands_logged'] += 1
        counts['commands_with_start'] += int(point in first_start)
    return {
        'commands_logged': len(commands),
        'commands_with_start': len(first_start),
        'commands_without_start': [
            {**command, 'dispatch_at_us': point[0]}
            for point, command in commands.items()
            if point not in first_start
        ],
        'by_source': dict(by_source),
        'additional_starts_for_matched_commands': repeats,
        'starts_without_dispatch': unmatched,
        'dispatch_to_software_start_ms': {
            'median': median(durations_ms) if durations_ms else None,
            'p95': durations_ms[math.ceil(len(durations_ms) * 0.95) - 1]
            if durations_ms else None,
        },
    }


def summarize(lines, preset, skip_windows=0):
    dispatches = defaultdict(list)
    starts = defaultdict(list)
    commands = {}
    sizes = set()
    windows = []
    reading_windows = 0
    seen_session = False

    def record_size(data, line):
        """Record a navigation frame size; False for a reading-preset record."""
        observed_preset = data.get('requestedPreset')
        if observed_preset == READING_PRESET:
            return False
        if observed_preset is not None and observed_preset != preset:
            raise ValueError(f'line {line}: expected preset {preset}, found {observed_preset}')
        width, height = data.get('width'), data.get('height')
        if type(width) is int and type(height) is int and width > 0 and height > 0:
            sizes.add((width, height))
        return True

    for line, raw in enumerate(lines, 1):
        if not raw.strip():
            continue
        try:
            entry = json.loads(raw)
        except json.JSONDecodeError as error:
            raise ValueError(f'line {line}: invalid JSON ({error.msg})') from error
        if not isinstance(entry, dict) or not isinstance(entry.get('event'), str):
            raise ValueError(f'line {line}: missing event name')
        event = entry['event']
        if event == 'session_start':
            if seen_session:
                raise ValueError(f'line {line}: input contains more than one logging session')
            seen_session = True
        elif event == 'camera_frame_dimensions':
            record_size(event_data(entry, line), line)
        elif event == 'perception_performance_window':
            data = event_data(entry, line)
            camera_input = data.get('cameraInput')
            if isinstance(camera_input, dict) and not record_size(camera_input, line):
                reading_windows += 1
                continue
            windows.append(data)
        elif event == 'feedback_command_dispatch':
            data = event_data(entry, line)
            action_id = data.get('action_id')
            if not isinstance(action_id, str) or not action_id:
                raise ValueError(f'line {line}: missing feedback action_id')
            if data.get('clock') != FEEDBACK_CLOCK:
                raise ValueError(f'line {line}: unexpected feedback clock')
            point = feedback_point(data, line)
            dispatches[action_id].append(point)
            source = data.get('source')
            commands[point] = {
                'action_id': action_id,
                'source': source if isinstance(source, str) else 'unknown',
                'speech_key': data.get('speech_key'),
            }
        elif event == 'tts_delivery':
            data = event_data(entry, line)
            action_id = data.get('action_id')
            if (data.get('milestone') == 'start' and data.get('clock') == FEEDBACK_CLOCK
                    and isinstance(action_id, str) and action_id):
                starts[action_id].append(feedback_point(data, line))

    return {
        'frame_sizes': [{'width': width, 'height': height} for width, height in sorted(sizes)],
        'initial_perception_windows_skipped': min(skip_windows, len(windows)),
        'reading_windows_excluded': reading_windows,
        'perception': perception_summary(windows[skip_windows:]),
        'speech': speech_summary(dispatches, starts, commands),
    }


def compare_dimensions(low, medium):
    if not low or not medium:
        return 'missing_dimensions'
    if len(low) != 1 or len(medium) != 1:
        return 'mixed_dimensions'
    return 'same_dimensions' if low == medium else 'different_dimensions'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--low', type=Path, help='low session JSONL file')
    parser.add_argument('--medium', type=Path, help='medium session JSONL file')
    parser.add_argument('--skip-windows', type=int, default=0,
                        help='initial performance windows to omit in each file')
    args = parser.parse_args()
    if not args.low and not args.medium:
        parser.error('provide --low, --medium, or both')
    if args.skip_windows < 0:
        parser.error('--skip-windows must be non-negative')

    summaries = {}
    for preset, path in (('low', args.low), ('medium', args.medium)):
        if path is None:
            continue
        try:
            with path.open(encoding='utf-8-sig') as log:
                summaries[preset] = summarize(log, preset, args.skip_windows)
        except (OSError, ValueError) as error:
            parser.error(f'{path}: {error}')

    report = {'sessions': summaries}
    if len(summaries) == 2:
        report['frame_comparison'] = compare_dimensions(
            summaries['low']['frame_sizes'], summaries['medium']['frame_sizes']
        )
    print(json.dumps(report, indent=2, ensure_ascii=False))


if __name__ == '__main__':
    main()

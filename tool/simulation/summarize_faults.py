"""Line up what the app told the user against a fault corpus's schedule.

    python -B tool/simulation/summarize_faults.py output/simulation-lab/fault-v1

Reads schedule.json (build_fault_corpus.py) and the collected app report
(app-reports/run-<sequence>.json), and writes summary.md and summary.json
next to them. Messages are commands the arbiter admitted for output
(`feedback_dispatch`), not confirmed playback. Emulator results are not
physical-device evidence.

A report for a different clip is refused, and so is one where the app did
not play the whole clip, unless --partial is given.
"""
from __future__ import annotations

import argparse
import json
from collections import Counter
from pathlib import Path


def segment_at(segments, t):
    for s in segments:
        if s['startS'] <= t < s['endS']:
            return s
    return None


def summarize(corpus: Path, partial: bool = False) -> dict:
    schedule = json.loads((corpus / 'schedule.json').read_text(encoding='utf-8'))
    report_path = corpus / 'app-reports' / f"run-{schedule['sequenceId']}.json"
    report = json.loads(report_path.read_text(encoding='utf-8'))
    if (report.get('sequenceId') != schedule['sequenceId']
            or report.get('manifestSha256') != schedule['runtimeManifestSha256']):
        raise ValueError(f'{report_path} is for a different clip than schedule.json')
    if report.get('completedInput') is not True and not partial:
        raise ValueError(f'{report_path}: the app did not play the whole clip (pass --partial)')
    segments = schedule['segments']
    events = report['events']
    fps = schedule['fps']
    # The emulator falls behind the clip, so each segment starts, for the app,
    # when its first frame is delivered (or, in a stall, would have been).
    reached = {}
    for e in events:
        if e['type'] in ('frame_delivered', 'frame_dropped') and 'frameId' in e:
            scheduled = (e['frameId'] - 1) / fps
            seg = segment_at(segments, scheduled)
            key = (seg['startS'], seg['segment'])
            reached.setdefault(key, e['elapsedUs'] / 1e6)
    per = []
    for s in segments:
        start = reached.get((s['startS'], s['segment']))
        per.append({**s, 'appStartS': None if start is None else round(start, 2),
                    'messages': [], 'transitions': [], 'counts': Counter()})
    for i, s in enumerate(per):
        following = [p['appStartS'] for p in per[i + 1:] if p['appStartS'] is not None]
        s['appEndS'] = following[0] if following else float('inf')
    timeline = []

    def app_segment(t):
        for s in per:
            if s['appStartS'] is not None and s['appStartS'] <= t < s['appEndS']:
                return s
        return None

    for e in events:
        t = e['elapsedUs'] / 1e6
        seg = app_segment(t)
        if seg is None:
            continue
        kind = e['type']
        if kind == 'feedback_dispatch':
            seg['messages'].append((round(t - seg['appStartS'], 2), e['speechKey'], e['source']))
            timeline.append((round(t, 2), seg['segment'], 'says', e['speechKey'], e['source']))
        elif kind == 'observation_transition':
            seg['transitions'].append((round(t - seg['appStartS'], 2), e['source'], e['to'], e['reason']))
            timeline.append((round(t, 2), seg['segment'], 'state',
                             f"{e['source']} -> {e['to']}", e['reason']))
        elif kind == 'quality_skip':
            seg['counts'][f"rejected:{e.get('reason')}"] += 1
        elif kind in ('depth_result', 'yolo_result', 'frame_dropped'):
            seg['counts'][kind] += 1
    out = {
        'sequenceId': schedule['sequenceId'],
        'runId': report.get('runId'),
        'completedInput': report.get('completedInput'),
        'manifestSha256': report.get('manifestSha256'),
        'scheduleManifestSha256': schedule['runtimeManifestSha256'],
        'scope': 'emulator, actual app, injected faults on a recorded dev walk',
        'segments': [{k: (dict(v) if isinstance(v, Counter) else None if v == float('inf') else v)
                      for k, v in s.items()} for s in per],
        'timeline': timeline,
    }
    lines = [
        f"# Fault run `{schedule['sequenceId']}`",
        '',
        f"Run `{out['runId']}`; manifest `{out['manifestSha256'][:12]}` matches schedule.json; "
        f"whole clip played: {out['completedInput']}. Emulator, not a phone.",
        '',
        'Times in the table are seconds after the first frame of a segment reached the app; the emulator',
        'ran behind the clip, so the app saw each segment later than the clip time.',
        '',
        '| Segment | Clip time (s) | Reached the app at (s) | What the app said (s after it reached the app) | Depth results | Rejected frames |',
        '| --- | --- | --- | --- | --- | --- |',
    ]
    for s in out['segments']:
        if s['appStartS'] is None:
            lines.append(f"| {s['segment']} | {s['startS']:.0f}-{s['endS']:.0f} | never | - | - | - |")
            continue
        said = '; '.join(f'{k} ({t})' for t, k, _ in s['messages']) or 'nothing'
        rejected = ', '.join(f"{k.split(':', 1)[1]} {v}" for k, v in s['counts'].items()
                             if k.startswith('rejected:')) or '0'
        lines.append(f"| {s['segment']} | {s['startS']:.0f}-{s['endS']:.0f} | {s['appStartS']} | {said} | "
                     f"{s['counts'].get('depth_result', 0)} | {rejected} |")
    lines += ['', '## Timeline', '', '| t (s) | Segment | Event | Detail | |', '| --- | --- | --- | --- | --- |']
    lines += [f'| {t} | {seg} | {kind} | {a} | {b} |' for t, seg, kind, a, b in timeline]
    (corpus / 'summary.md').write_text('\n'.join(lines) + '\n', encoding='utf-8')
    (corpus / 'summary.json').write_text(json.dumps(out, indent=1) + '\n', encoding='utf-8')
    return out


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('corpus', type=Path)
    p.add_argument('--partial', action='store_true', help='summarize a run that stopped early')
    a = p.parse_args()
    result = summarize(a.corpus, a.partial)
    for s in result['segments']:
        print(s['segment'], s['startS'], s['endS'], [m[:2] for m in s['messages']])

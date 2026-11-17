"""Read sealed replay evidence without changing a run or its acceptance verdict."""
from __future__ import annotations

import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path

from continuity_probe import matches
from continuity_v2 import validate_identity


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def stats(values):
    values = sorted(values)
    if not values:
        return {'count': 0, 'median': None, 'p95': None, 'maximum': None}
    middle = len(values) // 2
    median = values[middle] if len(values) % 2 else (values[middle - 1] + values[middle]) / 2
    return {'count': len(values), 'median': median,
            'p95': values[math.ceil(len(values) * .95) - 1], 'maximum': values[-1]}


def summarize(receipt, disposal):
    events = receipt['events']
    last = -1
    for event in events:
        elapsed = event['elapsedUs']
        if type(elapsed) is not int or elapsed < 0 or elapsed < last:
            raise ValueError('Event clocks must be nonnegative and ordered')
        last = elapsed
    frames = [e for e in events if e['type'] == 'frame_delivered']
    for frame in frames:
        if type(frame['deliveryAgeUs']) is not int or frame['deliveryAgeUs'] < 0:
            raise ValueError('Invalid delivery age')
    pauses = [e['elapsedUs'] for e in events if e['type'] == 'playback_paused']
    first_pause = min(pauses) if pauses else None
    before = [f for f in frames if first_pause is None or f['elapsedUs'] < first_pause]
    after = [f for f in frames if first_pause is not None and f['elapsedUs'] >= first_pause]
    timing_fields = ('modelReadUs', 'previewReadUs', 'bufferResidenceUs', 'previewUpdated')
    timing_present = bool(frames) and all(all(k in f for k in timing_fields) for f in frames)
    if timing_present:
        for frame in frames:
            if (type(frame['previewUpdated']) is not bool or any(
                    type(frame[k]) is not int or frame[k] < 0 for k in timing_fields[:3])):
                raise ValueError('Invalid frame timing')
    resources = [e for e in events if e['type'] == 'resource_sample']
    diagnostics = receipt.get('diagnostics', {})
    return {
        'sequenceId': receipt['sequenceId'],
        'completedInput': receipt.get('completedInput'),
        'omittedEvents': diagnostics.get('omittedEvents'),
        'firstPlaybackPauseUs': first_pause,
        'deliveryAgeUs': stats([f['deliveryAgeUs'] for f in frames]),
        'beforeFirstPauseDeliveryAgeUs': stats([f['deliveryAgeUs'] for f in before]),
        'afterFirstPauseDeliveryAgeUs': stats([f['deliveryAgeUs'] for f in after]),
        'frameReadTimingAvailable': timing_present,
        'modelReadUs': stats([f['modelReadUs'] for f in frames]) if timing_present else None,
        'previewReadUs': stats([f['previewReadUs'] for f in frames if f['previewUpdated']]) if timing_present else None,
        'bufferResidenceUs': stats([f['bufferResidenceUs'] for f in frames]) if timing_present else None,
        'verifiedReadTiming': diagnostics.get('stream', {}).get('verifiedReadTiming'),
        'callbackInvocationTiming': diagnostics.get('callbackInvocationTiming'),
        'previewNotifications': diagnostics.get('previewNotifications'),
        'qualitySkips': dict(Counter(e['reason'] for e in events if e['type'] == 'quality_skip')),
        'schedulerRejections': dict(Counter(e['reason'] for e in events
                                           if e['type'] == 'perception_acceptance' and not e['accepted'])),
        'rssBytes': {
            'samples': len(resources),
            'first': resources[0]['currentRssBytes'] if resources else None,
            'last': resources[-1]['currentRssBytes'] if resources else None,
            'maximum': max((e['currentRssBytes'] for e in resources), default=None),
            'afterDisposal': disposal.get('currentRssBytes'),
        },
    }


def diagnose(root):
    root = Path(root).resolve()
    _, manifest, provenance = validate_identity(root)
    seal_path = root / 'seal.json'
    seal = json.loads(seal_path.read_bytes())
    files = seal['files']
    for relative, expected in files.items():
        path = (root / relative).resolve()
        if not path.is_relative_to(root) or digest(path) != expected:
            raise ValueError('Changed or escaped sealed evidence: ' + relative)
    required = {'runtime/manifest.json', 'runtime/control.json', 'protocol.json',
                'provenance.json', 'continuity-v2-evaluation.json'}
    for sequence in manifest['sequences']:
        name = f'app-reports/run-{sequence["id"]}.json'
        required.update((name, name + '.disposal.json'))
    if not required.issubset(files):
        raise ValueError('Seal does not bind required evidence')
    evaluation = json.loads((root / 'continuity-v2-evaluation.json').read_bytes())
    run_id = evaluation['runId']
    identity = provenance['runtimeManifestSha256']
    if not matches(evaluation, run_id, identity):
        raise ValueError('Foreign evaluation')
    control = json.loads((root / 'runtime/control.json').read_bytes())
    if control['runId'] != run_id:
        raise ValueError('Foreign control')
    rows = []
    for sequence in manifest['sequences']:
        path = root / f'app-reports/run-{sequence["id"]}.json'
        receipt = json.loads(path.read_bytes())
        disposal = json.loads(Path(str(path) + '.disposal.json').read_bytes())
        if not all(matches(v, run_id, identity, sequence['id']) for v in (receipt, disposal)):
            raise ValueError('Foreign episode evidence')
        rows.append(summarize(receipt, disposal))
    return {
        'schemaVersion': 1, 'promotionAllowed': False,
        'runId': run_id, 'manifestSha256': identity,
        'sealSha256': digest(seal_path), 'analyzerSha256': digest(__file__),
        'recordedSoftwareProbeChecksPassed': evaluation['softwareProbeChecksPassed'],
        'episodes': rows,
        'scope': 'Sealed emulator/replay diagnostic, not a new acceptance verdict. Post-pause cohorts include recovery. '
                 'Read wall time includes IO, verification and scheduling. Read-ahead and startup residence overlap the source clock; '
                 'these are not additive parts of delivery age. Callback invocation is not inference duration. '
                 'RSS does not prove leaks or leak freedom. Missing timing stays unavailable. '
                 'No physical camera, audible output, TalkBack, phone thermal or walking evidence.',
    }


def write_report(root, target):
    root, target = Path(root).resolve(), Path(target).resolve()
    if target.is_relative_to(root):
        raise ValueError('Write diagnostics outside the sealed run')
    report = diagnose(root)
    target.parent.mkdir(parents=True, exist_ok=True)
    with target.open('x', encoding='utf-8') as output:
        json.dump(report, output, indent=2)
        output.write('\n')
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('target', type=Path)
    args = parser.parse_args()
    result = write_report(args.root, args.target)
    print(json.dumps({'runId': result['runId'], 'episodes': len(result['episodes'])}))

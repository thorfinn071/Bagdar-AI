"""Validate the complete frozen comparison, preserving uncertainty and failures."""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import hashlib
import itertools
import json
import math
from pathlib import Path

STATES = {'noiseDominated', 'insufficientStructure', 'blurSuspected', 'structured', 'unknown'}
SOURCES = {
    'lib/research/image_quality_observer_v2.dart', 'lib/research/image_quality_observer.dart',
    'lib/utils/blur_detector.dart', 'tool/simulation/quality_observer_v2_benchmark.dart',
    'tool/simulation/build_observer_v2_corpus.py', 'tool/simulation/summarize_observer_v2.py',
    'tool/simulation/quality_protocol_v1.json', 'tool/simulation/quality_observer_protocol_v1.json',
}


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def load(path):
    return json.loads(Path(path).read_bytes())


def quantile(values, fraction):
    return sorted(values)[max(0, math.ceil(len(values)*fraction)-1)] if values else None


def finite_tree(value):
    if isinstance(value, float) and not math.isfinite(value):
        raise ValueError('Nonfinite metric')
    if isinstance(value, dict):
        for child in value.values(): finite_tree(child)
    if isinstance(value, list):
        for child in value: finite_tree(child)


def checked(root):
    root = Path(root).resolve()
    m, r, p, attempt = (load(root/name) for name in ('manifest.json', 'results.json', 'protocol.json', 'attempt.json'))
    if (m['schemaVersion'] != 2 or r['schemaVersion'] != 2 or
            m['promotionAllowed'] is not False or r['promotionAllowed'] is not False or p['promotionAllowed'] is not False or
            m['split'] not in ('development', 'holdout') or
            r['manifestSha256'] != digest(root/'manifest.json') or
            m['protocolSha256'] != digest(root/'protocol.json') or r['protocolSha256'] != m['protocolSha256'] or
            r['frozenSources'] != m['frozenSources'] or set(m['frozenSources']) != SOURCES or
            any(attempt[k] != r[k] for k in r if k != 'images')):
        raise ValueError('Foreign manifest/protocol/source/attempt')
    for path, expected in m['frozenSources'].items():
        if digest(root/'frozen'/path) != expected:
            raise ValueError('Changed frozen source')
    reference = {row['id']: row for row in m['images']}
    results = {row['input']['id']: row for row in r['images']}
    if not reference or len(reference) != len(m['images']) or len(results) != len(r['images']) or set(reference) != set(results):
        raise ValueError('Missing/duplicate/foreign row')
    partial = [json.loads(line) for line in (root/'partial-results.jsonl').read_text(encoding='utf-8').splitlines()]
    if partial != r['images']:
        raise ValueError('Partial/final receipt mismatch')
    combinations = set()
    diagnostic_keys = set()
    for identifier, source in reference.items():
        row = results[identifier]
        if source != row['input']:
            raise ValueError('Changed image metadata')
        path = (root/source['asset']['path']).resolve()
        if not path.is_relative_to(root) or digest(path) != source['asset']['sha256'] or path.stat().st_size != source['rowStride']*source['height']:
            raise ValueError('Changed/unsafe image')
        finite_tree(row)
        for observer in ('v1', 'v2'):
            o = row[observer]
            if o['evidence'] not in STATES or o['promotionAllowed'] is not False:
                raise ValueError('Invalid observation')
        if row['v2']['canAuthorizeMovement'] is not False:
            raise ValueError('Movement policy changed')
        if any(type(row[k]) is not int or row[k] < 0 for k in ('v1ElapsedUs', 'v2ElapsedUs')):
            raise ValueError('Invalid timing')
        if any(type(row[k]) is not bool for k in ('productionRejected', 'denseRejected')):
            raise ValueError('Invalid comparator')
        if source['split'] == 'diagnostic':
            if m['split'] != 'holdout': raise ValueError('Unexpected diagnostic split')
            if source['family'] == 'phase-checker':
                key = ('phase',source['width'],source['height'],source['cell'],source['phaseX'],source['phaseY'])
            elif source['family'] == 'flat':
                key = ('flat',source['width'],source['height'],source['condition'])
            else: raise ValueError('Unknown diagnostic')
            if key in diagnostic_keys: raise ValueError('Duplicate diagnostic')
            diagnostic_keys.add(key)
        else:
            key = (source['family'],source['seed'],source['width'],source['height'],source['contrast'],source['condition'])
            if source['split'] != m['split'] or key in combinations:
                raise ValueError('Duplicate or foreign condition')
            combinations.add(key)
            condition = next(c for c in p['conditions'] if c['id'] == source['condition'])
            if source['transform'] != condition: raise ValueError('Changed transform label')
    split = p['splits'][m['split']]
    expected = {(f,s,w,h,c,t['id']) for f,s,(w,h),c,t in itertools.product(
        split['families'], split['seeds'], p['sizes'], p['contrasts'], p['conditions'])}
    if combinations != expected: raise ValueError('Incomplete experimental matrix')
    expected_diagnostics = set()
    if m['split'] == 'holdout':
        for w,h in p['sizes']:
            expected_diagnostics.update(('phase',w,h,cell,x,y) for cell,x,y in itertools.product(p['phaseCells'],p['phaseOffsets'],p['phaseOffsets']))
            expected_diagnostics.update(('flat',w,h,c) for c in ('flat','clipped-black','clipped-white','white','shot','correlated-s1','correlated-s3','correlated-s7'))
    if diagnostic_keys != expected_diagnostics: raise ValueError('Incomplete diagnostic matrix')
    return m,r,p


def summarize(root):
    root = Path(root)
    if (root/'summary.json').exists() or (root/'report.md').exists():
        raise FileExistsError('Preserve existing summaries')
    m,result,p = checked(root)
    rows = result['images']
    def stats(items):
        return {'images':len(items), 'productionAccepted':sum(not r['productionRejected'] for r in items),
                'v1States':dict(Counter(r['v1']['evidence'] for r in items)),
                'v2States':dict(Counter(r['v2']['evidence'] for r in items)),
                'v2Reasons':dict(Counter(r['v2']['reason'] for r in items)),
                'v1ToV2':dict(Counter(r['v1']['evidence']+' -> '+r['v2']['evidence'] for r in items)),
                'v1StructuredLost':sum(r['v1']['evidence']=='structured' and r['v2']['evidence']!='structured' for r in items)}
    groups, families, timing, bases, controls = (defaultdict(list) for _ in range(5))
    for row in rows:
        a = row['input']
        timing[(a['width'],a['height'],a['condition'])].append(row)
        if a['split'] == 'diagnostic':
            key = f"phase-cell-{a['cell']}-{a['width']}x{a['height']}" if a['family']=='phase-checker' else f"flat-{a['condition']}"
            controls[key].append(row)
        else:
            groups[a['condition']].append(row)
            families[(a['family'],a['condition'])].append(row)
            bases[a['baseId']].append(row)
    pairs = []
    for base, items in bases.items():
        by_condition = {r['input']['condition']:r for r in items}
        for c in p['conditions']:
            if 'pairedWith' not in c: continue
            plain, noisy = by_condition[c['pairedWith']], by_condition[c['id']]
            pairs.append({'baseId':base,'condition':c['id'],
                          'productionMasking':plain['productionRejected'] and not noisy['productionRejected'],
                          'plainV1':plain['v1']['evidence'],'noisyV1':noisy['v1']['evidence'],
                          'plainV2':plain['v2']['evidence'],'noisyV2':noisy['v2']['evidence']})
    costs = []
    for (w,h,c), items in timing.items():
        costs.append({'width':w,'height':h,'condition':c,'samples':len(items),
                      **{f'{v}P{percent}Us':quantile([r[f'{v}ElapsedUs'] for r in items],percent/100)
                         for v in ('v1','v2') for percent in (50,95)},
                      'v2MaximumUs':max(r['v2ElapsedUs'] for r in items)})
    sharp = groups['sharp']
    sparse = [r for r in sharp if r['input']['family'].startswith('sparse-')]
    fraction = lambda items: sum(r['v2']['evidence']=='structured' for r in items)/len(items) if items else 0
    severe = [c['id'] for c in p['conditions'] if c.get('noise','none') != 'none' and
              (c.get('blur',0) >= 6 or c.get('motion',1) >= 17)]
    criteria = {
        'zeroStructuredEachSevereNoisyCondition': all(sum(r['v2']['evidence']=='structured' for r in groups[c]) <= p['screening']['maximumStructuredPerSevereNoisyCondition'] for c in severe),
        'improvesAtLeastOneCorrelatedCondition': any(sum(r['v2']['evidence']=='structured' for r in groups[c]) < sum(r['v1']['evidence']=='structured' for r in groups[c]) for c in severe if 'correlated' in c),
        'sharpCoverage': fraction(sharp) >= p['screening']['minimumSharpStructuredFraction'],
        'sparseSharpCoverage': fraction(sparse) >= p['screening']['minimumSharpStructuredFraction'],
        'noStructuredFlatNoiseControls': bool(controls) and all(r['v2']['evidence']!='structured' for key,items in controls.items() if key.startswith('flat-') for r in items),
        'desktopCost': bool([c for c in costs if (c['width'],c['height'])==(320,480)]) and all(c['v2P95Us'] < p['screening']['maximumDesktopP95Us320x480'] for c in costs if (c['width'],c['height'])==(320,480)),
    }
    verdict = ('promising_research_only' if all(criteria.values()) else 'rejected_research_candidate') if m['split']=='holdout' else 'development_only'
    summary = {'schemaVersion':2,'promotionAllowed':False,'canAuthorizeMovement':False,
               'split':m['split'],'images':len(rows),'manifestSha256':digest(root/'manifest.json'),
               'resultsSha256':digest(root/'results.json'),'protocolSha256':m['protocolSha256'],
               'frozenSources':m['frozenSources'],'criteria':criteria,'verdict':verdict,
               'sharpStructuredFraction':fraction(sharp),'sparseSharpStructuredFraction':fraction(sparse),
               'conditions':{c:stats(items) for c,items in groups.items()},
               'families':[{"family":f,"condition":c,**stats(items)} for (f,c),items in families.items()],
               'controls':{c:stats(items) for c,items in controls.items()},'pairs':pairs,'costByConditionAndSize':costs,
               'timingScope':result['timingScope'],'physicalDeviceValidation':'not_run','modelCorrectness':'not_established'}
    finite_tree(summary)
    lines = ['# Quality observer v2 comparison', '', f"Split: {m['split']}; {len(rows)} images; verdict: **{verdict}**.", '',
             'Frozen candidate: `'+m['frozenSources']['lib/research/image_quality_observer_v2.dart']+'`.',
             'All comparators use the same pixels. No state grants admission or movement.', '',
             '| Condition | N | Production admits | V1 states | V2 states |', '|---|---:|---:|---|---|']
    for c,items in groups.items():
        s=stats(items)
        lines.append(f"| {c} | {s['images']} | {s['productionAccepted']} | {s['v1States']} | {s['v2States']} |")
    lines += ['', '## Screening criteria', ''] + [f'- {k}: {v}' for k,v in criteria.items()]
    lines += ['', f'Sharp structured fraction: {fraction(sharp):.3f}; sparse sharp: {fraction(sparse):.3f}.', '',
              '## Diagnostics', '']
    for c,items in controls.items(): lines.append(f'- {c}: {stats(items)}')
    lines += ['', '## Cost by condition and size', '', result['timingScope'], '']
    for c in costs: lines.append(f"- {c['width']}x{c['height']} {c['condition']}: v2 p50 {c['v2P50Us']} / p95 {c['v2P95Us']} us, maximum {c['v2MaximumUs']} us ({c['samples']} samples).")
    lines += ['', '## Limits', '',
              'Unknown, noise-dominated and insufficient structure are not successful blur classifications. '
              'Concentrated profiles do not establish absence of blur elsewhere or in an unobservable direction. '
              'Tile variation can confuse real texture and noise. These are synthetic optical manipulations, '
              'not independently labelled physical scenes. No pooled accuracy, model usefulness, Android latency, '
              'audio, TalkBack or walking claim. Production filtering is unchanged. See summary.json for every '
              'family, paired transition, reason and sharp-evidence loss.', '']
    with (root/'summary.json').open('x',encoding='utf-8',newline='\n') as file:
        json.dump(summary,file,indent=2,allow_nan=False); file.write('\n')
    with (root/'report.md').open('x',encoding='utf-8',newline='\n') as file: file.write('\n'.join(lines))
    print(json.dumps({k:summary[k] for k in ('split','images','verdict','criteria','sharpStructuredFraction','sparseSharpStructuredFraction')},indent=2))
    return summary


def seal(root):
    root=Path(root)
    checked(root)
    summary=load(root/'summary.json')
    if summary['resultsSha256'] != digest(root/'results.json') or summary['manifestSha256'] != digest(root/'manifest.json'):
        raise ValueError('Foreign summary')
    target=root/'seal.json'
    if target.exists(): raise FileExistsError('Preserve evidence seal')
    paths=sorted(path for path in root.rglob('*') if path.is_file())
    receipt={'schemaVersion':2,'promotionAllowed':False,'verdict':summary['verdict'],
             'files':{path.relative_to(root).as_posix():digest(path) for path in paths}}
    with target.open('x',encoding='utf-8',newline='\n') as file:
        json.dump(receipt,file,indent=2,allow_nan=False); file.write('\n')
    print(f'V2_SEAL {len(paths)} files; {target}')
    return receipt


if __name__ == '__main__':
    parser=argparse.ArgumentParser(); parser.add_argument('root',type=Path)
    parser.add_argument('--seal',action='store_true')
    args=parser.parse_args()
    seal(args.root) if args.seal else summarize(args.root)

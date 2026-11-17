"""V2 independent charts. Build development first; holdout requires the same freeze."""
from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path
import re

import numpy as np
from PIL import Image, ImageDraw, ImageFilter, __version__ as pillow_version

REPO = Path(__file__).resolve().parents[2]
PROTOCOL = Path(__file__).with_name('quality_observer_protocol_v2.json')
SOURCES = (
    'lib/research/image_quality_observer_v2.dart',
    'lib/research/image_quality_observer.dart',
    'lib/utils/blur_detector.dart',
    'tool/simulation/quality_observer_v2_benchmark.dart',
    'tool/simulation/build_observer_v2_corpus.py',
    'tool/simulation/summarize_observer_v2.py',
    'tool/simulation/quality_protocol_v1.json',
    'tool/simulation/quality_observer_protocol_v1.json',
)
FAMILIES = {
    'development': {'sparse-cubic-strokes', 'rotated-solid-panels', 'radial-spokes'},
    'holdout': {'sparse-sine-strokes', 'elliptic-annuli', 'offset-chevron-bands'},
}


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def validate(p):
    if p['schemaVersion'] != 2 or p['promotionAllowed'] is not False:
        raise ValueError('Research-only v2 protocol required')
    if set(p['splits']) != set(FAMILIES):
        raise ValueError('Both splits required')
    old_seeds, old_families = set(), set()
    for name in ('quality_protocol_v1.json', 'quality_observer_protocol_v1.json'):
        for split in json.loads(PROTOCOL.with_name(name).read_bytes())['splits'].values():
            old_seeds.update(split['seeds'])
            old_families.update(split['families'])
    seen_seeds, seen_families = set(old_seeds), set(old_families)
    for name, split in p['splits'].items():
        seeds, families = split['seeds'], split['families']
        if (not seeds or not families or len(set(seeds)) != len(seeds) or
                len(set(families)) != len(families) or set(seeds) & seen_seeds or
                set(families) & seen_families or not set(families) <= FAMILIES[name] or
                any(type(s) is not int or s < 0 for s in seeds)):
            raise ValueError('Empty, reused or overlapping families/seeds')
        seen_seeds.update(seeds)
        seen_families.update(families)
    if p['diagnosticSeed'] in seen_seeds:
        raise ValueError('Diagnostic seed overlaps experiment')
    if (not p['sizes'] or len({tuple(s) for s in p['sizes']}) != len(p['sizes']) or
            any(len(s) != 2 or any(type(v) is not int or not 64 <= v <= 1280 for v in s)
                for s in p['sizes'])):
        raise ValueError('Invalid sizes')
    if (not p['contrasts'] or len(set(p['contrasts'])) != len(p['contrasts']) or
            any(not 0 < v <= 1 for v in p['contrasts'])):
        raise ValueError('Invalid contrasts')
    ids = [c['id'] for c in p['conditions']]
    if not ids or len(set(ids)) != len(ids) or 'sharp' not in ids:
        raise ValueError('Unique sharp/paired conditions required')
    for c in p['conditions']:
        if (not re.fullmatch('[a-z0-9-]+', c['id']) or
                set(c) - {'id', 'blur', 'motion', 'direction', 'noise', 'sigma', 'scale', 'peak', 'gain', 'pairedWith'} or
                not 0 <= c.get('blur', 0) <= 12 or
                c.get('motion', 1) not in range(1, 32, 2) or
                c.get('direction', 'horizontal') not in ('horizontal', 'vertical', 'diagonal') or
                c.get('noise', 'none') not in ('none', 'white', 'shot', 'correlated') or
                not 0 < c.get('gain', 1) <= 1 or not 0 <= c.get('sigma', 0) <= 32 or
                not 1 <= c.get('scale', 1) <= 8 or not 1 <= c.get('peak', 96) <= 256 or
                ('pairedWith' in c and c['pairedWith'] not in ids)):
            raise ValueError('Invalid transform')
    if (not p['phaseCells'] or len(set(p['phaseCells'])) != len(p['phaseCells']) or
            any(type(v) is not int or not 2 <= v <= 32 for v in p['phaseCells']) or
            not p['phaseOffsets'] or len(set(p['phaseOffsets'])) != len(p['phaseOffsets']) or
            any(type(v) is not int or not 0 <= v < 8 for v in p['phaseOffsets'])):
        raise ValueError('Invalid phase controls')


def chart(family, seed, width, height, contrast):
    """Supersampled geometry distinct from both v1 chart generators."""
    rng = np.random.default_rng(seed)
    factor = 3
    image = Image.new('L', (width * factor, height * factor), 128)
    draw = ImageDraw.Draw(image)

    def line(points, shade=45, thickness=2):
        draw.line([(round(x * width * factor), round(y * height * factor)) for x, y in points],
                  fill=shade, width=thickness * factor)

    if family == 'sparse-cubic-strokes':
        points = rng.uniform(.15, .85, (4, 2))
        t = np.linspace(0, 1, 200)[:, None]
        curve = (1-t)**3*points[0] + 3*(1-t)**2*t*points[1] + 3*(1-t)*t*t*points[2] + t**3*points[3]
        line(curve, thickness=int(rng.integers(2, 5)))
    elif family == 'sparse-sine-strokes':
        phase, frequency = rng.uniform(0, 2*math.pi), rng.uniform(.6, 1.4)
        amplitude, center = rng.uniform(.12, .24), rng.uniform(.4, .6)
        line([(x, center + amplitude * math.sin(x*2*math.pi*frequency+phase))
              for x in np.linspace(.1, .9, 240)], thickness=int(rng.integers(2, 5)))
    elif family == 'rotated-solid-panels':
        for _ in range(8):
            cx, cy = rng.uniform(.12, .88, 2)
            a, b, angle = rng.uniform(.05, .12), rng.uniform(.03, .08), rng.uniform(0, math.pi)
            points = [(cx+x*math.cos(angle)-y*math.sin(angle), cy+x*math.sin(angle)+y*math.cos(angle))
                      for x, y in ((-a,-b), (a,-b), (a,b), (-a,b))]
            draw.polygon([(round(x*width*factor), round(y*height*factor)) for x, y in points],
                         fill=int(rng.integers(35, 90)))
    elif family == 'radial-spokes':
        cx, cy = rng.uniform(.35, .65, 2)
        phase = rng.uniform(0, 2*math.pi)
        for angle in np.linspace(phase, phase+2*math.pi, 13, endpoint=False):
            radius = rng.uniform(.22, .4)
            line([(cx+.06*math.cos(angle), cy+.06*math.sin(angle)),
                  (cx+radius*math.cos(angle), cy+radius*math.sin(angle))], thickness=3)
    elif family == 'elliptic-annuli':
        for _ in range(6):
            cx, cy = rng.uniform(.15, .85, 2)
            rx, ry = rng.uniform(.04, .13, 2)
            line([(cx+rx*math.cos(a), cy+ry*math.sin(a)) for a in np.linspace(0, 2*math.pi, 180)],
                 shade=int(rng.integers(35, 90)), thickness=3)
    elif family == 'offset-chevron-bands':
        for y in np.linspace(.15, .85, 5):
            peak, rise = rng.uniform(.3, .7), rng.uniform(.04, .11)
            line([(.12,y), (peak,y-rise), (.88,y)], shade=int(rng.integers(35, 90)), thickness=4)
    else:
        raise ValueError('Unknown family')
    image = image.resize((width, height), Image.Resampling.LANCZOS)
    return Image.fromarray(np.rint(128+(np.asarray(image, dtype=float)-128)*contrast).clip(0,255).astype('uint8'))


def correlated_field(rng, shape, scale):
    radius = math.ceil(3*scale)
    kernel = np.exp(-np.arange(-radius, radius+1, dtype=float)**2/(2*scale*scale))
    kernel /= kernel.sum()
    values = rng.normal(0, 1, shape)
    for axis in (0, 1):
        pads = [(0,0), (0,0)]
        pads[axis] = (radius, radius)
        values = np.apply_along_axis(lambda row: np.convolve(row, kernel, mode='valid'),
                                    axis, np.pad(values, pads, mode='reflect'))
    return (values-values.mean()) / max(float(values.std()), 1e-9)


def transform(image, condition, seed):
    c = condition
    values = np.asarray(image.filter(ImageFilter.GaussianBlur(c.get('blur', 0))), dtype=float)
    radius = c.get('motion', 1)//2
    if radius:
        padded = np.pad(values, radius, mode='edge')
        direction = c.get('direction', 'horizontal')
        offsets = [(i, 0) if direction == 'horizontal' else (0, i) if direction == 'vertical' else (i, i)
                   for i in range(-radius, radius+1)]
        values = sum(padded[radius+dy:radius+dy+image.height, radius+dx:radius+dx+image.width]
                     for dx, dy in offsets) / len(offsets)
    values *= c.get('gain', 1)
    rng = np.random.default_rng(seed)
    noise = c.get('noise', 'none')
    if noise == 'white': values += rng.normal(0, c['sigma'], values.shape)
    elif noise == 'correlated': values += correlated_field(rng, values.shape, c['scale'])*c['sigma']
    elif noise == 'shot': values = rng.poisson(np.clip(values,0,255)/255*c['peak'])/c['peak']*255
    return np.rint(values).clip(0,255).astype('uint8')


def build(root, split, protocol_path=PROTOCOL, development=None):
    root, protocol_path = Path(root), Path(protocol_path)
    raw = protocol_path.read_bytes()
    protocol = json.loads(raw)
    validate(protocol)
    frozen = {path: (REPO/path).read_bytes() for path in SOURCES}
    source_hashes = {path: digest(content) for path, content in frozen.items()}
    if split not in FAMILIES:
        raise ValueError('Explicit development/holdout split required')
    if split == 'holdout':
        if development is None:
            raise ValueError('Holdout requires a completed development receipt')
        dev = Path(development)
        from summarize_observer_v2 import checked
        checked(dev)
        manifest = json.loads((dev/'manifest.json').read_bytes())
        result = json.loads((dev/'results.json').read_bytes())
        if (manifest['split'] != 'development' or manifest['protocolSha256'] != digest(raw) or
                manifest['frozenSources'] != source_hashes or
                result['manifestSha256'] != digest((dev/'manifest.json').read_bytes()) or
                result['frozenSources'] != source_hashes):
            raise ValueError('Development/final freeze mismatch')
    root.mkdir(parents=True, exist_ok=False)
    (root/'luma').mkdir()
    rows = []

    def save(identifier, values, **metadata):
        pixels = values.tobytes()
        relative = f'luma/{identifier}.y8'
        (root/relative).write_bytes(pixels)
        rows.append({'id': identifier, 'width': values.shape[1], 'height': values.shape[0],
                     'rowStride': values.shape[1], 'asset': {'path': relative, 'sha256': digest(pixels)}, **metadata})

    selection = protocol['splits'][split]
    for family in selection['families']:
        for seed in selection['seeds']:
            for width, height in protocol['sizes']:
                for contrast in protocol['contrasts']:
                    base = f'{split}-{family}-{seed}-{width}x{height}-c{contrast}'
                    image = chart(family, seed, width, height, contrast)
                    for c in protocol['conditions']:
                        save(f'{base}-{c["id"]}', transform(image, c, seed+100003),
                             baseId=base, split=split, family=family, seed=seed,
                             contrast=contrast, condition=c['id'], transform=c)
    if split == 'holdout':
        for width, height in protocol['sizes']:
            y, x = np.mgrid[:height, :width]
            for cell in protocol['phaseCells']:
                base = f'phase-{width}x{height}-cell-{cell}'
                for px in protocol['phaseOffsets']:
                    for py in protocol['phaseOffsets']:
                        values = np.where(((x+px)//cell+(y+py)//cell)%2,205,50).astype('uint8')
                        save(f'{base}-{px}-{py}', values, baseId=base, split='diagnostic',
                             family='phase-checker', condition='sharp', cell=cell, phaseX=px, phaseY=py)
            for c in [{'id':'flat'}, {'id':'clipped-black','level':0}, {'id':'clipped-white','level':255},
                      {'id':'white','noise':'white','sigma':8}, {'id':'shot','noise':'shot','peak':96},
                      *[{'id':f'correlated-s{s}','noise':'correlated','scale':s,'sigma':8} for s in (1,3,7)]]:
                parameters = {k:v for k,v in c.items() if k != 'level'}
                save(f'flat-{width}x{height}-{c["id"]}',
                     transform(Image.new('L',(width,height),c.get('level',128)),parameters,protocol['diagnosticSeed']),
                     baseId=f'flat-{width}x{height}', split='diagnostic',family='flat',condition=c['id'])
    for path, content in frozen.items():
        target = root/'frozen'/path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
    (root/'protocol.json').write_bytes(raw)
    manifest = {'schemaVersion':2, 'experimentId':protocol['experimentId'], 'split':split,
                'promotionAllowed':False, 'protocolSha256':digest(raw), 'frozenSources':source_hashes,
                'developmentManifestSha256':digest((Path(development)/'manifest.json').read_bytes()) if development else None,
                'generatorRuntime':{'numpy':np.__version__, 'pillow':pillow_version}, 'images':rows}
    (root/'manifest.json').write_text(json.dumps(manifest,indent=2,allow_nan=False)+'\n',encoding='utf-8')
    print(f'V2_CORPUS {split}: {len(rows)} images; {root}')
    return manifest


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('output', type=Path)
    parser.add_argument('--split', choices=FAMILIES, required=True)
    parser.add_argument('--protocol', type=Path, default=PROTOCOL)
    parser.add_argument('--development', type=Path)
    args = parser.parse_args()
    build(args.output, args.split, args.protocol, args.development)

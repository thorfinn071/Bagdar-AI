"""Build an emulator clip that injects camera faults into a recorded dev walk.

The app's own camera screen then runs on the emulator (lab.ps1), and the
collected report shows what the app told the user during each fault:

    python -B tool/simulation/build_fault_corpus.py
    ./tool/simulation/lab.ps1 -Action run -Corpus output/simulation-lab/fault-v1 -Sequence all -StartEmulator
    ./tool/simulation/lab.ps1 -Action collect -Corpus output/simulation-lab/fault-v1
    python -B tool/simulation/summarize_faults.py output/simulation-lab/fault-v1

Source frames are the luma of one dev walk exported for the app replay
(output/app-replay/inputs), played forward and back. Chroma is flat grey,
as in the app replay. Inertial samples are a phone held still at the walk's
median pitch, as in a stationary inspection. The faults are pixel and
transport effects on real frames, not recordings of real faults.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
from pathlib import Path

import numpy as np
from PIL import Image

FPS = 10
WIDTH, HEIGHT = 320, 240  # half of the exported 640 x 480 luma
SEGMENTS = [  # (name, seconds); the effect of each name is in _apply
    ('normal', 10),
    ('covered', 20),
    ('normal', 10),
    ('dim', 15),
    ('dark', 15),
    ('normal', 10),
    ('stall', 20),
    ('normal', 10),
]
DIM_GAIN, DARK_GAIN = 0.35, 0.12


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def save(path: Path, data) -> None:
    path.write_text(json.dumps(data, indent=2, allow_nan=False) + '\n', encoding='utf-8')


def _apply(name: str, luma: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    if name in ('normal', 'stall'):
        return luma
    if name == 'covered':  # a finger or pocket: almost black, a little noise
        return (4 + rng.integers(0, 4, luma.shape)).astype(np.uint8)
    gain, noise = (DIM_GAIN, 4.0) if name == 'dim' else (DARK_GAIN, 3.0)
    out = luma.astype(np.float32) * gain + rng.normal(0, noise, luma.shape)
    return np.clip(np.rint(out), 0, 255).astype(np.uint8)


def build(inputs: Path, walk: str, out: Path, seed: int) -> None:
    meta = json.loads((inputs / f'{walk}.json').read_text(encoding='utf-8'))
    lw, lh = meta['luma_size']
    raw = np.frombuffer((inputs / f'{walk}.y8').read_bytes(), dtype=np.uint8)
    frames = raw.reshape(len(meta['frames']), lh, lw)
    pitches = sorted(f['pitch'] for f in meta['frames'] if f.get('pitch') is not None)
    pitch = pitches[len(pitches) // 2]

    sequence_id = 'faults-' + walk.split('__')[0].replace('_', '-')
    runtime = out / 'runtime'
    target = runtime / sequence_id
    target.mkdir(parents=True, exist_ok=False)
    rng = np.random.default_rng(seed)
    order = list(range(len(frames))) + list(range(len(frames) - 2, 0, -1))
    rows, schedule, means = [], [], {}
    index = 0
    for name, seconds in SEGMENTS:
        start = index
        for _ in range(seconds * FPS):
            source = frames[order[index % len(order)]]
            small = np.asarray(Image.fromarray(source).resize((WIDTH, HEIGHT), Image.BOX))
            luma = _apply(name, small, rng)
            means.setdefault(name, []).append(float(luma.mean()))
            yuv = luma.tobytes() + bytes([128]) * (WIDTH * HEIGHT // 2)
            yuv_path = target / f'{index:04d}.i420'
            png_path = target / f'{index:04d}.png'
            yuv_path.write_bytes(yuv)
            Image.fromarray(luma).resize((WIDTH // 2, HEIGHT // 2), Image.BOX).save(png_path)

            def asset(p: Path):
                return {'path': p.relative_to(runtime).as_posix(), 'sha256': sha(p.read_bytes())}

            rows.append({'frameId': index + 1, 'offsetUs': index * 1_000_000 // FPS,
                         'deliveryDelayUs': 0, 'drop': name == 'stall',
                         'yuv': asset(yuv_path), 'preview': asset(png_path)})
            index += 1
        schedule.append({'segment': name, 'startS': start / FPS, 'endS': index / FPS})

    rad = math.radians(pitch)
    gravity = [0.0, 9.81 * math.sin(rad), 9.81 * math.cos(rad)]
    sensors = []
    for t in range(0, index * 1_000_000 // FPS + 1, 60_000):
        jitter = rng.normal(0, 0.02, 6)
        sensors.append({'offsetUs': t,
                        'accelerometer': [round(g + j, 5) for g, j in zip(gravity, jitter[:3])],
                        'gyroscope': [round(float(j) * 0.1, 5) for j in jitter[3:]]})

    manifest = {'schemaVersion': 1, 'corpusId': f'fault-injection-{walk}', 'synthetic': True,
                'scope': 'fault injection on a recorded dev walk; emulator only',
                'promotionAllowed': False,
                'modelInput': 'YUV420 pixels + synthetic inertial samples only; no labels, depth or geometry',
                'sequences': [{'id': sequence_id, 'width': WIDTH, 'height': HEIGHT,
                               'rotationDegrees': meta['sensor_rotation_deg'], 'mirrored': False,
                               'pixelFormat': 'i420-bt601-limited', 'streamAssets': True,
                               'previewEveryFrames': 5, 'frames': rows, 'sensors': sensors}]}
    save(runtime / 'manifest.json', manifest)
    save(out / 'schedule.json', {
        'schemaVersion': 1, 'walk': walk, 'walkSha256': meta['sha256'], 'sequenceId': sequence_id,
        'fps': FPS, 'size': [WIDTH, HEIGHT], 'pitchDeg': pitch, 'seed': seed,
        'dimGain': DIM_GAIN, 'darkGain': DARK_GAIN,
        'meanLuma': {k: round(sum(v) / len(v), 1) for k, v in means.items()},
        'runtimeManifestSha256': sha((runtime / 'manifest.json').read_bytes()),
        'builderSha256': sha(Path(__file__).read_bytes()),
        'segments': schedule})
    print(f'{index} frames, {index / FPS:.0f} s -> {runtime}')
    print('mean luma:', {k: round(sum(v) / len(v), 1) for k, v in means.items()})


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('--inputs', type=Path, default=Path('output/app-replay/inputs'))
    p.add_argument('--walk', default='corridor_01__dev01_empty_01.zip')
    p.add_argument('--out', type=Path, default=Path('output/simulation-lab/fault-v1'))
    p.add_argument('--seed', type=int, default=20261208)
    a = p.parse_args()
    build(a.inputs, a.walk, a.out, a.seed)

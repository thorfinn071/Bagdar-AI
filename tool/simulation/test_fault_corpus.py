import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

import numpy as np

import build_fault_corpus
from summarize_faults import summarize


class FaultEffectsTest(unittest.TestCase):
    def test_effects_darken_real_frames_and_leave_normal_ones_alone(self):
        rng = np.random.default_rng(1)
        luma = np.full((40, 40), 200, dtype=np.uint8)
        for name in ('normal', 'stall'):
            self.assertIs(build_fault_corpus._apply(name, luma, rng), luma)
        covered = build_fault_corpus._apply('covered', luma, rng)
        self.assertGreaterEqual(int(covered.min()), 4)
        self.assertLessEqual(int(covered.max()), 7)
        dim = build_fault_corpus._apply('dim', luma, rng)
        dark = build_fault_corpus._apply('dark', luma, rng)
        self.assertAlmostEqual(float(dim.mean()), 200 * build_fault_corpus.DIM_GAIN, delta=1.5)
        self.assertAlmostEqual(float(dark.mean()), 200 * build_fault_corpus.DARK_GAIN, delta=1.5)


class FaultCorpusBuildTest(unittest.TestCase):
    def walk(self, root):
        meta = {'luma_size': [8, 6], 'sensor_rotation_deg': 90, 'sha256': 'walk-hash',
                'frames': [{'pitch': 70.0}, {'pitch': 72.0}, {'pitch': None}]}
        (root / 'w.json').write_text(json.dumps(meta), encoding='utf-8')
        (root / 'w.y8').write_bytes(bytes(range(3 * 6 * 8)))

    def test_schedule_drops_and_flags_follow_the_segments(self):
        segments = [('normal', 1), ('covered', 1), ('stall', 1)]
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.multiple(build_fault_corpus, SEGMENTS=segments, FPS=2, WIDTH=8, HEIGHT=6):
            root = Path(folder)
            self.walk(root)
            out = root / 'corpus'
            build_fault_corpus.build(root, 'w', out, seed=3)
            schedule = json.loads((out / 'schedule.json').read_text(encoding='utf-8'))
            manifest_bytes = (out / 'runtime' / 'manifest.json').read_bytes()
            manifest = json.loads(manifest_bytes)
            self.assertEqual([(s['segment'], s['startS'], s['endS']) for s in schedule['segments']],
                             [('normal', 0, 1), ('covered', 1, 2), ('stall', 2, 3)])
            self.assertEqual(schedule['runtimeManifestSha256'], build_fault_corpus.sha(manifest_bytes))
            self.assertEqual(schedule['pitchDeg'], 72.0)
            self.assertTrue(manifest['synthetic'])
            self.assertFalse(manifest['promotionAllowed'])
            frames = manifest['sequences'][0]['frames']
            self.assertEqual([f['drop'] for f in frames], [False] * 4 + [True] * 2)
            first = out / 'runtime' / frames[0]['yuv']['path']
            self.assertEqual(len(first.read_bytes()), 8 * 6 * 3 // 2)
            # An existing clip is never overwritten.
            with self.assertRaises(FileExistsError):
                build_fault_corpus.build(root, 'w', out, seed=3)


class FaultSummaryTest(unittest.TestCase):
    def fixture(self, root, **report_changes):
        schedule = {'sequenceId': 'faults-w', 'fps': 2, 'runtimeManifestSha256': 'clip-hash',
                    'segments': [{'segment': 'normal', 'startS': 0.0, 'endS': 1.0},
                                 {'segment': 'covered', 'startS': 1.0, 'endS': 2.0},
                                 {'segment': 'stall', 'startS': 2.0, 'endS': 3.0}]}
        (root / 'schedule.json').write_text(json.dumps(schedule), encoding='utf-8')

        def at(seconds, kind, **fields):
            return {'type': kind, 'elapsedUs': int(seconds * 1e6), **fields}

        events = [
            at(0.0, 'frame_delivered', frameId=1), at(0.5, 'frame_delivered', frameId=2),
            # The emulator runs behind: the covered frames reach the app at 1.8 s.
            at(1.5, 'feedback_dispatch', speechKey='observation_depth_limited', source='cameraHealth'),
            at(1.8, 'frame_delivered', frameId=3), at(2.0, 'quality_skip', reason='camera_blocked'),
            at(2.2, 'feedback_dispatch', speechKey='observation_camera_dark', source='cameraHealth'),
            at(2.4, 'frame_delivered', frameId=4),
            at(3.0, 'frame_dropped', frameId=5), at(3.5, 'frame_dropped', frameId=6),
            at(3.6, 'observation_transition', source='rgb', to='unavailable', reason='observation_expired'),
        ]
        report = {'sequenceId': 'faults-w', 'runId': 'r', 'manifestSha256': 'clip-hash',
                  'completedInput': True, 'events': events, **report_changes}
        (root / 'app-reports').mkdir()
        (root / 'app-reports' / 'run-faults-w.json').write_text(json.dumps(report), encoding='utf-8')

    def test_segments_start_when_their_frames_reach_the_app(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.fixture(root)
            out = summarize(root)
            normal, covered, stall = out['segments']
            self.assertEqual([s['appStartS'] for s in out['segments']], [0.0, 1.8, 3.0])
            self.assertEqual(normal['messages'], [(1.5, 'observation_depth_limited', 'cameraHealth')])
            self.assertEqual(covered['messages'], [(0.4, 'observation_camera_dark', 'cameraHealth')])
            self.assertEqual(covered['counts'], {'rejected:camera_blocked': 1})
            self.assertEqual(stall['counts'], {'frame_dropped': 2})
            self.assertEqual(stall['transitions'], [(0.6, 'rgb', 'unavailable', 'observation_expired')])
            self.assertIn('Emulator, not a phone', (root / 'summary.md').read_text(encoding='utf-8'))

    def test_a_report_for_another_clip_or_a_short_run_is_refused(self):
        for change in ({'manifestSha256': 'other'}, {'sequenceId': 'other'}, {'completedInput': False}):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                self.fixture(root, **change)
                with self.assertRaises(ValueError):
                    summarize(root)
                self.assertFalse((root / 'summary.md').exists())
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.fixture(root, completedInput=False)
            self.assertFalse(summarize(root, partial=True)['completedInput'])


if __name__ == '__main__':
    unittest.main()

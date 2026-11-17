import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from diagnose_replay import diagnose, digest, stats, summarize, write_report


class ReplayDiagnosticsTest(unittest.TestCase):
    def fixture(self):
        return {'sequenceId': 'one', 'completedInput': True, 'events': [
            {'type': 'frame_delivered', 'elapsedUs': 10, 'deliveryAgeUs': 10},
            {'type': 'playback_paused', 'elapsedUs': 20},
            {'type': 'frame_delivered', 'elapsedUs': 100, 'deliveryAgeUs': 90},
        ]}

    def test_pause_cohorts_and_missing_instrumentation_are_explicit(self):
        row = summarize(self.fixture(), {})
        self.assertEqual(row['deliveryAgeUs']['count'], 2)
        self.assertEqual(row['beforeFirstPauseDeliveryAgeUs']['p95'], 10)
        self.assertEqual(row['afterFirstPauseDeliveryAgeUs']['p95'], 90)
        self.assertIsNone(row['modelReadUs'])
        self.assertIsNone(row['previewNotifications'])
        self.assertFalse(row['frameReadTimingAvailable'])
        self.assertEqual(stats([])['count'], 0)

    def test_preview_timing_excludes_nonpreview_frames(self):
        receipt = self.fixture()
        for index in (0, 2):
            receipt['events'][index].update(modelReadUs=3, previewReadUs=5 if index == 0 else 0,
                                            bufferResidenceUs=2, previewUpdated=index == 0)
        row = summarize(receipt, {})
        self.assertEqual(row['modelReadUs']['count'], 2)
        self.assertEqual(row['previewReadUs']['count'], 1)
        self.assertEqual(row['previewReadUs']['p95'], 5)
        for field in ('deliveryAgeUs', 'modelReadUs', 'bufferResidenceUs'):
            changed = copy.deepcopy(receipt)
            changed['events'][0][field] = -1
            with self.subTest(field=field), self.assertRaises(ValueError):
                summarize(changed, {})
        receipt['events'][2]['elapsedUs'] = 1
        with self.assertRaises(ValueError):
            summarize(receipt, {})
        receipt = self.fixture()
        receipt['events'][0]['elapsedUs'] = -1
        with self.assertRaises(ValueError):
            summarize(receipt, {})

    def test_no_overwrite_or_writes_inside_sealed_run(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder) / 'run'
            root.mkdir()
            with self.assertRaises(ValueError):
                write_report(root, root / 'new.json')
            target = Path(folder) / 'report.json'
            with patch('diagnose_replay.diagnose', return_value={'promotionAllowed': False}):
                write_report(root, target)
                with self.assertRaises(FileExistsError):
                    write_report(root, target)

    def test_seal_hash_and_episode_identity_are_checked(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            manifest = {'sequences': [{'id': 'one'}]}
            provenance = {'runtimeManifestSha256': 'manifest-hash'}
            identity = {'runId': 'run', 'manifestSha256': 'manifest-hash', 'promotionAllowed': False}
            values = {
                'protocol.json': {},
                'provenance.json': provenance,
                'runtime/manifest.json': manifest,
                'runtime/control.json': {'runId': 'run'},
                'continuity-v2-evaluation.json': {**identity, 'softwareProbeChecksPassed': False},
                'app-reports/run-one.json': {**self.fixture(), **identity},
                'app-reports/run-one.json.disposal.json': {**identity, 'sequenceId': 'one'},
            }
            def reseal():
                files = {name: digest(root / name) for name in values}
                (root / 'seal.json').write_text(json.dumps({'files': files}))
            for name, value in values.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(json.dumps(value))
            reseal()
            with patch('diagnose_replay.validate_identity', return_value=({}, manifest, provenance)):
                self.assertFalse(diagnose(root)['recordedSoftwareProbeChecksPassed'])
                path = root / 'app-reports/run-one.json'
                changed = {**values['app-reports/run-one.json'], 'runId': 'foreign'}
                path.write_text(json.dumps(changed))
                with self.assertRaises(ValueError):
                    diagnose(root)
                reseal()
                with self.assertRaises(ValueError):
                    diagnose(root)


if __name__ == '__main__':
    unittest.main()

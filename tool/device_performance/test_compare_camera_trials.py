import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from compare_camera_trials import FEEDBACK_CLOCK, summarize


def event(name, **data):
    return json.dumps({'event': name, 'data': data})


def dispatch(action_id, at_us, source='objectHazard'):
    return event('feedback_command_dispatch', action_id=action_id, at_us=at_us,
                 clock=FEEDBACK_CLOCK, source=source, speech_key='generic_obstacle_stop')


def start(action_id, at_us, clock=FEEDBACK_CLOCK):
    return event('tts_delivery', action_id=action_id, at_us=at_us,
                 clock=clock, milestone='start')


def window(fps, skipped, callbacks, yolo_ms, depth_ms, preset='low', size=(320, 240)):
    return event('perception_performance_window',
                 cameraInput={'requestedPreset': preset, 'width': size[0], 'height': size[1]},
                 cameraCallbackFps=fps, acceptedYoloFps=fps / 2, acceptedDepthFps=fps / 4,
                 counts={'skippedBlur': skipped, 'cameraCallbacks': callbacks},
                 stages={'callbackToYoloTracks': {'p95Ms': yolo_ms},
                         'callbackToDepthDecision': {'p95Ms': depth_ms}})


class TrialSummaryTest(unittest.TestCase):
    def test_reports_window_medians_and_blur_fraction_from_counts(self):
        logs = [window(2, 10, 10, 500, 500), window(20, 8, 80, 200, 80),
                window(40, 0, 20, 100, 40)]
        result = summarize(logs, 'low', skip_windows=1)
        self.assertEqual(result['frame_sizes'], [{'width': 320, 'height': 240}])
        self.assertEqual(result['initial_perception_windows_skipped'], 1)
        self.assertEqual(result['perception']['median_fps'], {
            'camera_callbacks': 30, 'accepted_yolo': 15, 'accepted_depth': 7.5,
        })
        self.assertEqual(result['perception']['median_window_p95_ms'], {
            'callbackToYoloTracks': 150, 'callbackToDepthDecision': 60,
        })
        self.assertEqual(result['perception']['blur_drops']['fraction'], 0.08)

    def test_excludes_frames_and_windows_read_at_the_reading_preset(self):
        logs = [window(20, 8, 80, 200, 80),
                event('camera_frame_dimensions', requestedPreset='high',
                      width=1280, height=720),
                window(5, 0, 20, 900, 300, preset='high', size=(1280, 720)),
                window(40, 0, 20, 100, 40)]
        result = summarize(logs, 'low')
        self.assertEqual(result['frame_sizes'], [{'width': 320, 'height': 240}])
        self.assertEqual(result['reading_windows_excluded'], 1)
        self.assertEqual(result['perception']['windows_used'], 2)
        self.assertEqual(result['perception']['median_fps']['camera_callbacks'], 30)

    def test_correlates_each_dispatch_and_counts_replay_once(self):
        rows = [start('alert', 900), dispatch('alert', 1000), start('alert', 2000),
                start('alert', 4000), dispatch('alert', 5000), start('alert', 8000),
                dispatch('missing', 9000, 'depthHazard'),
                start('missing', 10000, 'anotherClock'), start('unlogged', 20000)]
        speech = summarize(rows, 'low')['speech']
        self.assertEqual(speech['commands_logged'], 3)
        self.assertEqual(speech['commands_with_start'], 2)
        self.assertEqual(speech['commands_without_start'], [{
            'action_id': 'missing', 'dispatch_at_us': 9000, 'source': 'depthHazard',
            'speech_key': 'generic_obstacle_stop',
        }])
        self.assertEqual(speech['by_source']['objectHazard']['commands_with_start'], 2)
        self.assertEqual(speech['additional_starts_for_matched_commands'], 1)
        self.assertEqual(speech['starts_without_dispatch'], 2)
        self.assertEqual(speech['dispatch_to_software_start_ms'], {'median': 2, 'p95': 3})

    def test_compares_two_logs_from_the_cli_and_accepts_bom(self):
        with tempfile.TemporaryDirectory() as directory:
            low = Path(directory) / 'low.jsonl'
            medium = Path(directory) / 'medium.jsonl'
            low.write_text(event('camera_frame_dimensions', requestedPreset='low',
                                 width=320, height=240), encoding='utf-8-sig')
            medium.write_text(event('camera_frame_dimensions', requestedPreset='medium',
                                    width=320, height=240), encoding='utf-8')
            script = Path(__file__).with_name('compare_camera_trials.py')
            result = subprocess.run(
                [sys.executable, '-B', str(script), '--low', str(low), '--medium', str(medium)],
                capture_output=True, text=True, check=True,
            )
        report = json.loads(result.stdout)
        self.assertEqual(report['frame_comparison'], 'same_dimensions')
        self.assertEqual(report['sessions']['low']['speech']['commands_logged'], 0)

    def test_rejects_mislabelled_and_concatenated_sessions(self):
        with self.assertRaisesRegex(ValueError, 'expected preset medium, found low'):
            summarize([window(20, 8, 80, 200, 80)], 'medium')
        with self.assertRaisesRegex(ValueError, 'line 2: input contains more than one'):
            summarize([event('session_start'), event('session_start')], 'low')
        with self.assertRaisesRegex(ValueError, 'line 1: invalid JSON'):
            summarize(['{"event"'], 'low')


if __name__ == '__main__':
    unittest.main()

"""Compare sustained camera warnings after a confirmed turn using saved replays."""
import argparse
from bisect import bisect_right
from hashlib import file_digest
import json
import math
from pathlib import Path
from zipfile import ZipFile

import numpy as np

from prepare_stray_replay import read_odometry
from replay_stray_warnings import camera_calibration_and_rotation


MAX_FRAME_GAP_S = 0.25
TURN_HOLD_S = 2.0
STABLE_VIEW_S = 0.25
STABLE_VIEW_COSINE = math.cos(math.radians(10))
PROGRESS_WINDOW_S = 0.40
MIN_FORWARD_M = 0.10
MAX_MOTION_ANGLE_TANGENT = math.tan(math.radians(30))
MIN_CONFIRM_S = 0.10
MAX_RANGE_STEP_M = 0.20


def exit_camera_frames(rows, poses):
    """Return added warnings using only current and past observations."""
    times = [row['captureS'] for row in rows]
    positions = np.array([[float(pose[k]) for k in ('x', 'z')] for pose in poses])
    axes = np.array([rotation[[0, 2], 2] for _, rotation in map(camera_calibration_and_rotation, poses)])
    lengths = np.linalg.norm(axes, axis=1)
    axes = np.divide(axes, lengths[:, None], out=np.zeros_like(axes), where=lengths[:, None] > 0.1)

    last_turn = confirmed_since = last_range = None
    confirmed = False
    start = 0
    added = []
    for i, row in enumerate(rows):
        now = times[i]
        if i > 0 and now - times[i - 1] > MAX_FRAME_GAP_S:
            start = i
            last_turn = confirmed_since = last_range = None
            confirmed = False
        if row['turnCameraAgrees']:
            last_turn = now

        # Anchor the transition in a turn verified by pose history, then let a
        # settled camera and shorter forward translation bridge the restart.
        range_m = None
        # Once confirmed, fresh observations can carry the same signal until
        # the normal motion lane returns. A gap or range jump ends that carry.
        if (last_turn is not None and (now - last_turn <= TURN_HOLD_S or confirmed)
                and row['motionReason'] == 'recent_motion_unresolved'
                and row['cameraState'] == 'OBSTACLE' and not row['ordinaryWarningWithheld']):
            view_start = bisect_right(times, now - STABLE_VIEW_S, start, i) - 1
            progress_start = bisect_right(times, now - PROGRESS_WINDOW_S, start, i) - 1
            if min(view_start, progress_start) >= start:
                axis = axes[i]
                movement = positions[i] - positions[progress_start]
                forward = float(movement @ axis)
                lateral = abs(movement[0] * axis[1] - movement[1] * axis[0])
                if (forward >= MIN_FORWARD_M and lateral <= forward * MAX_MOTION_ANGLE_TANGENT
                        and np.all(axes[view_start:i + 1] @ axis >= STABLE_VIEW_COSINE)):
                    range_m = row['cameraRangeM']

        if range_m is None:
            confirmed_since = None
            confirmed = False
        elif last_range is None or abs(range_m - last_range) > MAX_RANGE_STEP_M:
            confirmed = False
            if now - last_turn <= TURN_HOLD_S:
                confirmed_since = now
            else:
                confirmed_since = range_m = None
        elif now - confirmed_since >= MIN_CONFIRM_S:
            confirmed = True
        if confirmed and row['recheckedWarning']['state'] != 'OBSTACLE':
            added.append({'frame': row['frame'], 's': now, 'rangeM': range_m})
        last_range = range_m
    return added


def compare_capture(capture, roots):
    relative = Path(capture['label'])
    archive_path = next((root / relative for root in roots if (root / relative).is_file()), None)
    if archive_path is None:
        raise ValueError(f"Missing recording: {relative}")
    with archive_path.open('rb') as source:
        if file_digest(source, 'sha256').hexdigest() != capture['archiveSha256']:
            raise ValueError(f"Recording hash mismatch: {archive_path}")
    with ZipFile(archive_path) as archive:
        _, poses = read_odometry(archive)

    rows = capture['headingFrames']
    if not rows or len(rows) != len(poses) or len(rows) != capture['frameCount']:
        raise ValueError(f"Replay and pose lengths do not match: {relative}")
    replay_start = float(poses[0]['timestamp'])
    previous_s = -math.inf
    for i, (row, pose) in enumerate(zip(rows, poses, strict=True)):
        replay_s = row['captureS']
        pose_s = float(pose['timestamp']) - replay_start
        if (row['frame'] != i or int(pose['frame']) != i or not math.isfinite(pose_s)
                or not math.isfinite(replay_s) or replay_s <= previous_s or abs(pose_s - replay_s) > 1e-6):
            raise ValueError(f"Replay and pose times do not match: {relative} frame {i}")
        previous_s = replay_s
    previous = [row['frame'] for row in rows
                if row['exitWarning']['state'] == 'OBSTACLE' and row['recheckedWarning']['state'] != 'OBSTACLE']
    return {
        'archive': capture['label'], 'archiveSha256': capture['archiveSha256'], 'frames': len(rows),
        'oldCameraAdditions': previous, 'sustainedCameraAdditions': exit_camera_frames(rows, poses),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reports', nargs='+', type=Path)
    parser.add_argument('--capture-root', action='append', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error('--output must be a new file')
    sources = [json.loads(path.read_text(encoding='utf-8')) for path in args.reports]
    driver = sources[0]['driverSha256']
    classes = sources[0]['classSha256']
    seen = set()
    captures = []
    try:
        for source in sources:
            if (source['driverSha256'], source['classSha256']) != (driver, classes):
                raise ValueError('All reports must use the same detector and replay driver')
            for capture in source['captures']:
                digest = capture['archiveSha256']
                if digest in seen:
                    raise ValueError(f"Duplicate recording: {capture['label']}")
                seen.add(digest)
                captures.append(compare_capture(capture, args.capture_root))
    except (OSError, ValueError, KeyError) as error:
        parser.exit(1, f"Exit warning replay failed: {error}\n")
    result = {'inputDriverSha256': driver, 'inputClassSha256': classes, 'captures': captures}
    with args.output.open('x', encoding='utf-8') as stream:
        json.dump(result, stream, indent=2, allow_nan=False)
        stream.write('\n')
    print(f"Compared {len(captures)} recordings and {sum(clip['frames'] for clip in captures)} frames")


if __name__ == '__main__':
    main()

"""Render recorded walks as demo videos: the depth-sensor (LiDAR) method next to camera only.

Each video plays a recorded iPhone walk and shows, frame by frame, what two frozen research
methods decided (tool/research_capture/corridor_08/frozen.json):

- `flat_plus_continued_low`: LiDAR depth fused with the camera's YOLO boxes, plus the
  low-obstacle rule. This is the depth-sensor column of the research plan's hazard map.
- `camera_only`: YOLO + MiDaS on the camera frame, with no LiDAR, like the Bagdar app today.

Nothing is recomputed. The decisions come from a folder of per-frame JSONL rows, one file per walk
(the 2026-12-08 camera-gap replay of the frozen methods, the same input as derive_targets.py).

For `ahead` walks a warning counts as "on the object" when the place it points at is within
ON_OBJECT_M of the object's floor position in walks.json:
- the low-obstacle branch: the world point it reports;
- the LiDAR branches: the phone position plus its heading times the LiDAR range;
- a camera box: the box's ground anchor in the lane.
Warnings that point elsewhere, such as walls at a corridor turn, are shown in orange.

Walks that the privacy scan found people in are refused unless --allow-people is given, because
these videos are meant to be shared.

    python -B tool/app_replay/demo_video.py --replay output/camera-gap-2026-12-08/replay
    python -B tool/app_replay/demo_video.py corridor_07/ahead_1_12cm.zip --replay <rows folder>
"""

import argparse
from contextlib import closing
from functools import lru_cache
from hashlib import file_digest
import json
import math
from pathlib import Path
import shutil
import subprocess
import tempfile
import wave
from zipfile import ZipFile

import numpy as np
from PIL import Image, ImageDraw, ImageFont

from walk_geometry import (DEFAULT_CAPTURES, REPO, WALKS, heading_xz, load_odometry, positions_xz,
                           read_walks, walk_stem)
from analyze_stray_scanner import (DEPTH_SIZE, MAX_VIDEO_BYTES, archive_file, inspect_video,  # noqa: E402
                                   read_png)
from replay_stray_warnings import (NATIVE_X, NATIVE_Y, RANGE_M, WIDTH_M, camera_geometry,  # noqa: E402
                                   estimate_floor, lane_ray, project)

DEPTH_METHOD = "flat_plus_continued_low"
CAMERA_METHOD = "camera_only"
METHODS = (DEPTH_METHOD, CAMERA_METHOD)
STATES = ("warning", "available", "unavailable")
MERGE_GAP_NS = 250_000_000  # frozen merge_gap_ms
ROTATION_CW = 90  # frozen camera_rotation_cw
WITHIN_M = 3.0  # the ahead walks start about 3 m from the object
ON_OBJECT_M = 0.6  # a warning pointing this close to the object's position is on the object
FLOOR_SAMPLE_EVERY = 15  # frames between LiDAR floor estimates for drawing the lane

DEFAULT_REPLAY = REPO / "output" / "camera-gap-2026-12-08" / "replay"
DEFAULT_PEOPLE = REPO / "output" / "app-replay" / "privacy" / "people.json"
DEFAULT_OUTPUT = REPO / "output" / "demo-video"

# The reel: walk id, title, what to watch for. No walk here shows a person (privacy scan).
REEL = (
    ("corridor_07/ahead_1_12cm.zip", "A 12 cm backpack in the path",
     "Low objects are hard to see in a camera image. Watch which method warns first."),
    ("third-test/chair_ahead.zip", "A chair in the path",
     "YOLO knows chairs, so the camera can do well here too."),
    ("corridor_04/90turn_box_ahead_in_2m.zip", "An 11 cm box just after a turn",
     "The wall at the turn also makes warnings. They are shown in orange."),
    ("third-test/chair_on_right_60_cm.zip", "A chair beside the path",
     "The chair is 60 cm to the right of the path. Any warning here is a false alarm."),
)

SOURCES = {
    "low_depth": "LiDAR: low obstacle in the lane",
    "lidar": "LiDAR: something in the lane",
    "rgb_and_lidar": "Camera box + LiDAR",
    "rgb": "Camera box (YOLO + MiDaS)",
}
NAMES = {DEPTH_METHOD: "Depth sensor (LiDAR) + camera", CAMERA_METHOD: "Camera only (YOLO + MiDaS)"}
NOTES = {DEPTH_METHOD: "the research plan's LiDAR method", CAMERA_METHOD: "like the Bagdar app today"}
SHORT = {DEPTH_METHOD: "LiDAR", CAMERA_METHOD: "Camera"}
PITCH_HZ = {DEPTH_METHOD: 988.0, CAMERA_METHOD: 494.0}

FPS = 30
SIZE = (1280, 720)
VIDEO_SIZE = (540, 720)
PANEL_X = 572
PANEL_W = 680
SAMPLE_RATE = 48_000
BEEP_S = 0.12
INTRO_S, TITLE_S, END_S = 7.0, 3.5, 6.0

BG, CARD, TRACK = "#111418", "#1b1f26", "#262c35"
TEXT, MUTED = "#f2f4f7", "#9aa4b2"
RED, ORANGE, PURPLE, QUIET = "#e5484d", "#f59f3a", "#7c66c4", "#2d333b"
CYAN, MAGENTA = "#4cc9f0", "#ff5cc8"


# ---- Decisions ----------------------------------------------------------------------------


def sha256(path):
    with Path(path).open("rb") as stream:
        return file_digest(stream, "sha256").hexdigest()


def read_rows(path, frames):
    rows = [json.loads(line) for line in Path(path).read_text(encoding="utf-8").splitlines() if line.strip()]
    if [row["frame"] for row in rows] != list(range(frames)):
        raise ValueError(f"{Path(path).name}: expected one row for each of {frames} frames")
    times = [row["t_ns"] for row in rows]
    if any(later <= earlier for earlier, later in zip(times, times[1:])):
        raise ValueError(f"{Path(path).name}: frame times must increase")
    for row in rows:
        for method in METHODS:
            if row["states"][method] not in STATES:
                raise ValueError(f"{Path(path).name}/{row['frame']}: unknown state for {method}")
    return rows


def episodes(rows, method):
    """(first, last) row indices of each warning episode, joined across gaps up to MERGE_GAP_NS."""
    found = []
    for index, row in enumerate(rows):
        if row["states"][method] != "warning":
            continue
        if found and row["t_ns"] - rows[found[-1][1]]["t_ns"] <= MERGE_GAP_NS:
            found[-1][1] = index
        else:
            found.append([index, index])
    return [tuple(episode) for episode in found]


def lane_axes(heading):
    """Forward and right unit vectors in world x/z, as replay_stray_warnings.camera_geometry builds them."""
    forward = np.asarray(heading, dtype=float)
    return forward, np.array([-forward[1], forward[0]])


def evidence_xz(row, method, camera_xz, heading):
    """World x/z of what made `method` warn in this row, or None when the row does not say."""
    if heading is None:
        return None
    forward, right = lane_axes(heading)
    branch = "rgb" if method == CAMERA_METHOD else row.get("flc_branch")
    if branch == "low_depth":
        low = row.get("low")
        return None if not low else np.array([low["worldXM"], low["worldZM"]], dtype=float)
    if branch in ("lidar", "rgb_and_lidar"):
        distance = (row.get("lidar") or {}).get("range_p10_m")
        return None if distance is None else np.asarray(camera_xz, dtype=float) + forward * distance
    if branch == "rgb":
        anchor = (row.get("camera") or {}).get("groundAnchorXzM")
        if anchor is None:
            return None
        return np.asarray(camera_xz, dtype=float) + right * anchor[0] + forward * anchor[1]
    return None


def source_text(row, method):
    if method == CAMERA_METHOD:
        label = (row.get("camera") or {}).get("label")
        return f'YOLO "{label}" + MiDaS' if label else "YOLO + MiDaS"
    return SOURCES.get(row.get("flc_branch"), "Warning")


class Track:
    """One method's decisions on one walk, with where each warning points."""

    def __init__(self, rows, method, xz, headings, target, distances, near_m=ON_OBJECT_M):
        self.method = method
        self.states = [row["states"][method] for row in rows]
        self.sources = [source_text(row, method) if state == "warning" else None
                        for row, state in zip(rows, self.states)]
        self.on_object = []
        for index, (row, state) in enumerate(zip(rows, self.states)):
            on = None
            if state == "warning" and target is not None:
                point = evidence_xz(row, method, xz[index], headings[index])
                on = point is not None and float(np.linalg.norm(point - target)) <= near_m
            self.on_object.append(on)
        self.episodes = episodes(rows, method)
        self.first = None
        if target is not None:
            self.first = next((index for index, on in enumerate(self.on_object)
                               if on and distances[index] <= WITHIN_M), None)
        self.off_object_episodes = sum(
            1 for first, last in self.episodes
            if not any(self.on_object[index] for index in range(first, last + 1)))


# ---- Walk inputs --------------------------------------------------------------------------


def check_privacy(walk_ids, people_path, allow):
    if allow:
        return
    if not Path(people_path).is_file():
        raise SystemExit(f"{people_path} is missing. Run tool/app_replay/privacy_scan.py first, "
                         "or pass --allow-people for a video that stays private.")
    data = json.loads(Path(people_path).read_text(encoding="utf-8"))
    scanned = {entry["walk"] for entry in data}
    flagged = {entry["walk"] for entry in data if entry.get("people")}
    unscanned = sorted(set(walk_ids) - scanned)
    if unscanned:
        raise SystemExit(f"not in the privacy scan: {', '.join(unscanned)}")
    shown = sorted(set(walk_ids) & flagged)
    if shown:
        raise SystemExit(f"these walks show people: {', '.join(shown)}. Blur them first, "
                         "or pass --allow-people for a video that stays private.")


def floor_world_y(archive, prefix, poses, rgb_size):
    """World height of the floor from the frozen LiDAR floor estimate, or None if too few frames give one."""
    x = (NATIVE_X + 0.5) / DEPTH_SIZE[0]
    y = (NATIVE_Y + 0.5) / DEPTH_SIZE[1]
    heights = []
    for index in range(0, len(poses), FLOOR_SAMPLE_EVERY):
        pose = poses[index]
        try:
            geometry = camera_geometry(pose)
        except ValueError:
            continue
        rays = lane_ray(x, y, rgb_size, geometry)
        depth = read_png(archive, f"{prefix}depth/{index:06d}.png", {"I;16", "I;16B"})
        confidence = read_png(archive, f"{prefix}confidence/{index:06d}.png", {"L"})
        floor = estimate_floor(rays * (depth[..., None] / 1000.0), (depth > 0) & (confidence == 2), ROTATION_CW)
        if floor is not None:
            heights.append(float(pose["y"]) - floor[0])
    return float(np.median(heights)) if len(heights) >= 3 else None


class Walk:
    def __init__(self, walk, title, note, replay_dir, captures, near_m=ON_OBJECT_M):
        self.walk, self.title, self.note = walk, title, note
        self.id, self.kind = walk["id"], walk["kind"]
        rows_path = Path(replay_dir) / f"{walk_stem(self.id)}.jsonl"
        if not rows_path.is_file():
            raise SystemExit(f"missing per-frame replay rows: {rows_path}")
        self.rows_sha256 = sha256(rows_path)
        self.rows = read_rows(rows_path, walk["frames"])
        self.archive_path = Path(captures) / walk["archive"]
        if not self.archive_path.is_file():
            raise SystemExit(f"missing recording: {self.archive_path}")
        if sha256(self.archive_path) != walk["sha256"]:
            raise SystemExit(f"recording differs from walks.json: {self.archive_path}")
        with ZipFile(self.archive_path) as archive:
            self.prefix, self.poses = load_odometry(archive)
            count, self.rgb_size, _ = inspect_video(archive, self.prefix + "rgb.mp4")
            if not count == len(self.poses) == len(self.rows):
                raise ValueError(f"{self.id}: video, odometry and replay rows differ in frame count")
            self.floor_y = floor_world_y(archive, self.prefix, self.poses, self.rgb_size)
        epoch = float(self.poses[0]["timestamp"])
        for row, pose in zip(self.rows, self.poses):
            if abs(round((float(pose["timestamp"]) - epoch) * 1e9) - row["t_ns"]) > 1_000_000:
                raise ValueError(f"{self.id}/{row['frame']}: replay row and odometry times differ")
        self.times_s = [row["t_ns"] / 1e9 for row in self.rows]
        self.xz = positions_xz(self.poses)
        self.headings = [heading_xz(pose) for pose in self.poses]
        self.target = None
        self.distances = None
        if self.kind == "ahead":
            self.target = np.asarray(walk["target"]["xz"], dtype=float)
            self.distances = np.linalg.norm(self.xz - self.target, axis=1)
        self.tracks = {method: Track(self.rows, method, self.xz, self.headings, self.target, self.distances, near_m)
                       for method in METHODS}

    def summary(self):
        methods = {}
        for method, track in self.tracks.items():
            first = None
            if track.first is not None:
                first = {"frame": track.first, "t_s": round(self.times_s[track.first], 3),
                         "distance_m": round(float(self.distances[track.first]), 2)}
            methods[method] = {"episodes": len(track.episodes), "off_object_episodes": track.off_object_episodes,
                               "first_on_object": first}
        depth, camera = (self.tracks[method].first for method in METHODS)
        lead = None if depth is None or camera is None else round(self.times_s[camera] - self.times_s[depth], 2)
        return {"id": self.id, "title": self.title, "kind": self.kind, "object": self.walk.get("object"),
                "rows_sha256": self.rows_sha256, "archive_sha256": self.walk["sha256"],
                "duration_s": round(self.times_s[-1], 3), "lane_drawn": self.floor_y is not None,
                "methods": methods, "lidar_first_warning_lead_s": lead}


# ---- Drawing ------------------------------------------------------------------------------


@lru_cache(maxsize=None)
def font(size, bold=False):
    names = ("segoeuib.ttf", "DejaVuSans-Bold.ttf", "arialbd.ttf") if bold else (
        "segoeui.ttf", "DejaVuSans.ttf", "arial.ttf")
    for name in names:
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    return ImageFont.load_default(size)


def clip(point):
    return tuple(float(min(5000.0, max(-5000.0, value))) for value in point)


def lane_pixels(points, pose, rgb_size):
    """Lane coordinates (right, up, forward; metres from the camera) to pixels in the video area."""
    uv = project(np.asarray(points, dtype=float), rgb_size, camera_geometry(pose), ROTATION_CW)
    return [clip((u * VIDEO_SIZE[0], v * VIDEO_SIZE[1])) for u, v in uv]


def world_to_lane(point_xz, camera_xz, heading, floor_below_camera_m):
    """A floor point in world x/z to lane coordinates of the current camera."""
    forward, right = lane_axes(heading)
    relative = np.asarray(point_xz, dtype=float) - np.asarray(camera_xz, dtype=float)
    return [float(relative @ right), -floor_below_camera_m, float(relative @ forward)]


def draw_camera(image, walk, index):
    draw = ImageDraw.Draw(image)
    row, pose = walk.rows[index], walk.poses[index]
    heading = walk.headings[index]
    floor_below = None if walk.floor_y is None else float(pose["y"]) - walk.floor_y
    if floor_below is not None and heading is not None and 0.4 <= floor_below <= 1.8:
        near, far = RANGE_M
        half = WIDTH_M / 2
        corners = lane_pixels([[-half, -floor_below, near], [-half, -floor_below, far],
                               [half, -floor_below, far], [half, -floor_below, near]], pose, walk.rgb_size)
        draw.line(corners + corners[:1], fill=CYAN, width=2)
        if walk.tracks[DEPTH_METHOD].states[index] == "warning":
            branch = row.get("flc_branch")
            if branch == "low_depth" and row.get("low"):
                low = row["low"]
                point = world_to_lane((low["worldXM"], low["worldZM"]), walk.xz[index], heading, floor_below)
                if point[2] > 0.3:
                    (u, v), = lane_pixels([point], pose, walk.rgb_size)
                    draw.ellipse((u - 13, v - 13, u + 13, v + 13), outline=MAGENTA, width=4)
            elif branch in ("lidar", "rgb_and_lidar") and row["lidar"].get("range_p10_m") is not None:
                distance = row["lidar"]["range_p10_m"]
                edge = lane_pixels([[-half, -floor_below, distance], [half, -floor_below, distance]],
                                   pose, walk.rgb_size)
                draw.line(edge, fill=MAGENTA, width=5)
    camera = row.get("camera") or {}
    for label, score, (left, top, right, bottom) in row.get("detections") or []:
        box = (left * VIDEO_SIZE[0], top * VIDEO_SIZE[1], right * VIDEO_SIZE[0], bottom * VIDEO_SIZE[1])
        trigger = (walk.tracks[CAMERA_METHOD].states[index] == "warning" and camera.get("label") == label
                   and camera.get("yoloScore") is not None and abs(camera["yoloScore"] - score) < 0.002)
        draw.rectangle(box, outline=RED if trigger else "#d0d5dd", width=4 if trigger else 1)
        caption = f"{label} {score:.2f}"
        draw.text((box[0] + 4, max(0, box[1] - 22)), caption, font=font(16, trigger), fill=RED if trigger else TEXT)
    return image


def warning_colour(walk, method, index):
    on = walk.tracks[method].on_object[index]
    return RED if on else ORANGE


def draw_panel(canvas, walk, index):
    draw = ImageDraw.Draw(canvas)
    x0 = PANEL_X
    draw.text((x0, 18), walk.title, font=font(30, True), fill=TEXT)
    draw.text((x0, 60), f"{walk.id}  ·  recorded on an iPhone, replayed offline  ·  not a live phone test",
              font=font(15), fill=MUTED)
    if walk.kind == "ahead":
        draw.text((x0, 92), f"Object ahead: {walk.distances[index]:.2f} m", font=font(28, True), fill=TEXT)
        draw.text((x0, 130), "distance from the phone to the object, measured with ARKit and LiDAR",
                  font=font(15), fill=MUTED)
    elif walk.kind == "beside":
        draw.text((x0, 92), "Object beside the path, not in it", font=font(28, True), fill=TEXT)
        draw.text((x0, 130), "a warning here is a false alarm", font=font(15), fill=MUTED)
    else:
        draw.text((x0, 92), "Nothing placed on the route", font=font(28, True), fill=TEXT)
        draw.text((x0, 130), "a warning here is a false alarm, unless it is a wall or railing",
                  font=font(15), fill=MUTED)
    for card, method in enumerate(METHODS):
        draw_card(draw, walk, method, index, 160 + card * 166)
    draw_timeline(draw, walk, index, 496)
    draw_legend(draw, walk, 628)


def draw_card(draw, walk, method, index, y):
    x0 = PANEL_X
    track = walk.tracks[method]
    draw.rounded_rectangle((x0, y, x0 + PANEL_W, y + 152), radius=14, fill=CARD)
    draw.text((x0 + 18, y + 12), NAMES[method], font=font(23, True), fill=TEXT)
    draw.text((x0 + 18, y + 44), NOTES[method], font=font(15), fill=MUTED)
    state = track.states[index]
    if state == "warning":
        pill, colour = "WARNING", warning_colour(walk, method, index)
    elif state == "unavailable":
        pill, colour = "No data", PURPLE
    else:
        pill, colour = "No warning", QUIET
    box = (x0 + PANEL_W - 196, y + 14, x0 + PANEL_W - 18, y + 58)
    draw.rounded_rectangle(box, radius=22, fill=colour)
    width = draw.textlength(pill, font=font(20, True))
    draw.text(((box[0] + box[2] - width) / 2, y + 22), pill, font=font(20, True), fill=TEXT)
    line = ""
    if state == "warning":
        line = track.sources[index]
        if walk.kind == "ahead" and not track.on_object[index]:
            line += "  (not on the placed object)"
        elif walk.kind != "ahead":
            line += "  (nothing placed in the path)"
    elif state == "unavailable":
        line = "Not enough data in this frame to decide"
    draw.text((x0 + 18, y + 78), line, font=font(18), fill=TEXT)
    if walk.kind == "ahead":
        if track.first is not None and track.first <= index:
            text = f"First warning on the object: {walk.distances[track.first]:.2f} m away"
        else:
            text = "First warning on the object: not yet"
    else:
        started = sum(1 for first, _ in track.episodes if first <= index)
        text = f"Warnings so far: {started}"
    draw.text((x0 + 18, y + 112), text, font=font(20, True), fill=TEXT)


def draw_timeline(draw, walk, index, y):
    x0, x1 = PANEL_X + 86, PANEL_X + PANEL_W
    duration = walk.times_s[-1] or 1.0
    draw.text((PANEL_X, y), "Whole walk", font=font(15), fill=MUTED)

    def x_at(t):
        return x0 + (x1 - x0) * t / duration

    if walk.kind == "ahead":
        for mark in (2.0, 1.0):
            crossing = next((i for i, d in enumerate(walk.distances) if d <= mark), None)
            if crossing is not None:
                x = x_at(walk.times_s[crossing])
                draw.line((x, y + 22, x, y + 104), fill=MUTED, width=1)
                draw.text((x + 3, y), f"{mark:g} m", font=font(15), fill=MUTED)
    for lane, method in enumerate(METHODS):
        top = y + 26 + lane * 40
        draw.text((PANEL_X, top + 2), SHORT[method], font=font(17, True), fill=TEXT)
        draw.rectangle((x0, top, x1, top + 26), fill=TRACK)
        track = walk.tracks[method]
        for frame, state in enumerate(track.states):
            if state == "available":
                continue
            start = x_at(walk.times_s[frame])
            end = x_at(walk.times_s[frame + 1]) if frame + 1 < len(walk.times_s) else x1
            colour = PURPLE if state == "unavailable" else warning_colour(walk, method, frame)
            draw.rectangle((start, top, max(start + 1, end), top + 26), fill=colour)
    cursor = x_at(walk.times_s[index])
    draw.line((cursor, y + 20, cursor, y + 108), fill=TEXT, width=3)


def draw_legend(draw, walk, y):
    x = PANEL_X
    items = ((RED, "warning on the object"), (ORANGE, "warning elsewhere"), (PURPLE, "no data"))
    if walk.kind != "ahead":
        items = ((ORANGE, "warning with nothing in the path"), (PURPLE, "no data"))
    for colour, text in items:
        draw.rectangle((x, y + 4, x + 16, y + 20), fill=colour)
        draw.text((x + 24, y), text, font=font(16), fill=TEXT)
        x += 40 + int(draw.textlength(text, font=font(16)))
    draw.text((PANEL_X, y + 26), "Cyan: the 0.8 m lane, 0.75-2 m ahead, that both methods watch.  "
              "Pink: what LiDAR found.", font=font(15), fill=MUTED)
    draw.text((PANEL_X, y + 50), "Beeps: high = the LiDAR method starts a warning, low = camera only starts one.",
              font=font(15), fill=MUTED)


def walk_frame(walk, index, picture):
    canvas = Image.new("RGB", SIZE, BG)
    canvas.paste(draw_camera(picture.copy(), walk, index), (0, 0))
    draw_panel(canvas, walk, index)
    return canvas


def card_image(title, lines, footer=()):
    canvas = Image.new("RGB", SIZE, BG)
    draw = ImageDraw.Draw(canvas)
    draw.text((90, 120), title, font=font(42, True), fill=TEXT)
    y = 210
    for line in lines:
        draw.text((90, y), line, font=font(26), fill=TEXT)
        y += 46
    y = max(y + 30, 560)
    for line in footer:
        draw.text((90, y), line, font=font(19), fill=MUTED)
        y += 32
    return canvas


CAVEATS = ("Development walk: the methods were tuned on recordings like this one. "
           "Final numbers come from new, held-out walks.",
           "Recorded on an iPhone and replayed offline on a computer. Not a live phone test.")


def intro_card():
    return card_image("Bagdar: what a phone's depth sensor adds", (
        "Bagdar warns blind and low-vision people about obstacles ahead.",
        "Each clip replays one recorded walk through two warning methods:",
        "•  Depth sensor (LiDAR) + camera: the iPhone's LiDAR measures real distances.",
        "•  Camera only (YOLO + MiDaS): like the Bagdar app on phones without one.",
        "Red means a warning about the object; orange, a warning about something else.",
    ), CAVEATS[1:])


def title_card(walk):
    lines = [line for line in (walk.note, f"Recorded walk: {walk.id}") if line]
    return card_image(walk.title, lines)


def warnings(count):
    return f"{count} warning" + ("" if count == 1 else "s")


def lead_line(walk):
    """How much earlier the LiDAR method's first warning on the object came, in seconds."""
    depth, camera = walk.tracks[DEPTH_METHOD].first, walk.tracks[CAMERA_METHOD].first
    if depth is None and camera is None:
        return None
    if depth is None:
        return "The LiDAR method never warned about the object on this walk."
    if camera is None:
        return "Camera only never warned about the object on this walk."
    lead = walk.times_s[camera] - walk.times_s[depth]
    if lead >= 0.05:
        return f"The LiDAR method warned {lead:.1f} s earlier on this walk."
    if lead <= -0.05:
        return f"Camera only warned {-lead:.1f} s earlier on this walk."
    return "Both warned at the same moment on this walk."


def end_card(walk):
    lines = []
    for method in METHODS:
        track = walk.tracks[method]
        if walk.kind == "ahead":
            result = (f"first warning on the object {walk.distances[track.first]:.2f} m away"
                      if track.first is not None else "no warning on the object")
            lines.append(f"{NAMES[method]}: {result}")
            if track.off_object_episodes:
                lines.append(f"      plus {warnings(track.off_object_episodes)} about something else")
        else:
            lines.append(f"{NAMES[method]}: {warnings(len(track.episodes))} with nothing in the path")
    if walk.kind == "ahead" and (lead := lead_line(walk)):
        lines += ["", lead]
    return card_image("Result on this walk", lines, CAVEATS)


# ---- Video and audio ----------------------------------------------------------------------


def schedule(times_s, fps=FPS):
    """For each output frame k, shown at k / fps, the latest source frame at or before that time."""
    chosen, source = [], 0
    for k in range(int(math.floor(times_s[-1] * fps + 1e-9)) + 1):
        now = k / fps
        while source + 1 < len(times_s) and times_s[source + 1] <= now + 1e-9:
            source += 1
        chosen.append(source)
    return chosen


def video_pictures(archive, prefix, count):
    """The walk's camera frames, upright and scaled to VIDEO_SIZE, decoded as the frozen replay does."""
    entry = archive_file(archive, prefix + "rgb.mp4", MAX_VIDEO_BYTES)
    with tempfile.TemporaryDirectory(prefix="bagdar-demo-") as temporary:
        video = Path(temporary) / "rgb.mp4"
        with archive.open(entry) as source, video.open("xb") as target:
            shutil.copyfileobj(source, target)
        width, height = VIDEO_SIZE
        command = ["ffmpeg", "-v", "error", "-xerror", "-ignore_editlist", "1", "-noautorotate", "-i", str(video),
                   "-map", "0:v:0", "-fps_mode", "passthrough", "-vf", f"transpose=1,scale={width}:{height}",
                   "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"]
        with tempfile.TemporaryFile() as errors, subprocess.Popen(
                command, stdout=subprocess.PIPE, stderr=errors) as process:
            size, produced = width * height * 3, 0
            try:
                while pixels := process.stdout.read(size):
                    if len(pixels) != size:
                        raise ValueError("truncated video frame")
                    produced += 1
                    yield Image.frombytes("RGB", VIDEO_SIZE, pixels)
                if process.wait() != 0:
                    errors.seek(0)
                    raise RuntimeError(errors.read().decode(errors="replace"))
                if produced != count:
                    raise ValueError(f"decoded {produced} video frames, expected {count}")
            finally:
                if process.poll() is None:
                    process.kill()


class Card:
    def __init__(self, image, seconds):
        self.image, self.count = image, round(seconds * FPS)

    def beeps(self):
        return []

    def frames(self):
        for _ in range(self.count):
            yield self.image


class WalkClip:
    def __init__(self, walk):
        self.walk = walk
        self.order = schedule(walk.times_s)
        self.count = len(self.order)

    def beeps(self):
        return [(self.walk.times_s[first], PITCH_HZ[method])
                for method in METHODS for first, _ in self.walk.tracks[method].episodes]

    def frames(self):
        walk = self.walk
        with ZipFile(walk.archive_path) as archive, closing(
                video_pictures(archive, walk.prefix, len(walk.rows))) as pictures:
            index, picture = -1, None
            for wanted in self.order:
                while index < wanted:
                    picture, index = next(pictures), index + 1
                yield walk_frame(walk, index, picture)
            for _ in pictures:  # decode to the end so the frame count is checked
                pass


def audio_track(segments, sample_rate=SAMPLE_RATE):
    total = sum(segment.count for segment in segments)
    samples = np.zeros(int(math.ceil(total / FPS * sample_rate)), dtype=np.float32)
    length = int(BEEP_S * sample_rate)
    ramp = np.minimum(1.0, np.minimum(np.arange(length), np.arange(length)[::-1]) / (0.01 * sample_rate))
    offset = 0
    for segment in segments:
        for time_s, pitch in segment.beeps():
            start = int(round((offset / FPS + time_s) * sample_rate))
            end = min(len(samples), start + length)
            if start < end:
                tone = 0.3 * np.sin(2 * np.pi * pitch * np.arange(end - start) / sample_rate) * ramp[:end - start]
                samples[start:end] += tone.astype(np.float32)
        offset += segment.count
    return np.clip(samples, -1.0, 1.0)


def write_wav(path, samples, sample_rate=SAMPLE_RATE):
    with wave.open(str(path), "wb") as stream:
        stream.setnchannels(1)
        stream.setsampwidth(2)
        stream.setframerate(sample_rate)
        stream.writeframes((samples * 32767).astype("<i2").tobytes())


def render(segments, output):
    output = Path(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    partial = output.with_name(output.stem + ".partial.mp4")
    with tempfile.TemporaryDirectory(prefix="bagdar-demo-audio-") as temporary:
        audio = Path(temporary) / "beeps.wav"
        write_wav(audio, audio_track(segments))
        command = ["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "rgb24",
                   "-s", f"{SIZE[0]}x{SIZE[1]}", "-r", str(FPS), "-i", "pipe:0", "-i", str(audio),
                   "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p",
                   "-c:a", "aac", "-b:a", "128k", "-shortest", "-movflags", "+faststart", str(partial)]
        with subprocess.Popen(command, stdin=subprocess.PIPE) as process:
            try:
                for segment in segments:
                    for image in segment.frames():
                        process.stdin.write(image.tobytes())
            finally:
                process.stdin.close()
            if process.wait() != 0:
                raise RuntimeError(f"ffmpeg failed writing {output}")
    partial.replace(output)
    return output


# ---- Command line -------------------------------------------------------------------------


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("walks", nargs="*", help="walk ids from walks.json; without any, render the reel")
    parser.add_argument("--replay", type=Path, default=DEFAULT_REPLAY, help="folder of per-frame JSONL rows")
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--walks-file", type=Path, default=WALKS)
    parser.add_argument("--people", type=Path, default=DEFAULT_PEOPLE, help="privacy_scan.py people.json")
    parser.add_argument("--allow-people", action="store_true", help="allow walks with people, for a private video")
    parser.add_argument("--all", action="store_true", help="every walk in walks.json (use with --no-video)")
    parser.add_argument("--no-video", action="store_true", help="write summary.json only")
    parser.add_argument("--on-object-m", type=float, default=ON_OBJECT_M,
                        help="how close a warning must point to the object to count as on it")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    for program in ("ffmpeg", "ffprobe"):
        if shutil.which(program) is None:
            raise SystemExit(f"{program} is missing from PATH")
    known = {walk["id"]: walk for walk in read_walks(args.walks_file)["walks"]}
    reel = {walk_id: (walk_id, title, note) for walk_id, title, note in REEL}
    if args.all:
        args.walks = list(known)
    chosen = list(REEL) if not args.walks else [reel.get(walk_id, (walk_id, None, None)) for walk_id in args.walks]
    unknown = [walk_id for walk_id, _, _ in chosen if walk_id not in known]
    if unknown:
        raise SystemExit(f"not in walks.json: {', '.join(unknown)}")
    if not args.no_video:
        check_privacy([walk_id for walk_id, _, _ in chosen], args.people, args.allow_people)
    walks = []
    for walk_id, title, note in chosen:
        walk = known[walk_id]
        title = title or f"{walk['object'] or 'Nothing placed'} ({walk['kind']})"
        note = note or (walk.get("notes") or "")
        print(f"{walk_id}: reading decisions, video and LiDAR floor", flush=True)
        walks.append(Walk(walk, title, note, args.replay, args.captures, args.on_object_m))
    outputs = []
    if args.no_video:
        args.output.mkdir(parents=True, exist_ok=True)
    elif args.walks:
        for walk in walks:
            segments = [Card(title_card(walk), TITLE_S), WalkClip(walk), Card(end_card(walk), END_S)]
            outputs.append(render(segments, args.output / f"{walk_stem(walk.id)}.mp4"))
    else:
        segments = [Card(intro_card(), INTRO_S)]
        for walk in walks:
            segments += [Card(title_card(walk), TITLE_S), WalkClip(walk), Card(end_card(walk), END_S)]
        outputs.append(render(segments, args.output / "reel.mp4"))
    summary = {"rows": str(args.replay), "within_m": WITHIN_M, "on_object_m": args.on_object_m,
               "methods": {method: NAMES[method] for method in METHODS},
               "videos": [path.name for path in outputs], "walks": [walk.summary() for walk in walks]}
    (args.output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    for path in outputs:
        print(path)


if __name__ == "__main__":
    main()

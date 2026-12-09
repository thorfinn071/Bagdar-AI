"""A page to review every warning the app replay produced.

For each warning in replay.jsonl (the live stream and the simulated YOLO object stream), the page
shows:

- the camera frame the app had, upright, with YOLO boxes, the top of the depth view and the
  low-obstacle lane (0.8-1.8 m ahead, 80 cm wide; the slice part from 1.2 m is outlined);
- the four camera frames before it, for context;
- the MiDaS map of the depth frame that spoke, with the same lane;
- what the app saw: analyser hazards, plane fit, low-obstacle fraction, tracks, the walk's kind and
  the LiDAR-derived distance to the object.

You mark each warning right, wrong or unsure. The page keeps the marks in the browser and saves
them as a JSON file. Nothing leaves the computer: the page is local files only.

    python -B tool/app_replay/review_page.py                    # output/app-replay/review/index.html
    python -B tool/app_replay/review_page.py --only second-test # walks whose id contains the text

The frames are recordings of real corridors and can show people. Keep output/ out of anything you
share.
"""

import argparse
from collections import defaultdict
import html
import json
import math
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

from walk_geometry import REPO, read_walks, walk_stem

DEFAULT_LOG = REPO / "output" / "app-replay" / "replay.jsonl"
DEFAULT_INPUTS = REPO / "output" / "app-replay" / "inputs"
DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "review"
LOG_FORMAT = "bagdar-app-replay-log-v1"
INPUTS_FORMAT = "bagdar-app-replay-inputs-v1"

# lib/utils/low_obstacle_detector.dart and lib/models/constants.dart
CAMERA_HEIGHT_M = 1.35
PORTRAIT_ASPECT = 3 / 4
FOCAL_PER_LONG_SIDE = 0.72
LANE_NEAR_M, LANE_FAR_M, LANE_HALF_WIDTH_M = 0.8, 1.8, 0.4
BAND_NEAR_M = 1.2
# Objects named in alerts need confidence 0.6 (docs/bagdar-speech-policy.md).
NAMED_CONFIDENCE = 0.6

CONTEXT_STEPS_US = (1_200_000, 800_000, 400_000)
STREAM_TITLES = {
    "live": "Live: what the Core app says",
    "object_sim": "YOLO objects: switched off in Core, simulated",
}
KIND_CONTEXT = {
    "empty": "Nothing was placed on this walk.",
    "beside": "The object is beside the path, not ahead.",
    "ahead": "The object is ahead on the path.",
}


def floor_forward(v, pitch_deg):
    """Floor distance ahead seen at image row v (0 top, 1 bottom), or inf above the horizon.

    Same camera model as LowObstacleDetector.analyzeFrame: equal to h / tan(theta + atan(ty)).
    """
    theta = math.radians(90 - pitch_deg)
    ty = (v - 0.5) / FOCAL_PER_LONG_SIDE
    inv_z = (ty * math.cos(theta) + math.sin(theta)) / CAMERA_HEIGHT_M
    if inv_z <= 1e-3:
        return math.inf, math.inf
    z = 1 / inv_z
    return z * (math.cos(theta) - ty * math.sin(theta)), z


def lane_mask(height, width, pitch_deg, v_top=0.0, v_bottom=1.0):
    """0 outside the lane, 1 in its near part (0.8-1.2 m), 2 in the slice part (1.2-1.8 m)."""
    mask = np.zeros((height, width), dtype=np.uint8)
    if not math.isfinite(pitch_deg):
        return mask
    tx = ((np.arange(width) + 0.5) / width - 0.5) * PORTRAIT_ASPECT / FOCAL_PER_LONG_SIDE
    for row in range(height):
        v = v_top + (row + 0.5) / height * (v_bottom - v_top)
        forward, z = floor_forward(v, pitch_deg)
        if not LANE_NEAR_M <= forward <= LANE_FAR_M:
            continue
        inside = np.abs(tx * z) <= LANE_HALF_WIDTH_M
        mask[row, inside] = 2 if forward >= BAND_NEAR_M else 1
    return mask


def tint(image, mask):
    pixels = np.asarray(image.convert("RGB")).astype(np.float32)
    for value, colour in ((1, (255, 220, 0)), (2, (255, 120, 0))):
        where = mask == value
        pixels[where] = pixels[where] * 0.65 + np.array(colour, dtype=np.float32) * 0.35
    return Image.fromarray(pixels.round().clip(0, 255).astype(np.uint8))


def distance_ticks(draw, height, pitch_deg, v_top=0.0, v_bottom=1.0):
    if not math.isfinite(pitch_deg):
        return
    for metres in (1, 2, 3, 4):
        previous = None
        for row in range(height):
            v = v_top + (row + 0.5) / height * (v_bottom - v_top)
            forward, _ = floor_forward(v, pitch_deg)
            if previous is not None and previous >= metres > forward:
                draw.line([(0, row), (14, row)], fill=(0, 255, 255), width=2)
                draw.text((17, row - 6), f"{metres} m", fill=(0, 255, 255))
                break
            previous = forward


class WalkInputs:
    """The exported camera frames and MiDaS maps for one walk."""

    def __init__(self, inputs, walk_id):
        stem = walk_stem(walk_id)
        meta_path = inputs / f"{stem}.json"
        if not meta_path.exists():
            raise SystemExit(f"{walk_id}: no exported inputs at {meta_path}; run export_inputs.py")
        self.meta = json.loads(meta_path.read_text(encoding="utf-8"))
        if self.meta.get("format") != INPUTS_FORMAT:
            raise SystemExit(f"{meta_path}: expected {INPUTS_FORMAT}")
        width, height = self.meta["luma_size"]
        size = self.meta["map_size"]
        self.frames = self.meta["frames"]
        self.luma = np.memmap(inputs / f"{stem}.y8", dtype=np.uint8, mode="r",
                              shape=(len(self.frames), height, width))
        self.depth = np.memmap(inputs / f"{stem}.f32", dtype="<f4", mode="r",
                               shape=(self.meta["depth_frames"], size, size))
        self.by_frame = {row["frame"]: index for index, row in enumerate(self.frames)}

    def index_at(self, t_us):
        """The last camera frame at or before t_us."""
        found = 0
        for index, row in enumerate(self.frames):
            if row["t_us"] > t_us:
                break
            found = index
        return found

    def upright(self, index):
        native = Image.fromarray(np.asarray(self.luma[index]), mode="L")
        return native.transpose(Image.Transpose.ROTATE_270)  # export_inputs.py's upright frame


def camera_image(inputs, index, pitch, crop):
    image = inputs.upright(index)
    width, height = image.size
    image = tint(image, lane_mask(height, width, pitch))
    draw = ImageDraw.Draw(image)
    distance_ticks(draw, height, pitch)
    top = round(crop * height)
    for x in range(0, width, 12):
        draw.line([(x, top), (x + 6, top)], fill=(0, 200, 255), width=2)
    draw.text((width - 120, top + 3), "depth view below", fill=(0, 200, 255))
    for label, score, x1, y1, x2, y2 in inputs.frames[index]["detections"]:
        colour = (255, 60, 60) if score >= NAMED_CONFIDENCE else (200, 120, 255)
        draw.rectangle([x1 * width, y1 * height, x2 * width, y2 * height], outline=colour, width=2)
        draw.text((x1 * width + 3, y1 * height + 2), f"{label} {score:.2f}", fill=colour)
    return image


def depth_image(inputs, depth_index, pitch, crop, width):
    raw = np.asarray(inputs.depth[depth_index], dtype=np.float32)
    finite = raw[np.isfinite(raw)]
    scale = float(np.percentile(finite, 95)) if finite.size else 1.0
    grey = (np.nan_to_num(raw / scale if scale > 0 else raw) * 255).clip(0, 255).astype(np.uint8)
    height = max(1, round(width * 4 / 3 * (1 - crop)))  # the crop's shape in the upright frame
    image = Image.fromarray(grey, mode="L").resize((width, height), Image.Resampling.NEAREST)
    image = tint(image, lane_mask(height, width, pitch, v_top=crop))
    distance_ticks(ImageDraw.Draw(image), height, pitch, v_top=crop)
    return image


def read_log(path):
    run, walks = None, {}
    with Path(path).open(encoding="utf-8") as stream:
        for number, line in enumerate(stream, 1):
            event = json.loads(line)
            kind = event["type"]
            if kind == "run":
                if run is not None or event.get("format") != LOG_FORMAT:
                    raise SystemExit(f"{path}:{number}: expected one {LOG_FORMAT} run header")
                run = event
                continue
            if run is None:
                raise SystemExit(f"{path}: the log does not start with a run header")
            if kind == "walk":
                walks[event["walk"]] = {"header": event, "camera": [], "depth": [], "dispatch": []}
            elif kind == "camera_frame":
                walks[event["walk"]]["camera"].append(event)
            elif kind == "depth_frame":
                walks[event["walk"]]["depth"].append(event)
            elif kind == "dispatch":
                walks[event["walk"]]["dispatch"].append(event)
    if run is None:
        raise SystemExit(f"{path} is empty")
    return run, walks


def last_at(events, t_us):
    found = None
    for event in events:
        if event["t_us"] > t_us:
            break
        found = event
    return found


def describe_depth(event):
    if event is None:
        return ["No depth frame yet."]
    low = event.get("low") or {}
    plane = event.get("plane") or {}
    lines = [
        f"Depth frame at {event['t_us'] / 1e6:.2f} s: pitch {event['pitch']:.1f}°, crop {event['crop']:.2f}.",
        "Plane fit: " + ("accepted" if plane.get("accepted") else f"rejected ({plane.get('reason')})"),
    ]
    if event.get("rejection"):
        lines.append(f"Frame rejected: {event['rejection']}")
    hazards = ", ".join(f"{h['type']} {h['zone']} {h['score']:.2f}" for h in event.get("analyser", []))
    lines.append(f"Analyser: {hazards or 'nothing'}")
    alerts = ", ".join(f"{a['type']} {a['zone']}" + (" critical" if a.get("critical") else "")
                       for a in event.get("alerts", []))
    lines.append(f"Passed on: {alerts or 'nothing'}")
    if low:
        fraction = low.get("lane_fraction")
        lines.append("Low-obstacle lane: " + ("not measured" if fraction is None else f"{fraction:.2f} raised")
                     + (", hit" if low.get("hit") else "") + (", confirmed" if low.get("confirmed") else ""))
    return lines


def card_id(warning):
    return f"{warning['walk']}|{warning['stream']}|{warning['t_us']}|{warning['speech_key']}"


def build(log, inputs_dir, output, walks_path=None, only=""):
    run, logged = read_log(log)
    catalogue = {walk["id"]: walk for walk in read_walks(walks_path)["walks"]} if walks_path else {}
    images = output / "img"
    images.mkdir(parents=True, exist_ok=True)
    cards, counts = [], defaultdict(int)
    for walk_id, walk in logged.items():
        if only and only not in walk_id or not walk["dispatch"]:
            continue
        inputs = WalkInputs(inputs_dir, walk_id)
        info = catalogue.get(walk_id, {})
        kind = walk["header"]["kind"]
        for number, warning in enumerate(sorted(walk["dispatch"], key=lambda e: e["t_us"])):
            t_us = warning["t_us"]
            depth = last_at(walk["depth"], t_us)
            camera = last_at(walk["camera"], t_us)
            pitch = depth["pitch"] if depth else math.nan
            crop = depth["crop"] if depth else 0.55
            index = inputs.index_at(t_us)
            stem = f"{walk_stem(walk_id)}_{number:02d}"
            camera_image(inputs, index, pitch, crop).save(images / f"{stem}_camera.jpg", quality=85)
            strip = []
            for step, back in enumerate(CONTEXT_STEPS_US):
                before = inputs.index_at(max(0, t_us - back))
                inputs.upright(before).resize((120, 160)).save(images / f"{stem}_ctx{step}.jpg", quality=80)
                strip.append((f"img/{stem}_ctx{step}.jpg", (t_us - inputs.frames[before]["t_us"]) / 1e6))
            depth_src = None
            if depth is not None and depth["frame"] in inputs.by_frame:
                depth_index = inputs.frames[inputs.by_frame[depth["frame"]]].get("depth")
                if depth_index is not None:
                    depth_image(inputs, depth_index, pitch, crop, 480).save(images / f"{stem}_depth.png")
                    depth_src = f"img/{stem}_depth.png"
            target = camera["target_m"] if camera else None
            context = KIND_CONTEXT[kind]
            if info.get("real_hazard"):
                context = "Ends at a real hazard: a warning here is right."
            if info.get("object"):
                context += f" Object: {info['object']}."
            if target is not None:
                context += f" LiDAR puts it {target:.2f} m away at this moment."
            tracks = ", ".join(f"{t['label']} {t['dist']} {t['conf']:.2f}" for t in (camera or {}).get("tracks", []))
            counts[(warning["stream"], kind)] += 1
            cards.append({
                "id": card_id(warning),
                "walk": walk_id,
                "kind": kind,
                "stream": warning["stream"],
                "t": t_us / 1e6,
                "speech_key": warning["speech_key"],
                "rule": warning.get("rule"),
                "priority": warning.get("priority"),
                "source": warning.get("source"),
                "context": context,
                "note": info.get("note"),
                "tracks": tracks or "none",
                "depth_lines": describe_depth(depth),
                "camera_src": f"img/{stem}_camera.jpg",
                "camera_t": inputs.frames[index]["t_us"] / 1e6,
                "strip": strip,
                "depth_src": depth_src,
            })
    if not cards:
        raise SystemExit("no warnings to review: check --log and --only")
    output.mkdir(parents=True, exist_ok=True)
    (output / "index.html").write_text(page(run, cards, counts), encoding="utf-8")
    (output / "warnings.json").write_text(json.dumps(
        {"format": "bagdar-app-replay-review-v1", "commit": run.get("commit"), "lib_changes": run.get("lib_changes"),
         "warnings": [{k: card[k] for k in ("id", "walk", "kind", "stream", "t", "speech_key", "rule")}
                      for card in cards]}, indent=1), encoding="utf-8")
    return cards


def page(run, cards, counts):
    esc = html.escape
    rows = "".join(
        f"<tr><td>{esc(STREAM_TITLES.get(stream, stream))}</td><td>{kind}</td><td>{n}</td></tr>"
        for (stream, kind), n in sorted(counts.items()))
    body = []
    for card in cards:
        strip = "".join(f'<figure><img src="{esc(src)}" alt="Camera {age:.1f} s before"><figcaption>−{age:.1f} s'
                        f"</figcaption></figure>" for src, age in card["strip"])
        depth = (f'<figure><img src="{esc(card["depth_src"])}" alt="MiDaS map, near is bright">'
                 "<figcaption>MiDaS map, near is bright</figcaption></figure>") if card["depth_src"] else \
            "<p>No depth map for this moment.</p>"
        note = f"<li>Walk note: {esc(card['note'])}</li>" if card["note"] else ""
        lines = "".join(f"<li>{esc(line)}</li>" for line in card["depth_lines"])
        body.append(f"""
<section class="card" data-id="{esc(card['id'])}" data-stream="{esc(card['stream'])}" data-kind="{card['kind']}">
  <h2>{esc(card['speech_key'])} <small>{card['t']:.2f} s · {esc(card['walk'])}</small></h2>
  <p class="meta">{esc(STREAM_TITLES.get(card['stream'], card['stream']))} · {esc(str(card['priority']))}
   · rule {esc(str(card['rule']))} · {esc(str(card['source']))}</p>
  <div class="images">
    <figure><img src="{esc(card['camera_src'])}" alt="Camera frame at the warning">
      <figcaption>Camera at {card['camera_t']:.2f} s. Yellow: lane 0.8–1.2 m; orange: slices 1.2–1.8 m.
      Red boxes: YOLO ≥ 0.6.</figcaption></figure>
    {depth}
  </div>
  <div class="strip">{strip}</div>
  <ul>
    <li>{esc(card['context'])}</li>{note}
    <li>Tracks: {esc(card['tracks'])}</li>
    {lines}
  </ul>
  <fieldset><legend>Was this warning right?</legend>
    <label><input type="radio" name="v-{esc(card['id'])}" value="right"> Right</label>
    <label><input type="radio" name="v-{esc(card['id'])}" value="wrong"> Wrong</label>
    <label><input type="radio" name="v-{esc(card['id'])}" value="unsure"> Unsure</label>
    <label class="why">Why <input type="text" class="why" aria-label="Why"></label>
  </fieldset>
</section>""")
    commit = esc(str(run.get("commit")))
    return f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<title>Bagdar replay warnings</title>
<style>
body {{ font: 15px/1.45 system-ui, sans-serif; margin: 0 auto; max-width: 1100px; padding: 16px; color: #111; }}
.card {{ border: 1px solid #ccc; border-radius: 6px; padding: 12px 16px; margin: 18px 0; }}
.card.marked {{ border-color: #2a7; }}
h2 {{ font-size: 18px; margin: 0; }} h2 small {{ font-weight: normal; color: #555; }}
.meta {{ color: #444; margin: 4px 0 10px; }}
.images, .strip {{ display: flex; gap: 12px; flex-wrap: wrap; align-items: flex-start; }}
figure {{ margin: 0; }} figcaption {{ font-size: 13px; color: #444; max-width: 480px; }}
.images img {{ width: 480px; max-width: 100%; }}
fieldset {{ border: 1px solid #ddd; }} label {{ margin-right: 14px; }} input.why {{ width: 420px; max-width: 100%; }}
.bar {{ position: sticky; top: 0; background: #fff; padding: 8px 0; border-bottom: 1px solid #ddd; z-index: 1; }}
table {{ border-collapse: collapse; }} td, th {{ border: 1px solid #ccc; padding: 3px 8px; }}
</style></head><body>
<h1>Replay warnings to review</h1>
<p>Software replay of the dev walks, commit <code>{commit}</code>. Not a phone result.
The frames show real corridors and can show people: keep this folder private.</p>
<table><tr><th>Stream</th><th>Walk kind</th><th>Warnings</th></tr>{rows}</table>
<div class="bar">
  <label>Stream <select id="stream"><option value="">all</option><option value="live">live</option>
    <option value="object_sim">object_sim</option></select></label>
  <label>Walk <select id="kind"><option value="">all</option><option>empty</option><option>beside</option>
    <option>ahead</option></select></label>
  <label><input type="checkbox" id="unmarked"> Unmarked only</label>
  <span id="tally"></span>
  <button id="save">Save marks</button>
  <label>Load marks <input type="file" id="load" accept=".json"></label>
</div>
{''.join(body)}
<script>
const KEY = "bagdar-replay-review:{commit}";
const marks = JSON.parse(localStorage.getItem(KEY) || "{{}}");
const cards = [...document.querySelectorAll(".card")];
function store() {{ localStorage.setItem(KEY, JSON.stringify(marks)); tally(); filter(); }}
function show(card) {{
  const m = marks[card.dataset.id] || {{}};
  card.querySelectorAll("input[type=radio]").forEach(r => r.checked = r.value === m.verdict);
  card.querySelector("input.why").value = m.why || "";
  card.classList.toggle("marked", !!m.verdict);
}}
function tally() {{
  const n = {{right: 0, wrong: 0, unsure: 0}};
  Object.values(marks).forEach(m => {{ if (m.verdict) n[m.verdict]++; }});
  document.getElementById("tally").textContent =
    `${{n.right}} right, ${{n.wrong}} wrong, ${{n.unsure}} unsure, ${{cards.length - n.right - n.wrong - n.unsure}} unmarked`;
}}
function filter() {{
  const s = document.getElementById("stream").value, k = document.getElementById("kind").value;
  const u = document.getElementById("unmarked").checked;
  cards.forEach(c => {{
    const m = marks[c.dataset.id] || {{}};
    c.hidden = (s && c.dataset.stream !== s) || (k && c.dataset.kind !== k) || (u && !!m.verdict);
  }});
}}
cards.forEach(card => {{
  show(card);
  card.addEventListener("change", e => {{
    const m = marks[card.dataset.id] || (marks[card.dataset.id] = {{}});
    if (e.target.type === "radio") m.verdict = e.target.value; else m.why = e.target.value;
    card.classList.toggle("marked", !!m.verdict); store();
  }});
}});
["stream", "kind", "unmarked"].forEach(id => document.getElementById(id).addEventListener("change", filter));
document.getElementById("save").addEventListener("click", () => {{
  const blob = new Blob([JSON.stringify({{format: "bagdar-app-replay-marks-v1", commit: "{commit}", marks}}, null, 1)],
                        {{type: "application/json"}});
  const a = document.createElement("a"); a.href = URL.createObjectURL(blob); a.download = "review-marks.json"; a.click();
}});
document.getElementById("load").addEventListener("change", async e => {{
  const data = JSON.parse(await e.target.files[0].text());
  Object.assign(marks, data.marks || {{}}); cards.forEach(show); store();
}});
tally(); filter();
</script>
</body></html>
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--log", type=Path, default=DEFAULT_LOG)
    parser.add_argument("--inputs", type=Path, default=DEFAULT_INPUTS)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    parser.add_argument("--only", default="", help="only walks whose id contains this text")
    args = parser.parse_args()
    from walk_geometry import WALKS
    cards = build(args.log, args.inputs, args.output, walks_path=WALKS, only=args.only)
    by_stream = defaultdict(int)
    for card in cards:
        by_stream[card["stream"]] += 1
    print(f"wrote {args.output / 'index.html'}: {len(cards)} warnings "
          + ", ".join(f"{stream} {n}" for stream, n in sorted(by_stream.items())))


if __name__ == "__main__":
    main()

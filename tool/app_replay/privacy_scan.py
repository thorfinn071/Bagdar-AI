"""First-pass privacy scan of the dev walks before any of them is shared.

- People: YOLO `person` detections in the exported camera frames (10 Hz), per walk, with a contact
  sheet of the most confident frame of each walk to look at.
- Archives: whether each Stray Scanner video has an audio track or location, device or date tags.

    python -B tool/app_replay/privacy_scan.py   # writes output/app-replay/privacy/report.md

YOLO misses small, distant and partly hidden people, and the exported frames are every 6th frame.
This finds walks to check by eye; it does not clear a walk for publication.
"""

import argparse
from collections import defaultdict
import json
from pathlib import Path
from zipfile import ZipFile

from PIL import Image, ImageDraw

import review_page as rp
from walk_geometry import DEFAULT_CAPTURES, REPO, WALKS, read_walks, walk_stem

DEFAULT_OUTPUT = REPO / "output" / "app-replay" / "privacy"
PERSON_CONFIDENCE = 0.4
VIDEO_TAGS = {
    "audio track": b"soun",
    "location": b"\xa9xyz",
    "QuickTime location": b"com.apple.quicktime.location",
    "device make": b"com.apple.quicktime.make",
    "device model": b"com.apple.quicktime.model",
    "creation date": b"\xa9day",
}


def people(frames, threshold=PERSON_CONFIDENCE):
    """Frames with a person: count, best (confidence, frame index), first and last time in s."""
    hits = [(det[1], index, frame["t_us"]) for index, frame in enumerate(frames)
            for det in frame["detections"] if det[0] == "person" and det[1] >= threshold]
    if not hits:
        return None
    frames_with = len({index for _, index, _ in hits})
    best = max(hits)
    return {"frames": frames_with, "of": len(frames), "best": round(best[0], 2), "best_index": best[1],
            "from_s": round(min(t for *_, t in hits) / 1e6, 1), "to_s": round(max(t for *_, t in hits) / 1e6, 1)}


def video_tags(data):
    """Names of VIDEO_TAGS found in an MP4's moov box (start or end of the file)."""
    found = []
    boxes = b""
    for at in {data.find(b"moov"), data.rfind(b"moov")}:
        if at >= 0:
            boxes += data[at:at + 1_000_000]
    for name, tag in VIDEO_TAGS.items():
        if tag in boxes:
            found.append(name)
    return found


def scan(inputs_dir, captures, walks_path=WALKS):
    walks = read_walks(walks_path)["walks"]
    result = []
    for walk in walks:
        inputs = rp.WalkInputs(inputs_dir, walk["id"])
        archive = captures / walk["archive"]
        if not archive.exists():
            raise SystemExit(f"{walk['id']}: archive not found at {archive}")
        with ZipFile(archive) as zipped:
            names = zipped.namelist()
            video = next(n for n in names if n.endswith("rgb.mp4"))
            tags = video_tags(zipped.read(video))
            files = sorted({n.rsplit("/", 1)[-1] for n in names if not n.rsplit("/", 1)[-1][:1].isdigit()} - {""})
        result.append({"walk": walk["id"], "people": people(inputs.frames), "video_tags": tags, "files": files,
                       "inputs": inputs})
    return result


def contact_sheet(rows, path):
    tiles = []
    for row in rows:
        if not row["people"]:
            continue
        inputs = row["inputs"]
        index = row["people"]["best_index"]
        image = inputs.upright(index).convert("RGB")
        draw = ImageDraw.Draw(image)
        width, height = image.size
        for label, score, x1, y1, x2, y2 in inputs.frames[index]["detections"]:
            if label == "person":
                draw.rectangle([x1 * width, y1 * height, x2 * width, y2 * height], outline=(255, 0, 0), width=3)
        draw.rectangle([0, 0, width, 22], fill=(255, 255, 255))
        draw.text((4, 4), f"{row['walk']}  person {row['people']['best']}", fill=(0, 0, 0))
        tiles.append(image.resize((360, 480)))
    if not tiles:
        return False
    sheet = Image.new("RGB", (360 * min(3, len(tiles)), 480 * ((len(tiles) + 2) // 3)), "white")
    for i, tile in enumerate(tiles):
        sheet.paste(tile, ((i % 3) * 360, (i // 3) * 480))
    sheet.save(path, quality=85)
    return True


def markdown(rows):
    with_people = [r for r in rows if r["people"]]
    tagged = defaultdict(list)
    for row in rows:
        for tag in row["video_tags"]:
            tagged[tag].append(row["walk"])
    files = sorted({f for row in rows for f in row["files"]})
    lines = [
        "# Privacy scan of the dev walks",
        "",
        f"{len(rows)} walks. YOLO `person` at confidence {PERSON_CONFIDENCE} or more in the exported frames "
        f"(every 6th frame) of {len(with_people)} walks. A first pass, not a clearance.",
        "",
        "| Walk | Frames with a person | Best confidence | Seen from–to (s) |",
        "| --- | --- | --- | --- |",
        *(f"| `{r['walk']}` | {r['people']['frames']} of {r['people']['of']} | {r['people']['best']} "
          f"| {r['people']['from_s']}–{r['people']['to_s']} |" for r in with_people),
        "",
        "Video tags: " + ("; ".join(f"{tag} in {len(walks)} walks" for tag, walks in sorted(tagged.items()))
                          if tagged else "no audio track, location, device or date tag in any video."),
        "",
        "Files in the archives, besides the numbered depth and confidence frames: "
        + ", ".join(f"`{f}`" for f in files) + ".",
    ]
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--inputs", type=Path, default=rp.DEFAULT_INPUTS)
    parser.add_argument("--captures", type=Path, default=DEFAULT_CAPTURES)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    rows = scan(args.inputs, args.captures)
    args.output.mkdir(parents=True, exist_ok=True)
    report = markdown(rows)
    (args.output / "report.md").write_text(report, encoding="utf-8")
    (args.output / "people.json").write_text(json.dumps(
        [{k: v for k, v in r.items() if k != "inputs"} for r in rows], indent=1), encoding="utf-8")
    contact_sheet(rows, args.output / "people.jpg")
    print(report)


if __name__ == "__main__":
    main()

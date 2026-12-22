"""Download the chosen ARKitScenes files. Only depth frames next to a camera pose are fetched.

lowres_depth.zip holds 60 frames a second and the camera path about 10 poses a second, so each
needed depth image is read from the remote archive with an HTTP range request and checked against
the archive's CRC-32. The smaller archives are downloaded whole. Nothing is extracted to disk.
Uses the standard library only; run with `python -I`.
"""
import argparse
from bisect import bisect_left
from concurrent.futures import ThreadPoolExecutor, as_completed
from hashlib import file_digest
from http.client import HTTPSConnection
import io
import json
from pathlib import Path
import re
import struct
import threading
import time
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile
import zlib

REPO = Path(__file__).resolve().parents[2]
MANIFEST = Path(__file__).with_name("recordings.json")
DATA = REPO / "output/arkitscenes/raw"
HOST = "docs-assets.developer.apple.com"
ROOT = "/ml-research/datasets/arkitscenes/v1/raw"
WHOLE = ("lowres_wide.traj", "lowres_wide_intrinsics.zip", "confidence.zip", "highres_depth.zip")
DEPTH = "lowres_depth_at_poses.zip"
MAX_POSE_SKEW_S = 0.0095  # a 60 Hz frame is at most 8.3 ms from any pose time
_local = threading.local()


def get(path, start=None, end=None, attempts=7):
    """One GET on a kept-alive connection. end is exclusive."""
    headers = {} if start is None else {"Range": f"bytes={start}-{end - 1}"}
    for attempt in range(attempts):
        try:
            connection = getattr(_local, "connection", None)
            if connection is None:
                connection = _local.connection = HTTPSConnection(HOST, timeout=20)
            connection.request("GET", path, headers=headers)
            response = connection.getresponse()
            body = response.read()
            if response.status != (200 if start is None else 206):
                raise OSError(f"HTTP {response.status} for {path}")
            if start is not None and len(body) != end - start:
                raise OSError("Short range")
            return body
        except Exception:
            _local.connection = None
            if attempt == attempts - 1:
                raise
            time.sleep(min(30, 2 ** attempt))  # rides out a short network loss


def size(path, attempts=5):
    for attempt in range(attempts):
        try:
            connection = HTTPSConnection(HOST, timeout=20)
            connection.request("HEAD", path)
            response = connection.getresponse()
            response.read()
            if response.status != 200:
                raise OSError(f"HTTP {response.status} for {path}")
            return int(response.headers["Content-Length"])
        except OSError:
            if attempt == attempts - 1:
                raise
            time.sleep(min(30, 2 ** attempt))


class Remote(io.RawIOBase):
    """Seekable view of a remote archive. The end, with the file list, is fetched once."""

    def __init__(self, path, tail=1 << 22):
        self.path, self.total, self.at = path, size(path), 0
        self.tail_at = max(0, self.total - tail)
        self.tail = get(path, self.tail_at, self.total)

    def seekable(self):
        return True

    def readable(self):
        return True

    def seek(self, offset, whence=0):
        self.at = offset + (0, self.at, self.total)[whence]
        return self.at

    def tell(self):
        return self.at

    def readinto(self, buffer):
        end = min(self.total, self.at + len(buffer))
        if end <= self.at:
            return 0
        if self.at >= self.tail_at:
            body = self.tail[self.at - self.tail_at:end - self.tail_at]
        else:
            body = get(self.path, self.at, end)
        buffer[:len(body)] = body
        self.at = end
        return len(body)


def stamp(name):
    match = re.fullmatch(r"(?:[\w-]+/)?\d+_(\d+\.\d+)\.(?:png|pincam)", name)
    if not match:
        raise ValueError(f"Unexpected file name: {name}")
    return float(match[1])


def pose_times(text):
    return [float(line.split()[0]) for line in text.splitlines() if line.strip()]


def at_poses(names, times, skew=MAX_POSE_SKEW_S):
    """The nearest frame to each pose time. A frame serves at most one pose."""
    frames = sorted((stamp(n), n) for n in names)
    stamps = [t for t, _ in frames]
    chosen = {}
    for t in times:
        i = bisect_left(stamps, t)
        near = min((j for j in (i - 1, i) if 0 <= j < len(stamps)), key=lambda j: abs(stamps[j] - t), default=None)
        if near is not None and abs(stamps[near] - t) <= skew:
            chosen.setdefault(frames[near][1], t)
    return chosen


def member(path, info, stop):
    raw = get(path, info.header_offset, stop)
    if raw[:4] != b"PK\3\4":
        raise ValueError("Bad local header")
    name, extra = struct.unpack("<HH", raw[26:30])
    data = raw[30 + name + extra:][:info.compress_size]
    if info.compress_type == ZIP_DEFLATED:
        data = zlib.decompress(data, -15)
    elif info.compress_type != ZIP_STORED:
        raise ValueError("Unexpected compression")
    if len(data) != info.file_size or zlib.crc32(data) != info.CRC:
        raise ValueError(f"Checksum mismatch: {info.filename}")
    return data


def frames(path, target, chooser, pool):
    """Copy chosen members of a remote archive into a small local one."""
    with ZipFile(io.BufferedReader(Remote(path))) as z:
        infos = [i for i in z.infolist() if not i.is_dir()]
        directory = z.start_dir
    starts = sorted(i.header_offset for i in infos) + [directory]
    following = dict(zip(starts, starts[1:]))
    by_name = {i.filename: i for i in infos}
    wanted = sorted(chooser(by_name))
    tmp = target.with_suffix(".tmp")
    jobs = pool.map(lambda n: (n, member(path, by_name[n], following[by_name[n].header_offset])), wanted)
    with ZipFile(tmp, "w", ZIP_STORED) as out:
        for name, data in jobs:
            out.writestr(Path(name).name, data)
    tmp.replace(target)
    return len(wanted), len(infos)


def whole(path, target, pool, part=1 << 22):
    """Download in parallel pieces. A dropped connection repeats one piece."""
    total = size(path)
    tmp = target.with_suffix(".tmp")
    with tmp.open("wb") as out:
        for body in pool.map(lambda start: get(path, start, min(total, start + part)), range(0, total, part)):
            out.write(body)
    if target.suffix == ".zip":
        with ZipFile(tmp) as z:
            if z.testzip() is not None:
                raise ValueError(f"Damaged archive: {target}")
    tmp.replace(target)


def fetch(r, pool):
    folder = DATA / r["video_id"]
    folder.mkdir(parents=True, exist_ok=True)
    root = f"{ROOT}/{r['fold']}/{r['video_id']}"
    for name in WHOLE:
        if not (folder / name).exists():
            whole(f"{root}/{name}", folder / name, pool)
    note = ""
    if not (folder / DEPTH).exists():
        times = pose_times((folder / "lowres_wide.traj").read_text(encoding="ascii"))
        kept, total = frames(f"{root}/lowres_depth.zip", folder / DEPTH, lambda names: at_poses(names, times), pool)
        note = f"{kept} of {total} depth frames, {len(times)} poses"
    files = {}
    for name in (*WHOLE, DEPTH):
        with (folder / name).open("rb") as f:
            files[name] = dict(bytes=(folder / name).stat().st_size, sha256=file_digest(f, "sha256").hexdigest())
    return files, note


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", nargs="*", help="video ids")
    args = parser.parse_args()
    recordings = json.loads(MANIFEST.read_text(encoding="utf-8"))["recordings"]
    DATA.mkdir(parents=True, exist_ok=True)
    done = {}
    begin = time.monotonic()
    with ThreadPoolExecutor(12) as pool, ThreadPoolExecutor(4) as outer:
        jobs = {outer.submit(fetch, r, pool): r for r in recordings if not args.only or r["video_id"] in args.only}
        for job in as_completed(jobs):
            r = jobs[job]
            files, note = job.result()
            done[r["video_id"]] = files
            print(f"{r['video_id']} {r['split']} {sum(f['bytes'] for f in files.values()) / 1e6:.0f} MB "
                  f"{time.monotonic() - begin:.0f} s {note}", flush=True)
    if not args.only:
        receipt = DATA.parent / "receipt.json"
        receipt.write_text(json.dumps(dict(sorted(done.items())), indent=1) + "\n", encoding="utf-8")
        print(f"{sum(f['bytes'] for v in done.values() for f in v.values()) / 1e9:.2f} GB in total")


if __name__ == "__main__":
    main()

"""Tests for the privacy scan.

    python -m unittest discover -s tool/app_replay -p "test_*.py" -v
"""

import unittest

import privacy_scan as ps


def frame(t_us, *detections):
    return {"t_us": t_us, "detections": [list(d) for d in detections]}


class PeopleTest(unittest.TestCase):
    def test_counts_frames_and_keeps_the_best_one(self):
        frames = [
            frame(0, ("chair", 0.9, 0, 0, 1, 1)),
            frame(100_000, ("person", 0.5, 0, 0, 1, 1), ("person", 0.45, 0, 0, 1, 1)),
            frame(200_000, ("person", 0.8, 0, 0, 1, 1)),
            frame(300_000, ("person", 0.2, 0, 0, 1, 1)),  # below the threshold
        ]
        found = ps.people(frames)
        self.assertEqual(found["frames"], 2)
        self.assertEqual(found["of"], 4)
        self.assertEqual(found["best"], 0.8)
        self.assertEqual(found["best_index"], 2)
        self.assertEqual((found["from_s"], found["to_s"]), (0.1, 0.2))

    def test_no_person_gives_none(self):
        self.assertIsNone(ps.people([frame(0, ("chair", 0.9, 0, 0, 1, 1))]))


class VideoTagsTest(unittest.TestCase):
    def test_finds_audio_and_location_in_the_moov_box(self):
        data = b"ftyp....moov" + b"x" * 50 + b"soun" + b"\xa9xyz+43.2+076.9/"
        self.assertEqual(ps.video_tags(data), ["audio track", "location"])

    def test_a_silent_untagged_video_has_none(self):
        self.assertEqual(ps.video_tags(b"ftyp....moov" + b"vide" * 10), [])

    def test_tags_outside_the_moov_box_are_ignored(self):
        self.assertEqual(ps.video_tags(b"soun....mdat"), [])


if __name__ == "__main__":
    unittest.main()

"""Tests for OpenCV video metadata extraction, chronological playback, seeking, and looping."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
import cv2
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from src.video.controller import PlaybackState, VideoPlaybackController
from src.video.metadata import probe_video_metadata


def create_synthetic_mp4(path: Path, frame_count: int = 24, fps: float = 12.0, width: int = 320, height: int = 240) -> Path:
    fourcc = cv2.VideoWriter_fourcc(*"mp4v")
    writer = cv2.VideoWriter(str(path), fourcc, fps, (width, height))
    if not writer.isOpened():
        raise RuntimeError("Could not open mp4v VideoWriter for synthetic test video")
    try:
        for i in range(frame_count):
            frame = np.zeros((height, width, 3), dtype=np.uint8)
            # Encode frame index into green channel intensity so order is observable
            frame[:, :, 1] = min(255, i * 10)
            frame[:, :, 2] = 180
            writer.write(frame)
    finally:
        writer.release()
    return path


class TestVideoPlayback(unittest.TestCase):
    def test_metadata_extraction_and_playback_lifecycle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            clip = create_synthetic_mp4(Path(tmp) / "sample.mp4", frame_count=24, fps=12.0)
            meta = probe_video_metadata(clip)
            self.assertEqual(meta.filename, "sample.mp4")
            self.assertEqual(meta.width, 320)
            self.assertEqual(meta.height, 240)
            self.assertAlmostEqual(meta.fps, 12.0, delta=0.5)
            self.assertGreaterEqual(meta.frame_count, 20)
            self.assertGreater(meta.duration_sec, 1.5)

            ctrl = VideoPlaybackController()
            try:
                loaded_meta, first_frame = ctrl.load(str(clip))
                self.assertEqual(loaded_meta.filename, "sample.mp4")
                self.assertIsNotNone(first_frame)
                self.assertEqual(ctrl.state, PlaybackState.READY)

                ctrl.play()
                self.assertEqual(ctrl.state, PlaybackState.PLAYING)

                # Step chronologically across frames
                dt = 1.0 / 12.0
                steps = []
                for idx in range(6):
                    step = ctrl.step(0.0 if idx == 0 else dt)
                    if step is not None:
                        steps.append(step)

                self.assertGreaterEqual(len(steps), 4)
                seqs = [s.sequence_number for s in steps]
                times = [s.video_time_sec for s in steps]
                indices = [s.frame_index for s in steps]
                self.assertEqual(seqs, sorted(seqs))
                self.assertEqual(times, sorted(times))
                self.assertEqual(indices, sorted(indices))
                initial_run_id = steps[0].scenario_run_id

                # Pause retains position & runId
                ctrl.pause()
                self.assertEqual(ctrl.state, PlaybackState.PAUSED)
                self.assertIsNone(ctrl.step(dt))

                # Backward seek rotates scenarioRunId and resets sequence
                seek_frame = ctrl.seek(0.0)
                self.assertIsNotNone(seek_frame)
                self.assertNotEqual(ctrl.scenario_run_id, initial_run_id)
                self.assertEqual(ctrl.sequence_number, 0)

                # Stop resets to stopped @ 0.0
                ctrl.stop()
                self.assertEqual(ctrl.state, PlaybackState.STOPPED)
                self.assertAlmostEqual(ctrl.position_sec, 0.0, delta=0.05)
            finally:
                ctrl.close()
                self.assertEqual(ctrl.state, PlaybackState.IDLE)

    def test_loop_rotates_run_id_and_continues_playback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            clip = create_synthetic_mp4(Path(tmp) / "short_loop.mp4", frame_count=6, fps=12.0)
            ctrl = VideoPlaybackController()
            try:
                ctrl.load(str(clip))
                ctrl.set_loop(True)
                ctrl.set_playback_speed(2.0)
                ctrl.play()

                run_ids = set()
                looped_seen = False
                for i in range(25):
                    step = ctrl.step(0.0 if i == 0 else 1.0 / 12.0)
                    if step is not None:
                        run_ids.add(step.scenario_run_id)
                        if step.looped:
                            looped_seen = True
                            break

                self.assertTrue(looped_seen, "Expected looped step on short clip")
                self.assertGreaterEqual(len(run_ids), 2, "Expected new scenarioRunId on loop")
                self.assertEqual(ctrl.state, PlaybackState.PLAYING)
            finally:
                ctrl.close()


if __name__ == "__main__":
    unittest.main()

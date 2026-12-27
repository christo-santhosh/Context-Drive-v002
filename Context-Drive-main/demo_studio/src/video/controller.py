"""Single-clock chronological video decoder & playback scheduler."""

from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
import time
import uuid
import cv2
import numpy as np

from .metadata import VideoMetadata, probe_video_metadata


class PlaybackState(str, Enum):
    IDLE = "idle"
    READY = "ready"
    PLAYING = "playing"
    PAUSED = "paused"
    STOPPED = "stopped"
    ENDED = "ended"


@dataclass
class DecodedVideoStep:
    bgr_frame: np.ndarray
    video_time_sec: float
    frame_index: int
    sequence_number: int
    scenario_run_id: str
    looped: bool = False


def new_run_id(prefix: str = "demo") -> str:
    return f"{prefix}_{int(time.time())}_{uuid.uuid4().hex[:6]}"


class VideoPlaybackController:
    """Maintains ONE unified playback clock and chronological OpenCV reader.

    Preview rendering and CDVF streaming both read from `step()` so the phone
    stream and desktop preview can never drift onto separate timelines.
    """

    def __init__(self) -> None:
        self._cap: cv2.VideoCapture | None = None
        self._metadata: VideoMetadata | None = None
        self._state: PlaybackState = PlaybackState.IDLE
        self._playback_speed: float = 1.0
        self._loop: bool = False
        self._position_sec: float = 0.0
        self._current_frame_idx: int = 0
        self._sequence_number: int = 0
        self._scenario_run_id: str = new_run_id()
        self._last_frame_bgr: np.ndarray | None = None

    @property
    def metadata(self) -> VideoMetadata | None:
        return self._metadata

    @property
    def state(self) -> PlaybackState:
        return self._state

    @property
    def playback_speed(self) -> float:
        return self._playback_speed

    def set_playback_speed(self, speed: float) -> None:
        self._playback_speed = max(0.25, min(4.0, float(speed)))

    @property
    def loop(self) -> bool:
        return self._loop

    def set_loop(self, enabled: bool) -> None:
        self._loop = bool(enabled)

    @property
    def position_sec(self) -> float:
        return self._position_sec

    @property
    def current_frame_index(self) -> int:
        return self._current_frame_idx

    @property
    def scenario_run_id(self) -> str:
        return self._scenario_run_id

    @property
    def sequence_number(self) -> int:
        return self._sequence_number

    @property
    def last_frame_bgr(self) -> np.ndarray | None:
        return self._last_frame_bgr

    def load(self, video_path: str) -> tuple[VideoMetadata, np.ndarray | None]:
        self.close()
        meta = probe_video_metadata(video_path)
        cap = cv2.VideoCapture(meta.file_path)
        if not cap.isOpened():
            raise RuntimeError(f"Failed to open capture for {meta.filename}")

        ok, first = cap.read()
        if not ok or first is None:
            cap.release()
            raise RuntimeError(f"Video file has no readable frames: {meta.filename}")

        # Rewind to frame 0 so the first Play step includes frame 0 if not already emitted
        cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
        self._cap = cap
        self._metadata = meta
        self._state = PlaybackState.READY
        self._position_sec = 0.0
        self._current_frame_idx = 0
        self._sequence_number = 0
        self._scenario_run_id = new_run_id()
        self._last_frame_bgr = first
        return meta, first

    def play(self) -> None:
        if self._metadata is None or self._cap is None:
            return
        if self._state in (PlaybackState.ENDED, PlaybackState.STOPPED):
            self.seek(0.0, force_new_run=True)
        self._state = PlaybackState.PLAYING

    def pause(self) -> None:
        if self._state == PlaybackState.PLAYING:
            self._state = PlaybackState.PAUSED

    def stop(self) -> np.ndarray | None:
        if self._metadata is None or self._cap is None:
            self._state = PlaybackState.IDLE
            return None
        self._state = PlaybackState.STOPPED
        return self.seek(0.0, force_new_run=True)

    def restart(self) -> np.ndarray | None:
        if self._metadata is None or self._cap is None:
            return None
        frame = self.seek(0.0, force_new_run=True)
        self._state = PlaybackState.PLAYING
        return frame

    def seek(
        self,
        target_sec: float,
        *,
        force_new_run: bool = False,
    ) -> np.ndarray | None:
        if self._metadata is None or self._cap is None:
            return None

        dur = self._metadata.duration_sec
        clamped_sec = max(0.0, min(target_sec, dur if dur > 0 else target_sec))
        target_idx = int(round(clamped_sec * self._metadata.fps))
        if self._metadata.frame_count > 0:
            target_idx = max(0, min(target_idx, self._metadata.frame_count - 1))

        # Seeking backward or resetting forces a clean scenarioRunId so Android's
        # CarlaCameraStreamService & CarlaDemoService reset sequence/time watermarks cleanly.
        if force_new_run or target_idx < self._current_frame_idx:
            self._scenario_run_id = new_run_id()
            self._sequence_number = 0

        self._cap.set(cv2.CAP_PROP_POS_FRAMES, target_idx)
        ok, frame = self._cap.read()
        if not ok or frame is None:
            return None

        self._current_frame_idx = target_idx
        self._position_sec = target_idx / max(1e-6, self._metadata.fps)
        self._last_frame_bgr = frame
        return frame

    def step(self, real_dt_sec: float) -> DecodedVideoStep | None:
        """Advance chronological playback by `real_dt_sec * playback_speed`."""
        if self._state != PlaybackState.PLAYING or self._cap is None or self._metadata is None:
            return None

        fps = max(1e-3, self._metadata.fps)
        next_time = self._position_sec + max(0.0, real_dt_sec) * self._playback_speed
        target_idx = int(next_time * fps)

        # Ensure forward progression on active stream steps so high playback rates or
        # slower target stream FPS advance cleanly without re-decoding unchanged frames.
        if self._sequence_number == 0 and self._current_frame_idx == 0 and real_dt_sec == 0.0:
            target_idx = 0
        elif target_idx <= self._current_frame_idx and self._sequence_number > 0:
            # Video FPS may be lower than stream FPS (e.g. 10 FPS clip @ 12 FPS stream)
            # or time step small: wait cleanly until video advances to next frame.
            self._position_sec = next_time
            return None

        # Advance chronologically using grab() for skipped intermediate frames
        skipped = target_idx - self._current_frame_idx - (1 if self._sequence_number > 0 else 0)
        if skipped > 0:
            for _ in range(skipped):
                if not self._cap.grab():
                    break

        ok, frame = self._cap.read()
        looped = False
        if not ok or frame is None:
            if self._loop:
                looped = True
                frame = self.seek(0.0, force_new_run=True)
                if frame is None:
                    self._state = PlaybackState.ENDED
                    return None
                actual_idx = 0
                actual_time = 0.0
            else:
                self._state = PlaybackState.ENDED
                return None
        else:
            pos_prop = int(self._cap.get(cv2.CAP_PROP_POS_FRAMES) or (target_idx + 1))
            actual_idx = max(0, pos_prop - 1)
            actual_time = actual_idx / fps

        self._current_frame_idx = actual_idx
        self._position_sec = actual_time
        self._sequence_number += 1
        self._last_frame_bgr = frame

        return DecodedVideoStep(
            bgr_frame=frame,
            video_time_sec=actual_time,
            frame_index=actual_idx,
            sequence_number=self._sequence_number,
            scenario_run_id=self._scenario_run_id,
            looped=looped,
        )

    def close(self) -> None:
        if self._cap is not None:
            try:
                self._cap.release()
            except Exception:
                pass
            self._cap = None
        self._metadata = None
        self._state = PlaybackState.IDLE
        self._position_sec = 0.0
        self._current_frame_idx = 0
        self._sequence_number = 0
        self._last_frame_bgr = None

"""Video file probing and metadata extraction via OpenCV."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
import cv2
import numpy as np


SUPPORTED_VIDEO_EXTENSIONS = (".mp4", ".avi", ".mov", ".mkv", ".webm", ".m4v")


@dataclass(frozen=True)
class VideoMetadata:
    file_path: str
    filename: str
    width: int
    height: int
    fps: float
    frame_count: int
    duration_sec: float

    @property
    def resolution_label(self) -> str:
        return f"{self.width}x{self.height}"


def probe_video_metadata(video_path: str | Path) -> VideoMetadata:
    """Open `video_path` briefly to validate readability and extract metadata."""
    path = Path(video_path).resolve()
    if not path.is_file():
        raise FileNotFoundError(f"Video file does not exist: {path}")

    cap = cv2.VideoCapture(str(path))
    if not cap.isOpened():
        raise RuntimeError(f"OpenCV could not open video file: {path}")

    try:
        width = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH) or 0)
        height = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT) or 0)
        fps = float(cap.get(cv2.CAP_PROP_FPS) or 0.0)
        if fps <= 0.0 or fps > 240.0:
            fps = 30.0
        frame_count = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0)

        # Fallback if container metadata lacked dimensions or exact frame count
        if width <= 0 or height <= 0:
            ok, frame = cap.read()
            if not ok or frame is None:
                raise RuntimeError(f"Video contains no decodable frames: {path.name}")
            height, width = frame.shape[:2]

        duration_sec = (frame_count / fps) if frame_count > 0 and fps > 0 else 0.0
        return VideoMetadata(
            file_path=str(path),
            filename=path.name,
            width=width,
            height=height,
            fps=round(fps, 3),
            frame_count=max(0, frame_count),
            duration_sec=round(duration_sec, 3),
        )
    finally:
        cap.release()


def read_first_preview_frame(video_path: str | Path) -> np.ndarray | None:
    """Decode the initial BGR frame for immediate preview when loading a clip."""
    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        return None
    try:
        ok, frame = cap.read()
        return frame if ok and frame is not None else None
    finally:
        cap.release()

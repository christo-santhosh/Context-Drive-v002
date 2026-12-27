"""OpenCV frame resizing and JPEG encoding adhering to ContextDrive's payload limit."""

from __future__ import annotations

import cv2
import numpy as np

from .cdvf import CDVF_MAX_IMAGE_SIZE


def resize_and_encode_jpeg(
    bgr_frame: np.ndarray,
    *,
    target_width: int = 854,
    target_height: int = 480,
    jpeg_quality: int = 75,
    preserve_aspect: bool = True,
) -> tuple[bytes, int, int]:
    """Resize `bgr_frame` (if dimensions > 0) and encode to JPEG bytes.

    By default preserves source aspect ratio inside `(target_width, target_height)`
    bounding dimensions (rounding to even pixel counts for clean JPEG chroma),
    avoiding aspect distortion on 16:9 dashcam clips while maintaining mobile
    decode/encode efficiency. Automatically clamps quality downward only if a
    frame ever exceeds ContextDrive's 2 MB per-frame CDVF receiver limit.
    """
    if bgr_frame is None or bgr_frame.size == 0:
        raise ValueError("Empty video frame provided for JPEG encoding")

    src_h, src_w = bgr_frame.shape[:2]
    out_frame = bgr_frame

    if target_width > 0 and target_height > 0:
        if preserve_aspect:
            scale = min(target_width / max(1, src_w), target_height / max(1, src_h))
            dst_w = max(2, (int(round(src_w * scale)) // 2) * 2)
            dst_h = max(2, (int(round(src_h * scale)) // 2) * 2)
        else:
            dst_w = max(2, int(target_width))
            dst_h = max(2, int(target_height))

        if dst_w != src_w or dst_h != src_h:
            interp = cv2.INTER_AREA if (dst_w < src_w or dst_h < src_h) else cv2.INTER_LINEAR
            out_frame = cv2.resize(bgr_frame, (dst_w, dst_h), interpolation=interp)

    out_h, out_w = out_frame.shape[:2]
    q = max(10, min(95, int(jpeg_quality)))

    while True:
        ok, buf = cv2.imencode(".jpg", out_frame, [int(cv2.IMWRITE_JPEG_QUALITY), q])
        if not ok:
            raise RuntimeError("OpenCV imencode('.jpg') returned False")
        raw = buf.tobytes()
        if len(raw) <= CDVF_MAX_IMAGE_SIZE or q <= 20:
            return raw, out_w, out_h
        q = max(20, q - 15)

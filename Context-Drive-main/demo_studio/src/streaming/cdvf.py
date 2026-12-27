"""ContextDrive Video Frame (CDVF v1) binary packet serializer and parser.

Matches `CarlaCameraStreamService` in `app/lib/services/carla_camera_stream_service.dart` byte-for-byte:
  [0..3]   Magic bytes: b'CDVF'
  [4..5]   Protocol version: uint16 big-endian (1)
  [6..9]   Metadata JSON length: uint32 big-endian (<= 65536)
  [10..13] JPEG image payload length: uint32 big-endian (<= 2097152)
  [14..]   UTF-8 JSON metadata + binary JPEG payload
"""

from __future__ import annotations

from dataclasses import dataclass
import json
import struct
from typing import Any

CDVF_MAGIC = b"CDVF"
CDVF_PROTOCOL_VERSION = 1
CDVF_HEADER_STRUCT = struct.Struct(">4sHII")
CDVF_HEADER_SIZE = CDVF_HEADER_STRUCT.size  # 14 bytes
CDVF_MAX_META_SIZE = 65536
CDVF_MAX_IMAGE_SIZE = 2097152


@dataclass(frozen=True)
class CdvfFrameMeta:
    scenario_run_id: str
    sequence_number: int
    simulation_time: float
    simulation_frame: int
    width: int
    height: int
    format: str = "jpeg"
    protocol_version: int = CDVF_PROTOCOL_VERSION
    # Optional backward-compatible video-synchronized Map Demo fields
    map_sync_enabled: bool = False
    playback_state: str | None = None
    simulated_speed_kmh: float | None = None
    sim_start_lat: float | None = None
    sim_start_lon: float | None = None
    sim_dest_lat: float | None = None
    sim_dest_lon: float | None = None

    def to_dict(self) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "protocolVersion": int(self.protocol_version),
            "scenarioRunId": str(self.scenario_run_id),
            "sequenceNumber": int(self.sequence_number),
            "simulationTime": round(float(self.simulation_time), 3),
            "simulationFrame": int(self.simulation_frame),
            "width": int(self.width),
            "height": int(self.height),
            "format": str(self.format),
        }
        if self.map_sync_enabled:
            payload["mapSyncEnabled"] = True
            if self.playback_state is not None:
                payload["playbackState"] = str(self.playback_state)
            if self.simulated_speed_kmh is not None:
                payload["simulatedSpeedKmh"] = round(float(self.simulated_speed_kmh), 2)
            if self.sim_start_lat is not None and self.sim_start_lon is not None:
                payload["simStartLat"] = round(float(self.sim_start_lat), 6)
                payload["simStartLon"] = round(float(self.sim_start_lon), 6)
            if self.sim_dest_lat is not None and self.sim_dest_lon is not None:
                payload["simDestLat"] = round(float(self.sim_dest_lat), 6)
                payload["simDestLon"] = round(float(self.sim_dest_lon), 6)
        return payload


def pack_cdvf_packet(meta: CdvfFrameMeta | dict[str, Any], jpeg_bytes: bytes) -> bytes:
    """Serialize metadata + JPEG payload into a CDVF v1 packet."""
    meta_dict = meta.to_dict() if isinstance(meta, CdvfFrameMeta) else dict(meta)
    meta_bytes = json.dumps(meta_dict, separators=(",", ":")).encode("utf-8")
    if len(meta_bytes) > CDVF_MAX_META_SIZE:
        raise ValueError(f"CDVF metadata exceeds {CDVF_MAX_META_SIZE} bytes: {len(meta_bytes)}")
    if len(jpeg_bytes) > CDVF_MAX_IMAGE_SIZE:
        raise ValueError(f"CDVF image exceeds {CDVF_MAX_IMAGE_SIZE} bytes: {len(jpeg_bytes)}")

    header = CDVF_HEADER_STRUCT.pack(
        CDVF_MAGIC,
        CDVF_PROTOCOL_VERSION,
        len(meta_bytes),
        len(jpeg_bytes),
    )
    return header + meta_bytes + jpeg_bytes


def unpack_cdvf_packet(buffer: bytes) -> tuple[dict[str, Any], bytes, int]:
    """Parse a single CDVF v1 packet from `buffer`. Returns `(meta_dict, jpeg_bytes, consumed_bytes)`."""
    idx = buffer.find(CDVF_MAGIC)
    if idx == -1:
        raise ValueError("CDVF magic header not found")
    if len(buffer) - idx < CDVF_HEADER_SIZE:
        raise ValueError("Incomplete CDVF header")

    magic, version, meta_len, img_len = CDVF_HEADER_STRUCT.unpack_from(buffer, idx)
    if magic != CDVF_MAGIC or version != CDVF_PROTOCOL_VERSION:
        raise ValueError(f"Unsupported CDVF header: magic={magic!r}, version={version}")
    if meta_len > CDVF_MAX_META_SIZE or img_len > CDVF_MAX_IMAGE_SIZE:
        raise ValueError(f"CDVF payload bounds exceeded: meta={meta_len}, img={img_len}")

    total_len = idx + CDVF_HEADER_SIZE + meta_len + img_len
    if len(buffer) < total_len:
        raise ValueError("Incomplete CDVF payload")

    meta_start = idx + CDVF_HEADER_SIZE
    img_start = meta_start + meta_len
    meta_dict = json.loads(buffer[meta_start:img_start].decode("utf-8"))
    img_bytes = buffer[img_start : img_start + img_len]
    return meta_dict, img_bytes, total_len

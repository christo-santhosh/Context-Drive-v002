"""Tests for CDVF v1 packet format and JPEG encoder compatibility."""

from __future__ import annotations

import json
import struct
import sys
from pathlib import Path
import unittest
import numpy as np

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from src.streaming.cdvf import (
    CDVF_HEADER_SIZE,
    CDVF_MAGIC,
    CDVF_PROTOCOL_VERSION,
    CdvfFrameMeta,
    pack_cdvf_packet,
    unpack_cdvf_packet,
)
from src.streaming.jpeg_encoder import resize_and_encode_jpeg


class TestCdvfProtocol(unittest.TestCase):
    def test_header_binary_layout_matches_dart_receiver(self) -> None:
        meta = CdvfFrameMeta(
            scenario_run_id="demo_run_123",
            sequence_number=7,
            simulation_time=1.25,
            simulation_frame=37,
            width=480,
            height=360,
        )
        fake_jpeg = b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\xff\xd9"
        pkt = pack_cdvf_packet(meta, fake_jpeg)

        self.assertEqual(pkt[:4], CDVF_MAGIC)
        version, meta_len, img_len = struct.unpack(">HII", pkt[4:CDVF_HEADER_SIZE])
        self.assertEqual(version, CDVF_PROTOCOL_VERSION)
        self.assertEqual(img_len, len(fake_jpeg))
        self.assertEqual(len(pkt), CDVF_HEADER_SIZE + meta_len + img_len)

        parsed_meta = json.loads(pkt[CDVF_HEADER_SIZE : CDVF_HEADER_SIZE + meta_len].decode("utf-8"))
        self.assertEqual(parsed_meta["protocolVersion"], 1)
        self.assertEqual(parsed_meta["scenarioRunId"], "demo_run_123")
        self.assertEqual(parsed_meta["sequenceNumber"], 7)
        self.assertEqual(parsed_meta["simulationTime"], 1.25)
        self.assertEqual(parsed_meta["simulationFrame"], 37)
        self.assertEqual(parsed_meta["width"], 480)
        self.assertEqual(parsed_meta["height"], 360)
        self.assertEqual(parsed_meta["format"], "jpeg")
        self.assertEqual(pkt[CDVF_HEADER_SIZE + meta_len :], fake_jpeg)

    def test_unpack_resyncs_over_leading_junk(self) -> None:
        pkt = pack_cdvf_packet(
            CdvfFrameMeta("run_resync", 2, 0.5, 15, 320, 240),
            b"\xff\xd8\xff\xd9",
        )
        parsed_meta, parsed_img, consumed = unpack_cdvf_packet(b"\x00\x99\xff" + pkt)
        self.assertEqual(parsed_meta["sequenceNumber"], 2)
        self.assertEqual(parsed_img, b"\xff\xd8\xff\xd9")
        self.assertEqual(consumed, 3 + len(pkt))

    def test_resize_and_encode_jpeg_produces_valid_jpeg(self) -> None:
        img = np.zeros((720, 1280, 3), dtype=np.uint8)
        img[100:300, 200:500] = (0, 255, 128)
        jpeg_bytes, w, h = resize_and_encode_jpeg(
            img,
            target_width=854,
            target_height=480,
            jpeg_quality=75,
        )
        # 1280x720 scaled into 854x480 keeping 16:9 aspect ratio (even pixels -> 852x480)
        self.assertEqual((w, h), (852, 480))
        self.assertTrue(jpeg_bytes.startswith(b"\xff\xd8"))
        self.assertTrue(jpeg_bytes.endswith(b"\xff\xd9"))

        # Explicit preserve_aspect=True inside 480x360 preserves 16:9 as 480x270
        jpeg_kept, wk, hk = resize_and_encode_jpeg(
            img,
            target_width=480,
            target_height=360,
            jpeg_quality=60,
            preserve_aspect=True,
        )
        self.assertEqual((wk, hk), (480, 270))
        self.assertTrue(jpeg_kept.startswith(b"\xff\xd8"))

    def test_map_sync_optional_metadata_round_trip(self) -> None:
        meta = CdvfFrameMeta(
            scenario_run_id="sync_run_1",
            sequence_number=5,
            simulation_time=2.5,
            simulation_frame=30,
            width=854,
            height=480,
            map_sync_enabled=True,
            playback_state="playing",
            simulated_speed_kmh=36.0,
            sim_start_lat=12.9716,
            sim_start_lon=77.5946,
            sim_dest_lat=12.9746,
            sim_dest_lon=77.5946,
        )
        pkt = pack_cdvf_packet(meta, b"\xff\xd8\xff\xd9")
        parsed_meta, _, _ = unpack_cdvf_packet(pkt)
        self.assertTrue(parsed_meta["mapSyncEnabled"])
        self.assertEqual(parsed_meta["playbackState"], "playing")
        self.assertEqual(parsed_meta["simulatedSpeedKmh"], 36.0)
        self.assertAlmostEqual(parsed_meta["simStartLat"], 12.9716, places=4)
        self.assertAlmostEqual(parsed_meta["simDestLat"], 12.9746, places=4)


if __name__ == "__main__":
    unittest.main()

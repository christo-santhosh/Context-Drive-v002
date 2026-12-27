"""Tests for relocated directory portability, relative config persistence, ADB parsing, and optional telemetry."""

from __future__ import annotations

from pathlib import Path
import shutil
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from src.connection.adb_manager import AdbManager
from src.core.config import AppPaths, ConfigStore
from src.scenarios.manager import ScenarioMarker, ScenarioMetadataManager, VideoScenarioMetadata
from src.telemetry.optional_telemetry import OptionalTelemetrySender


class TestPortabilityAndConfig(unittest.TestCase):
    def test_relocated_directory_loads_and_saves_config_independently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            relocated = Path(tmp) / "D_Moved_Demo_Studio"
            shutil.copytree(ROOT / "config", relocated / "config")
            shutil.copytree(ROOT / "scenarios", relocated / "scenarios")

            paths = AppPaths.from_base_dir(relocated)
            store = ConfigStore(paths)
            cfg = store.load()
            self.assertEqual(cfg.streaming.target_fps, 12.0)
            self.assertEqual(cfg.streaming.jpeg_quality, 75)
            self.assertEqual(cfg.streaming.target_width, 854)
            self.assertEqual(cfg.streaming.target_height, 480)
            self.assertTrue(cfg.streaming.preserve_source_aspect)

            cfg.streaming.jpeg_quality = 80
            cfg.add_recent_video(str(relocated / "clip_a.mp4"))
            store.save(cfg)

            reloaded = ConfigStore(paths).load()
            self.assertEqual(reloaded.streaming.jpeg_quality, 80)
            self.assertTrue(paths.settings_file.is_file())
            self.assertTrue(str(paths.settings_file).startswith(str(relocated.resolve())))

            # Verify scenario metadata persistence stays strictly inside relocated dir
            mgr = ScenarioMetadataManager(paths.scenario_metadata_dir)
            saved = mgr.save(
                VideoScenarioMetadata(
                    video_filename="pothole_demo.mp4",
                    category="Road hazards",
                    subcategory="Pothole",
                    notes="Deep pothole at 4s",
                    markers=[ScenarioMarker(4.2, "Pothole enters ROI")],
                )
            )
            self.assertTrue(str(saved).startswith(str(relocated.resolve())))
            loaded_sc = mgr.load_for_video("pothole_demo.mp4")
            self.assertEqual(loaded_sc.subcategory, "Pothole")
            self.assertEqual(len(loaded_sc.markers), 1)

    def test_adb_devices_parser(self) -> None:
        sample = (
            "List of devices attached\n"
            "00055347D000032        device product:PacmanIND model:A142 device:Pacman transport_id:5\n"
            "emulator-5554          unauthorized\n"
        )
        devices = AdbManager.parse_devices_output(sample)
        self.assertEqual(len(devices), 2)
        self.assertEqual(devices[0].serial, "00055347D000032")
        self.assertEqual(devices[0].model, "A142")
        self.assertTrue(devices[0].is_ready)
        self.assertFalse(devices[1].is_ready)

    def test_optional_telemetry_off_does_not_send_and_csv_loads_cleanly(self) -> None:
        sender = OptionalTelemetrySender()
        try:
            sent = sender.maybe_send(
                mode="off",
                host="127.0.0.1",
                port=8080,
                scenario_run_id="r1",
                video_time_sec=1.0,
                frame_index=10,
            )
            self.assertFalse(sent)

            with tempfile.TemporaryDirectory() as tmp:
                csv_file = Path(tmp) / "drive.csv"
                csv_file.write_text(
                    "timestamp_sec,speed_kmh,speed_limit,is_raining\n"
                    "0.0,32.5,50,false\n"
                    "2.0,58.0,50,true\n",
                    encoding="utf-8",
                )
                rows = sender.load_csv(csv_file)
                self.assertEqual(rows, 2)
                match = sender.find_csv_row(1.8)
                self.assertIsNotNone(match)
                assert match is not None
                self.assertEqual(match.speed_kmh, 58.0)
                self.assertTrue(match.is_raining)
        finally:
            sender.close()


if __name__ == "__main__":
    unittest.main()

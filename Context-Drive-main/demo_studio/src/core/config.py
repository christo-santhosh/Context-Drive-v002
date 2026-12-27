"""Portable path resolution and JSON configuration persistence."""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
import json
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class AppPaths:
    """All runtime directories resolved strictly relative to the application root."""

    base_dir: Path
    config_dir: Path
    settings_file: Path
    scenarios_dir: Path
    scenario_metadata_dir: Path
    logs_dir: Path
    assets_dir: Path

    @classmethod
    def from_base_dir(cls, base_dir: Path | str | None = None) -> "AppPaths":
        root = (
            Path(base_dir).resolve()
            if base_dir is not None
            else Path(__file__).resolve().parents[2]
        )
        config_dir = root / "config"
        scenarios_dir = root / "scenarios"
        return cls(
            base_dir=root,
            config_dir=config_dir,
            settings_file=config_dir / "settings.json",
            scenarios_dir=scenarios_dir,
            scenario_metadata_dir=scenarios_dir / "metadata",
            logs_dir=root / "logs",
            assets_dir=root / "assets",
        )

    def ensure_directories(self) -> None:
        self.config_dir.mkdir(parents=True, exist_ok=True)
        self.scenarios_dir.mkdir(parents=True, exist_ok=True)
        self.scenario_metadata_dir.mkdir(parents=True, exist_ok=True)
        self.logs_dir.mkdir(parents=True, exist_ok=True)
        self.assets_dir.mkdir(parents=True, exist_ok=True)


@dataclass
class ConnectionConfig:
    mode: str = "usb_adb"  # "usb_adb" or "wifi"
    usb_host: str = "127.0.0.1"
    wifi_host: str = "192.168.43.1"
    video_port: int = 8088
    telemetry_port: int = 8080
    auto_adb_forward: bool = True
    custom_adb_path: str = ""

    @property
    def active_host(self) -> str:
        return self.usb_host if self.mode == "usb_adb" else self.wifi_host


@dataclass
class StreamingConfig:
    target_fps: float = 12.0
    jpeg_quality: int = 75
    target_width: int = 854
    target_height: int = 480
    preserve_source_aspect: bool = True
    socket_timeout_sec: float = 2.0


@dataclass
class PlaybackConfig:
    default_speed: float = 1.0
    loop: bool = False


@dataclass
class TelemetryConfig:
    mode: str = "off"  # "off", "simulated_override", "recorded_csv"
    simulated_speed_kmh: float = 40.0
    simulated_speed_limit: int = 50
    simulated_is_raining: bool = False
    simulated_is_night: bool = False
    simulated_visibility: str = "clear"
    csv_path: str = ""


@dataclass
class AppConfig:
    connection: ConnectionConfig = field(default_factory=ConnectionConfig)
    streaming: StreamingConfig = field(default_factory=StreamingConfig)
    playback: PlaybackConfig = field(default_factory=PlaybackConfig)
    telemetry: TelemetryConfig = field(default_factory=TelemetryConfig)
    recent_videos: list[str] = field(default_factory=list)

    def add_recent_video(self, video_path: str, limit: int = 20) -> None:
        normalized = str(Path(video_path))
        self.recent_videos = [normalized] + [
            p for p in self.recent_videos if p != normalized
        ]
        if len(self.recent_videos) > limit:
            self.recent_videos = self.recent_videos[:limit]

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> "AppConfig":
        conn = raw.get("connection", {}) if isinstance(raw.get("connection"), dict) else {}
        stream = raw.get("streaming", {}) if isinstance(raw.get("streaming"), dict) else {}
        play = raw.get("playback", {}) if isinstance(raw.get("playback"), dict) else {}
        tel = raw.get("telemetry", {}) if isinstance(raw.get("telemetry"), dict) else {}
        recent = raw.get("recent_videos", [])
        if not isinstance(recent, list):
            recent = []

        return cls(
            connection=ConnectionConfig(
                mode=str(conn.get("mode", "usb_adb")),
                usb_host=str(conn.get("usb_host", "127.0.0.1")),
                wifi_host=str(conn.get("wifi_host", "192.168.43.1")),
                video_port=int(conn.get("video_port", 8088)),
                telemetry_port=int(conn.get("telemetry_port", 8080)),
                auto_adb_forward=bool(conn.get("auto_adb_forward", True)),
                custom_adb_path=str(conn.get("custom_adb_path", "")),
            ),
            streaming=StreamingConfig(
                target_fps=max(1.0, min(30.0, float(stream.get("target_fps", 12.0)))),
                jpeg_quality=max(10, min(95, int(stream.get("jpeg_quality", 75)))),
                target_width=max(0, int(stream.get("target_width", 854))),
                target_height=max(0, int(stream.get("target_height", 480))),
                preserve_source_aspect=bool(stream.get("preserve_source_aspect", True)),
                socket_timeout_sec=max(0.5, float(stream.get("socket_timeout_sec", 2.0))),
            ),
            playback=PlaybackConfig(
                default_speed=float(play.get("default_speed", 1.0)),
                loop=bool(play.get("loop", False)),
            ),
            telemetry=TelemetryConfig(
                mode=str(tel.get("mode", "off")),
                simulated_speed_kmh=float(tel.get("simulated_speed_kmh", 40.0)),
                simulated_speed_limit=int(tel.get("simulated_speed_limit", 50)),
                simulated_is_raining=bool(tel.get("simulated_is_raining", False)),
                simulated_is_night=bool(tel.get("simulated_is_night", False)),
                simulated_visibility=str(tel.get("simulated_visibility", "clear")),
                csv_path=str(tel.get("csv_path", "")),
            ),
            recent_videos=[str(x) for x in recent if isinstance(x, str)],
        )

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


class ConfigStore:
    """Reads and writes settings.json inside an AppPaths directory."""

    def __init__(self, paths: AppPaths) -> None:
        self.paths = paths
        self.paths.ensure_directories()

    def load(self) -> AppConfig:
        if not self.paths.settings_file.is_file():
            cfg = AppConfig()
            self.save(cfg)
            return cfg
        try:
            data = json.loads(self.paths.settings_file.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                return AppConfig()
            return AppConfig.from_dict(data)
        except Exception:
            return AppConfig()

    def save(self, config: AppConfig) -> None:
        self.paths.ensure_directories()
        self.paths.settings_file.write_text(
            json.dumps(config.to_dict(), indent=2),
            encoding="utf-8",
        )

"""Optional HTTP :8080 telemetry adapter (video-only by default, zero fabrication)."""

from __future__ import annotations

import csv
from dataclasses import dataclass
from pathlib import Path
import time
from typing import Any
import requests


@dataclass(frozen=True)
class CsvTelemetryRow:
    timestamp_sec: float
    speed_kmh: float
    speed_limit: int | None = None
    latitude: float | None = None
    longitude: float | None = None
    accel_x: float | None = None
    accel_y: float | None = None
    accel_z: float | None = None
    longitudinal_accel_mps2: float | None = None
    is_raining: bool | None = None
    is_night: bool | None = None
    visibility_category: str | None = None


class OptionalTelemetrySender:
    """Sends optional HTTP POST `/telemetry` packets to `CarlaDemoService` (:8080).

    Strict truth rules:
    - Mode `'off'`: Sends nothing. Video playback works standalone.
    - Mode `'simulated_override'`: Sends explicit `sessionSource='replay'` with ONLY
      user-configured speed/limit/environment context (never fabricates GPS/IMU).
    - Mode `'recorded_csv'`: Interpolates/matches nearest chronological row from a
      user-loaded CSV telemetry log (`sessionSource='recorded'`).
    """

    def __init__(self) -> None:
        self._session = requests.Session()
        self._csv_rows: list[CsvTelemetryRow] = []
        self._csv_path: str = ""
        self._last_sent_at: float = 0.0
        self._min_interval_sec: float = 0.12  # <= ~8 Hz HTTP updates
        self._seq: int = 0
        self._last_run_id: str = ""
        self.packets_sent: int = 0
        self.last_error: str = ""

    @property
    def csv_rows_loaded(self) -> int:
        return len(self._csv_rows)

    @property
    def csv_path(self) -> str:
        return self._csv_path

    def load_csv(self, csv_path: str | Path) -> int:
        path = Path(csv_path).resolve()
        if not path.is_file():
            raise FileNotFoundError(f"Telemetry CSV not found: {path}")

        rows: list[CsvTelemetryRow] = []
        with path.open("r", encoding="utf-8-sig", newline="") as f:
            reader = csv.DictReader(f)
            for raw in reader:
                norm = {k.strip().lower(): (v.strip() if v is not None else "") for k, v in raw.items() if k}
                ts_raw = norm.get("timestamp_sec") or norm.get("time_sec") or norm.get("time") or ""
                spd_raw = norm.get("speed_kmh") or norm.get("speed") or ""
                if not ts_raw or not spd_raw:
                    continue
                rows.append(
                    CsvTelemetryRow(
                        timestamp_sec=float(ts_raw),
                        speed_kmh=float(spd_raw),
                        speed_limit=self._opt_int(norm.get("speed_limit")),
                        latitude=self._opt_float(norm.get("latitude") or norm.get("lat")),
                        longitude=self._opt_float(norm.get("longitude") or norm.get("lon")),
                        accel_x=self._opt_float(norm.get("accel_x")),
                        accel_y=self._opt_float(norm.get("accel_y")),
                        accel_z=self._opt_float(norm.get("accel_z")),
                        longitudinal_accel_mps2=self._opt_float(norm.get("longitudinal_accel_mps2")),
                        is_raining=self._opt_bool(norm.get("is_raining")),
                        is_night=self._opt_bool(norm.get("is_night")),
                        visibility_category=norm.get("visibility_category") or None,
                    )
                )

        rows.sort(key=lambda r: r.timestamp_sec)
        if not rows:
            raise ValueError("CSV contains no valid rows with timestamp_sec and speed_kmh.")
        self._csv_rows = rows
        self._csv_path = str(path)
        return len(rows)

    def clear_csv(self) -> None:
        self._csv_rows = []
        self._csv_path = ""

    def find_csv_row(self, video_time_sec: float) -> CsvTelemetryRow | None:
        if not self._csv_rows:
            return None
        # Binary-like nearest-previous or closest chronological match
        best = self._csv_rows[0]
        best_diff = abs(best.timestamp_sec - video_time_sec)
        for row in self._csv_rows[1:]:
            diff = abs(row.timestamp_sec - video_time_sec)
            if diff <= best_diff:
                best = row
                best_diff = diff
            elif row.timestamp_sec > video_time_sec:
                break
        return best

    def maybe_send(
        self,
        *,
        mode: str,
        host: str,
        port: int,
        scenario_run_id: str,
        video_time_sec: float,
        frame_index: int,
        simulated_speed_kmh: float = 40.0,
        simulated_speed_limit: int | None = None,
        simulated_is_raining: bool = False,
        simulated_is_night: bool = False,
        simulated_visibility: str = "clear",
    ) -> bool:
        if mode == "off":
            return False

        now = time.monotonic()
        if (now - self._last_sent_at) < self._min_interval_sec:
            return False

        if scenario_run_id != self._last_run_id:
            self._last_run_id = scenario_run_id
            self._seq = 0

        payload: dict[str, Any] | None = None
        if mode == "simulated_override":
            self._seq += 1
            payload = {
                "protocolVersion": 2,
                "scenarioRunId": scenario_run_id,
                "sequenceNumber": self._seq,
                "simulationTime": round(float(video_time_sec), 3),
                "simulationFrame": int(frame_index),
                "speed": round(float(simulated_speed_kmh), 2),
                "speedKmh": round(float(simulated_speed_kmh), 2),
                "sessionSource": "replay",
                "scenarioContext": {
                    "scenarioId": "DEMO_STUDIO_SIMULATED_OVERRIDE",
                    "speedLimit": simulated_speed_limit,
                    "isRaining": bool(simulated_is_raining),
                    "isNight": bool(simulated_is_night),
                    "visibilityCategory": simulated_visibility or None,
                },
            }
        elif mode == "recorded_csv":
            row = self.find_csv_row(video_time_sec)
            if row is None:
                self.last_error = "Recorded CSV telemetry selected, but no CSV file is loaded."
                return False
            self._seq += 1
            payload = {
                "protocolVersion": 2,
                "scenarioRunId": scenario_run_id,
                "sequenceNumber": self._seq,
                "simulationTime": round(float(video_time_sec), 3),
                "simulationFrame": int(frame_index),
                "speed": round(row.speed_kmh, 2),
                "speedKmh": round(row.speed_kmh, 2),
                "sessionSource": "recorded",
                "scenarioContext": {
                    "scenarioId": "DEMO_STUDIO_RECORDED_CSV",
                    "speedLimit": row.speed_limit,
                    "isRaining": row.is_raining,
                    "isNight": row.is_night,
                    "visibilityCategory": row.visibility_category,
                },
            }
            if row.latitude is not None and row.longitude is not None:
                payload["latitude"] = row.latitude
                payload["longitude"] = row.longitude
            if row.accel_x is not None and row.accel_y is not None and row.accel_z is not None:
                payload["accelX"] = row.accel_x
                payload["accelY"] = row.accel_y
                payload["accelZ"] = row.accel_z
            if row.longitudinal_accel_mps2 is not None:
                payload["longitudinalAccelMps2"] = row.longitudinal_accel_mps2

        if payload is None:
            return False

        self._last_sent_at = now
        try:
            resp = self._session.post(
                f"http://{host}:{port}/telemetry",
                json=payload,
                timeout=0.15,
            )
            if resp.status_code == 200:
                self.packets_sent += 1
                self.last_error = ""
                return True
            self.last_error = f"HTTP {resp.status_code} from telemetry endpoint"
            return False
        except Exception as exc:
            self.last_error = f"Telemetry send error: {exc}"
            return False

    def close(self) -> None:
        try:
            self._session.close()
        except Exception:
            pass

    @staticmethod
    def _opt_float(val: str | None) -> float | None:
        if not val:
            return None
        try:
            return float(val)
        except ValueError:
            return None

    @staticmethod
    def _opt_int(val: str | None) -> int | None:
        if not val:
            return None
        try:
            return int(float(val))
        except ValueError:
            return None

    @staticmethod
    def _opt_bool(val: str | None) -> bool | None:
        if not val:
            return None
        low = val.lower()
        if low in ("1", "true", "yes"):
            return True
        if low in ("0", "false", "no"):
            return False
        return None

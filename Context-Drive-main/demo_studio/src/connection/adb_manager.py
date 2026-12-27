"""Cross-location ADB discovery, device detection, and port forwarding."""

from __future__ import annotations

from dataclasses import dataclass
import os
from pathlib import Path
import shutil
import subprocess
from typing import Sequence


@dataclass(frozen=True)
class AdbDevice:
    serial: str
    state: str
    model: str = ""
    product: str = ""

    @property
    def is_ready(self) -> bool:
        return self.state == "device"


@dataclass(frozen=True)
class AdbStatusSnapshot:
    adb_available: bool
    adb_path: str
    devices: list[AdbDevice]
    forward_active: bool
    forward_rules: list[str]
    error_message: str = ""

    @property
    def connected_device(self) -> AdbDevice | None:
        for d in self.devices:
            if d.is_ready:
                return d
        return self.devices[0] if self.devices else None


class AdbManager:
    """Discovers adb.exe on Windows without relying on hardcoded repo paths."""

    def __init__(self, custom_adb_path: str = "") -> None:
        self._custom_adb_path = custom_adb_path.strip()

    def set_custom_path(self, custom_adb_path: str) -> None:
        self._custom_adb_path = custom_adb_path.strip()

    def find_adb_executable(self) -> str | None:
        candidates: list[Path] = []
        if self._custom_adb_path:
            candidates.append(Path(self._custom_adb_path))

        which_adb = shutil.which("adb")
        if which_adb:
            candidates.append(Path(which_adb))

        for env_key in ("ANDROID_HOME", "ANDROID_SDK_ROOT"):
            val = os.environ.get(env_key, "").strip()
            if val:
                candidates.append(Path(val) / "platform-tools" / "adb.exe")

        local_app_data = os.environ.get("LOCALAPPDATA", "").strip()
        if local_app_data:
            candidates.append(
                Path(local_app_data) / "Android" / "Sdk" / "platform-tools" / "adb.exe"
            )

        candidates.append(
            Path.home() / "AppData" / "Local" / "Android" / "Sdk" / "platform-tools" / "adb.exe"
        )
        candidates.append(Path("C:/Android/platform-tools/adb.exe"))

        for c in candidates:
            try:
                if c.is_file():
                    return str(c.resolve())
            except OSError:
                continue
        return None

    def _run_adb(self, adb_path: str, args: Sequence[str], timeout: float = 4.0) -> subprocess.CompletedProcess[str]:
        creationflags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        return subprocess.run(
            [adb_path, *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            creationflags=creationflags,
        )

    def inspect_status(self, video_port: int = 8088) -> AdbStatusSnapshot:
        adb_path = self.find_adb_executable()
        if not adb_path:
            return AdbStatusSnapshot(
                adb_available=False,
                adb_path="",
                devices=[],
                forward_active=False,
                forward_rules=[],
                error_message=(
                    "adb.exe not found in PATH or Android SDK platform-tools. "
                    "Install Android Platform Tools or specify custom adb.exe path."
                ),
            )

        try:
            dev_proc = self._run_adb(adb_path, ["devices", "-l"])
            if dev_proc.returncode != 0:
                return AdbStatusSnapshot(
                    adb_available=True,
                    adb_path=adb_path,
                    devices=[],
                    forward_active=False,
                    forward_rules=[],
                    error_message=(dev_proc.stderr or dev_proc.stdout or "adb devices failed").strip(),
                )
            devices = self.parse_devices_output(dev_proc.stdout)

            fwd_proc = self._run_adb(adb_path, ["forward", "--list"])
            rules = [
                line.strip()
                for line in (fwd_proc.stdout or "").splitlines()
                if line.strip()
            ]
            target_rule = f"tcp:{video_port}"
            has_forward = any(target_rule in rule for rule in rules)

            err = ""
            if not devices:
                err = "No Android device detected over USB. Check cable and USB debugging."
            elif not any(d.is_ready for d in devices):
                states = ", ".join(f"{d.serial}:{d.state}" for d in devices)
                err = f"Device attached but not authorized/ready ({states}). Accept USB debugging prompt on phone."

            return AdbStatusSnapshot(
                adb_available=True,
                adb_path=adb_path,
                devices=devices,
                forward_active=has_forward,
                forward_rules=rules,
                error_message=err,
            )
        except Exception as exc:
            return AdbStatusSnapshot(
                adb_available=True,
                adb_path=adb_path,
                devices=[],
                forward_active=False,
                forward_rules=[],
                error_message=f"ADB command error: {exc}",
            )

    def setup_port_forwarding(
        self,
        *,
        video_port: int = 8088,
        telemetry_port: int | None = None,
        serial: str | None = None,
    ) -> tuple[bool, str]:
        adb_path = self.find_adb_executable()
        if not adb_path:
            return False, "adb.exe not found on this PC."

        prefix = ["-s", serial] if serial else []
        try:
            res_vid = self._run_adb(
                adb_path,
                [*prefix, "forward", f"tcp:{video_port}", f"tcp:{video_port}"],
            )
            if res_vid.returncode != 0:
                msg = (res_vid.stderr or res_vid.stdout or "Failed to run adb forward").strip()
                return False, msg

            if telemetry_port is not None:
                res_tel = self._run_adb(
                    adb_path,
                    [*prefix, "forward", f"tcp:{telemetry_port}", f"tcp:{telemetry_port}"],
                )
                if res_tel.returncode != 0:
                    msg = (res_tel.stderr or res_tel.stdout or "").strip()
                    return False, f"Video forwarded, but telemetry forward failed: {msg}"
            return True, f"ADB forwarding active on tcp:{video_port}" + (
                f" & tcp:{telemetry_port}" if telemetry_port else ""
            )
        except Exception as exc:
            return False, f"ADB forward failed: {exc}"

    @staticmethod
    def parse_devices_output(stdout: str) -> list[AdbDevice]:
        devices: list[AdbDevice] = []
        for raw_line in stdout.splitlines():
            line = raw_line.strip()
            if not line or line.startswith("List of devices"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            serial = parts[0]
            state = parts[1]
            model = ""
            product = ""
            for token in parts[2:]:
                if token.startswith("model:"):
                    model = token.split(":", 1)[1]
                elif token.startswith("product:"):
                    product = token.split(":", 1)[1]
            devices.append(
                AdbDevice(serial=serial, state=state, model=model, product=product)
            )
        return devices

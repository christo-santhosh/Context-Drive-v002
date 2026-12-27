"""Background QThread orchestrating unified playback, preview emission, JPEG encoding, and CDVF streaming."""

from __future__ import annotations

from dataclasses import dataclass
import queue
import threading
import time
import cv2
import numpy as np
from PySide6.QtCore import QThread, Signal
from PySide6.QtGui import QImage

from .cdvf import CdvfFrameMeta, pack_cdvf_packet
from .jpeg_encoder import resize_and_encode_jpeg
from .tcp_sender import CdvfTcpSender, QueuedCdvfPacket
from ..telemetry.optional_telemetry import OptionalTelemetrySender
from ..video.controller import PlaybackState, VideoPlaybackController
from ..video.metadata import VideoMetadata


@dataclass(frozen=True)
class StreamMetricsSnapshot:
    source_video_fps: float
    laptop_send_fps: float
    frames_sent: int
    frames_skipped: int
    stream_resolution: str
    jpeg_quality: int
    playback_position_sec: float
    playback_duration_sec: float
    playback_state: str
    send_errors: int
    telemetry_packets_sent: int


def bgr_to_qimage(bgr_frame: np.ndarray) -> QImage:
    """Convert BGR OpenCV ndarray to detached RGB QImage for safe Qt signal delivery."""
    rgb = cv2.cvtColor(bgr_frame, cv2.COLOR_BGR2RGB)
    h, w, ch = rgb.shape
    bytes_per_line = ch * w
    return QImage(rgb.data, w, h, bytes_per_line, QImage.Format.Format_RGB888).copy()


class PlaybackStreamWorker(QThread):
    """Single-clock worker handling OpenCV decode + preview + JPEG/CDVF + optional telemetry."""

    metadata_loaded = Signal(object)  # VideoMetadata
    preview_ready = Signal(QImage, float)  # image, position_sec
    playback_state_changed = Signal(str)  # PlaybackState.value
    metrics_updated = Signal(object)  # StreamMetricsSnapshot
    error_occurred = Signal(str)

    def __init__(
        self,
        tcp_sender: CdvfTcpSender,
        telemetry_sender: OptionalTelemetrySender,
        *,
        target_fps: float = 12.0,
        jpeg_quality: int = 75,
        target_width: int = 854,
        target_height: int = 480,
        preserve_aspect: bool = True,
    ) -> None:
        super().__init__()
        self._tcp_sender = tcp_sender
        self._telemetry_sender = telemetry_sender
        self._controller = VideoPlaybackController()
        self._cmd_queue: queue.Queue[tuple[str, object]] = queue.Queue()
        self._stop_requested = threading.Event()
        self._settings_lock = threading.Lock()

        self._target_fps = max(1.0, min(30.0, float(target_fps)))
        self._jpeg_quality = max(10, min(95, int(jpeg_quality)))
        self._target_width = max(0, int(target_width))
        self._target_height = max(0, int(target_height))
        self._preserve_aspect = bool(preserve_aspect)

        # Optional telemetry runtime configuration
        self._tel_mode = "off"
        self._tel_host = "127.0.0.1"
        self._tel_port = 8080
        self._tel_speed_kmh = 40.0
        self._tel_speed_limit: int | None = 50
        self._tel_is_raining = False
        self._tel_is_night = False
        self._tel_visibility = "clear"

        # Optional video-synchronized Map Demo configuration
        self._map_sync_enabled = False
        self._map_sync_speed_kmh = 36.0
        self._map_sync_start_lat: float | None = 12.9716
        self._map_sync_start_lon: float | None = 77.5946
        self._map_sync_dest_lat: float | None = None
        self._map_sync_dest_lon: float | None = None

        self._last_encoded_res = f"{self._target_width}x{self._target_height}"

    # ── Thread-safe UI Command Methods ──
    def load_video(self, path: str) -> None:
        self._cmd_queue.put(("load", path))

    def play(self) -> None:
        self._cmd_queue.put(("play", None))

    def pause(self) -> None:
        self._cmd_queue.put(("pause", None))

    def stop_playback(self) -> None:
        self._cmd_queue.put(("stop", None))

    def restart(self) -> None:
        self._cmd_queue.put(("restart", None))

    def seek(self, position_sec: float) -> None:
        self._cmd_queue.put(("seek", float(position_sec)))

    def set_playback_speed(self, speed: float) -> None:
        self._cmd_queue.put(("speed", float(speed)))

    def set_loop(self, enabled: bool) -> None:
        self._cmd_queue.put(("loop", bool(enabled)))

    def update_stream_settings(
        self,
        *,
        target_fps: float,
        jpeg_quality: int,
        target_width: int,
        target_height: int,
        preserve_aspect: bool,
    ) -> None:
        with self._settings_lock:
            self._target_fps = max(1.0, min(30.0, float(target_fps)))
            self._jpeg_quality = max(10, min(95, int(jpeg_quality)))
            self._target_width = max(0, int(target_width))
            self._target_height = max(0, int(target_height))
            self._preserve_aspect = bool(preserve_aspect)

    def update_telemetry_settings(
        self,
        *,
        mode: str,
        host: str,
        port: int,
        simulated_speed_kmh: float,
        simulated_speed_limit: int | None,
        simulated_is_raining: bool,
        simulated_is_night: bool,
        simulated_visibility: str,
    ) -> None:
        with self._settings_lock:
            self._tel_mode = mode
            self._tel_host = host
            self._tel_port = int(port)
            self._tel_speed_kmh = float(simulated_speed_kmh)
            self._tel_speed_limit = simulated_speed_limit
            self._tel_is_raining = bool(simulated_is_raining)
            self._tel_is_night = bool(simulated_is_night)
            self._tel_visibility = simulated_visibility

    def update_map_sync_settings(
        self,
        *,
        enabled: bool,
        speed_kmh: float,
        start_lat: float | None,
        start_lon: float | None,
        dest_lat: float | None = None,
        dest_lon: float | None = None,
    ) -> None:
        with self._settings_lock:
            self._map_sync_enabled = bool(enabled)
            self._map_sync_speed_kmh = max(1.0, min(140.0, float(speed_kmh)))
            self._map_sync_start_lat = start_lat
            self._map_sync_start_lon = start_lon
            self._map_sync_dest_lat = dest_lat
            self._map_sync_dest_lon = dest_lon

    def shutdown(self) -> None:
        self._stop_requested.set()
        self._cmd_queue.put(("shutdown", None))
        if self.isRunning():
            self.wait(2500)

    def run(self) -> None:
        last_tick = time.monotonic()
        last_metrics_emit = 0.0
        last_state = self._controller.state

        try:
            while not self._stop_requested.is_set():
                self._drain_commands()
                if self._stop_requested.is_set():
                    break

                with self._settings_lock:
                    target_fps = self._target_fps
                    jpeg_quality = self._jpeg_quality
                    target_w = self._target_width
                    target_h = self._target_height
                    preserve_aspect = self._preserve_aspect
                    tel_mode = self._tel_mode
                    tel_host = self._tel_host
                    tel_port = self._tel_port
                    tel_speed = self._tel_speed_kmh
                    tel_limit = self._tel_speed_limit
                    tel_rain = self._tel_is_raining
                    tel_night = self._tel_is_night
                    tel_vis = self._tel_visibility
                    ms_enabled = self._map_sync_enabled
                    ms_speed = self._map_sync_speed_kmh
                    ms_slat = self._map_sync_start_lat
                    ms_slon = self._map_sync_start_lon
                    ms_dlat = self._map_sync_dest_lat
                    ms_dlon = self._map_sync_dest_lon

                interval = 1.0 / max(1.0, target_fps)
                now = time.monotonic()

                if self._controller.state == PlaybackState.PLAYING:
                    dt_real = max(0.0, min(0.5, now - last_tick))
                    last_tick = now
                    step = self._controller.step(dt_real)
                    if step is not None:
                        self.preview_ready.emit(
                            bgr_to_qimage(step.bgr_frame),
                            step.video_time_sec,
                        )
                        if self._tcp_sender.is_connected:
                            try:
                                jpeg_bytes, enc_w, enc_h = resize_and_encode_jpeg(
                                    step.bgr_frame,
                                    target_width=target_w,
                                    target_height=target_h,
                                    jpeg_quality=jpeg_quality,
                                    preserve_aspect=preserve_aspect,
                                )
                                self._last_encoded_res = f"{enc_w}x{enc_h}"
                                packet = pack_cdvf_packet(
                                    CdvfFrameMeta(
                                        scenario_run_id=step.scenario_run_id,
                                        sequence_number=step.sequence_number,
                                        simulation_time=step.video_time_sec,
                                        simulation_frame=step.frame_index,
                                        width=enc_w,
                                        height=enc_h,
                                        map_sync_enabled=ms_enabled,
                                        playback_state=self._controller.state.value,
                                        simulated_speed_kmh=ms_speed,
                                        sim_start_lat=ms_slat,
                                        sim_start_lon=ms_slon,
                                        sim_dest_lat=ms_dlat,
                                        sim_dest_lon=ms_dlon,
                                    ),
                                    jpeg_bytes,
                                )
                                self._tcp_sender.enqueue(
                                    QueuedCdvfPacket(
                                        packet_bytes=packet,
                                        sequence_number=step.sequence_number,
                                        simulation_time_sec=step.video_time_sec,
                                        width=enc_w,
                                        height=enc_h,
                                        jpeg_quality=jpeg_quality,
                                    )
                                )
                            except Exception as exc:
                                self.error_occurred.emit(f"Frame encode/pack failed: {exc}")

                        if tel_mode != "off":
                            self._telemetry_sender.maybe_send(
                                mode=tel_mode,
                                host=tel_host,
                                port=tel_port,
                                scenario_run_id=step.scenario_run_id,
                                video_time_sec=step.video_time_sec,
                                frame_index=step.frame_index,
                                simulated_speed_kmh=tel_speed,
                                simulated_speed_limit=tel_limit,
                                simulated_is_raining=tel_rain,
                                simulated_is_night=tel_night,
                                simulated_visibility=tel_vis,
                            )
                else:
                    last_tick = now

                cur_state = self._controller.state
                if cur_state != last_state:
                    last_state = cur_state
                    self.playback_state_changed.emit(cur_state.value)

                if (now - last_metrics_emit) >= 0.25:
                    last_metrics_emit = now
                    meta = self._controller.metadata
                    self.metrics_updated.emit(
                        StreamMetricsSnapshot(
                            source_video_fps=meta.fps if meta else 0.0,
                            laptop_send_fps=self._tcp_sender.current_send_fps,
                            frames_sent=self._tcp_sender.frames_sent,
                            frames_skipped=self._tcp_sender.frames_skipped,
                            stream_resolution=self._last_encoded_res,
                            jpeg_quality=jpeg_quality,
                            playback_position_sec=self._controller.position_sec,
                            playback_duration_sec=meta.duration_sec if meta else 0.0,
                            playback_state=cur_state.value,
                            send_errors=self._tcp_sender.send_errors,
                            telemetry_packets_sent=self._telemetry_sender.packets_sent,
                        )
                    )

                elapsed = time.monotonic() - now
                sleep_dur = interval - elapsed if cur_state == PlaybackState.PLAYING else 0.03
                if sleep_dur > 0.002:
                    time.sleep(min(sleep_dur, 0.05))
        finally:
            self._controller.close()

    def _drain_commands(self) -> None:
        while True:
            try:
                cmd, arg = self._cmd_queue.get_nowait()
            except queue.Empty:
                break

            try:
                if cmd == "shutdown":
                    self._stop_requested.set()
                    return
                if cmd == "load":
                    meta, first = self._controller.load(str(arg))
                    self.metadata_loaded.emit(meta)
                    if first is not None:
                        self.preview_ready.emit(bgr_to_qimage(first), 0.0)
                    self.playback_state_changed.emit(self._controller.state.value)
                elif cmd == "play":
                    self._controller.play()
                    self.playback_state_changed.emit(self._controller.state.value)
                elif cmd == "pause":
                    self._controller.pause()
                    self.playback_state_changed.emit(self._controller.state.value)
                elif cmd == "stop":
                    frame = self._controller.stop()
                    if frame is not None:
                        self.preview_ready.emit(bgr_to_qimage(frame), 0.0)
                    self.playback_state_changed.emit(self._controller.state.value)
                elif cmd == "restart":
                    frame = self._controller.restart()
                    if frame is not None:
                        self.preview_ready.emit(bgr_to_qimage(frame), 0.0)
                    self.playback_state_changed.emit(self._controller.state.value)
                elif cmd == "seek":
                    frame = self._controller.seek(float(arg))
                    if frame is not None:
                        self.preview_ready.emit(
                            bgr_to_qimage(frame),
                            self._controller.position_sec,
                        )
                elif cmd == "speed":
                    self._controller.set_playback_speed(float(arg))
                elif cmd == "loop":
                    self._controller.set_loop(bool(arg))
            except Exception as exc:
                self.error_occurred.emit(f"Playback command '{cmd}' error: {exc}")

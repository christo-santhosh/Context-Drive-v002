"""Main desktop window coordinating library, playback, connection, monitoring, and scenarios."""

from __future__ import annotations

import logging
from pathlib import Path
import threading
from PySide6.QtCore import Qt, Signal
from PySide6.QtGui import QImage
from PySide6.QtWidgets import (
    QCheckBox,
    QComboBox,
    QFileDialog,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QListWidget,
    QListWidgetItem,
    QMainWindow,
    QMessageBox,
    QPushButton,
    QSlider,
    QSplitter,
    QStatusBar,
    QTabWidget,
    QTextEdit,
    QVBoxLayout,
    QWidget,
)

from ..connection.adb_manager import AdbManager, AdbStatusSnapshot
from ..core.config import AppConfig, AppPaths, ConfigStore
from ..scenarios.manager import (
    SCENARIO_TAXONOMY,
    ScenarioMarker,
    ScenarioMetadataManager,
    VideoScenarioMetadata,
)
from ..streaming.stream_worker import PlaybackStreamWorker, StreamMetricsSnapshot
from ..streaming.tcp_sender import CdvfTcpSender, TcpConnectionState
from ..telemetry.optional_telemetry import OptionalTelemetrySender
from ..video.metadata import SUPPORTED_VIDEO_EXTENSIONS, VideoMetadata
from .widgets import (
    MapSyncPanel,
    OptionalTelemetryPanel,
    PhoneConnectionPanel,
    ScenarioPanel,
    StreamMonitoringPanel,
    VideoPreviewWidget,
    format_timestamp,
    set_pill,
)


class DemoStudioMainWindow(QMainWindow):
    """ContextDrive Demo Studio main window."""

    _log_signal = Signal(str)
    _tcp_state_signal = Signal(str, str)
    _adb_snapshot_signal = Signal(object)
    _connect_done_signal = Signal(bool, str)

    def __init__(self, paths: AppPaths, config: AppConfig, config_store: ConfigStore, logger: logging.Logger) -> None:
        super().__init__()
        self.paths = paths
        self.config = config
        self.config_store = config_store
        self.logger = logger

        self.setWindowTitle("ContextDrive Demo Studio — Portable Video Controller")
        self.resize(1320, 820)
        self.setMinimumSize(1024, 680)

        self._adb = AdbManager(config.connection.custom_adb_path)
        self._tcp_sender = CdvfTcpSender(
            on_state_changed=lambda st, msg: self._tcp_state_signal.emit(st.value, msg)
        )
        self._telemetry_sender = OptionalTelemetrySender()
        self._scenario_mgr = ScenarioMetadataManager(paths.scenario_metadata_dir)

        self._current_meta: VideoMetadata | None = None
        self._current_scenario: VideoScenarioMetadata | None = None
        self._slider_dragging = False
        self._playback_pos_sec = 0.0
        self._suppress_settings_save = True

        self._worker = PlaybackStreamWorker(
            self._tcp_sender,
            self._telemetry_sender,
            target_fps=config.streaming.target_fps,
            jpeg_quality=config.streaming.jpeg_quality,
            target_width=config.streaming.target_width,
            target_height=config.streaming.target_height,
            preserve_aspect=config.streaming.preserve_source_aspect,
        )

        self._build_ui()
        self._bind_signals()
        self._load_config_into_ui()
        self._suppress_settings_save = False

        self._worker.start()
        self._refresh_adb_async()
        self.logger.info("ContextDrive Demo Studio started (base=%s)", self.paths.base_dir)

    # ── UI Construction ──
    def _build_ui(self) -> None:
        root = QWidget()
        self.setCentralWidget(root)
        outer = QVBoxLayout(root)
        outer.setContentsMargins(10, 10, 10, 6)
        outer.setSpacing(8)

        # Header banner
        hdr = QHBoxLayout()
        title_lbl = QLabel("ContextDrive Demo Studio")
        title_lbl.setStyleSheet("font-size: 18px; font-weight: 700; color: #FFFFFF;")
        subtitle_lbl = QLabel("Portable Desktop Video Controller -> Nothing Phone 2a (:8088 CDVF)")
        subtitle_lbl.setStyleSheet("color: #8B949E; font-size: 12px;")
        hdr.addWidget(title_lbl)
        hdr.addSpacing(12)
        hdr.addWidget(subtitle_lbl)
        hdr.addStretch()
        outer.addLayout(hdr)

        splitter = QSplitter(Qt.Orientation.Horizontal)
        splitter.setChildrenCollapsible(False)
        outer.addWidget(splitter, 1)

        # ── Left Pane: Video Library & Metadata ──
        left_pane = QWidget()
        left_layout = QVBoxLayout(left_pane)
        left_layout.setContentsMargins(0, 0, 4, 0)

        lib_group = QGroupBox("Video Library")
        lib_layout = QVBoxLayout(lib_group)
        btn_row = QHBoxLayout()
        self.btn_import_video = QPushButton("Open Video File...")
        self.btn_import_video.setObjectName("primaryBtn")
        self.btn_clear_recent = QPushButton("Clear List")
        btn_row.addWidget(self.btn_import_video, 2)
        btn_row.addWidget(self.btn_clear_recent, 1)
        lib_layout.addLayout(btn_row)

        self.lst_videos = QListWidget()
        lib_layout.addWidget(self.lst_videos, 1)

        self.lbl_video_meta = QLabel("No video selected.\nSelect an .mp4 / .avi clip to preview and stream.")
        self.lbl_video_meta.setWordWrap(True)
        self.lbl_video_meta.setStyleSheet(
            "background-color: #0D1117; border: 1px solid #2A313C; border-radius: 6px; padding: 8px; color: #C9D1D9; font-size: 12px;"
        )
        lib_layout.addWidget(self.lbl_video_meta)
        left_layout.addWidget(lib_group, 3)

        # Scenario / Telemetry / Logs Tabs on Left-Bottom
        self.tabs_left = QTabWidget()
        self.scenario_panel = ScenarioPanel(SCENARIO_TAXONOMY)
        self.telemetry_panel = OptionalTelemetryPanel()
        self.map_sync_panel = MapSyncPanel()
        self.txt_logs = QTextEdit()
        self.txt_logs.setReadOnly(True)
        self.txt_logs.setStyleSheet("font-family: Consolas, monospace; font-size: 11px;")
        self.tabs_left.addTab(self.scenario_panel, "Scenario Info")
        self.tabs_left.addTab(self.map_sync_panel, "Map Sync")
        self.tabs_left.addTab(self.telemetry_panel, "Telemetry (Opt)")
        self.tabs_left.addTab(self.txt_logs, "Logs")
        left_layout.addWidget(self.tabs_left, 2)

        splitter.addWidget(left_pane)

        # ── Center Pane: Preview & Playback Controls ──
        center_pane = QWidget()
        center_layout = QVBoxLayout(center_pane)
        center_layout.setContentsMargins(4, 0, 4, 0)
        center_layout.setSpacing(8)

        self.preview_widget = VideoPreviewWidget()
        center_layout.addWidget(self.preview_widget, 1)

        player_box = QGroupBox("Video Player (Unified Preview & Stream Timeline)")
        player_layout = QVBoxLayout(player_box)
        player_layout.setSpacing(8)

        seek_row = QHBoxLayout()
        self.lbl_time_now = QLabel("00:00")
        self.lbl_time_now.setObjectName("metricValue")
        self.sld_seek = QSlider(Qt.Orientation.Horizontal)
        self.sld_seek.setRange(0, 1000)
        self.sld_seek.setEnabled(False)
        self.lbl_time_total = QLabel("00:00")
        self.lbl_time_total.setObjectName("metricValue")
        seek_row.addWidget(self.lbl_time_now)
        seek_row.addWidget(self.sld_seek, 1)
        seek_row.addWidget(self.lbl_time_total)
        player_layout.addLayout(seek_row)

        ctrl_row = QHBoxLayout()
        self.btn_play = QPushButton("Play")
        self.btn_play.setObjectName("successBtn")
        self.btn_pause = QPushButton("Pause")
        self.btn_stop = QPushButton("Stop")
        self.btn_stop.setObjectName("dangerBtn")
        self.btn_restart = QPushButton("Restart")

        self.cmb_speed = QComboBox()
        for label, spd in [("0.5x", 0.5), ("1.0x", 1.0), ("1.5x", 1.5), ("2.0x", 2.0)]:
            self.cmb_speed.addItem(label, spd)
        self.cmb_speed.setCurrentIndex(1)

        self.chk_loop = QCheckBox("Loop")

        for w in (self.btn_play, self.btn_pause, self.btn_stop, self.btn_restart):
            w.setEnabled(False)
            ctrl_row.addWidget(w)
        ctrl_row.addSpacing(8)
        ctrl_row.addWidget(QLabel("Speed:"))
        ctrl_row.addWidget(self.cmb_speed)
        ctrl_row.addSpacing(8)
        ctrl_row.addWidget(self.chk_loop)
        ctrl_row.addStretch()
        player_layout.addLayout(ctrl_row)

        center_layout.addWidget(player_box)
        splitter.addWidget(center_pane)

        # ── Right Pane: Phone Connection & Stream Monitoring ──
        right_pane = QWidget()
        right_layout = QVBoxLayout(right_pane)
        right_layout.setContentsMargins(4, 0, 0, 0)
        right_layout.setSpacing(8)

        self.connection_panel = PhoneConnectionPanel()
        self.monitoring_panel = StreamMonitoringPanel()
        right_layout.addWidget(self.connection_panel)
        right_layout.addWidget(self.monitoring_panel)

        checklist = QGroupBox("Quick Demo Checklist (Phone Side)")
        chk_layout = QVBoxLayout(checklist)
        chk_lbl = QLabel(
            "1. Connect Nothing Phone 2a over USB with USB Debugging enabled.\n"
            "2. In ContextDrive on phone, switch source pill to CARLA (virtual camera).\n"
            "3. Click 'ADB Forward :8088' -> 'Connect Stream'.\n"
            "4. Select an .mp4 clip and press Play. YOLO26 + RoadGuard run on phone."
        )
        chk_lbl.setWordWrap(True)
        chk_lbl.setStyleSheet("color: #8B949E; font-size: 12px; line-height: 1.35;")
        chk_layout.addWidget(chk_lbl)
        right_layout.addWidget(checklist)
        right_layout.addStretch()

        splitter.addWidget(right_pane)
        splitter.setSizes([330, 580, 400])

        self.setStatusBar(QStatusBar())
        self.statusBar().showMessage("Ready")

    def _bind_signals(self) -> None:
        self._log_signal.connect(self._append_log_line)
        self._tcp_state_signal.connect(self._on_tcp_state_changed)
        self._adb_snapshot_signal.connect(self._on_adb_snapshot)
        self._connect_done_signal.connect(self._on_connect_finished)

        # Library
        self.btn_import_video.clicked.connect(self._on_import_video)
        self.btn_clear_recent.clicked.connect(self._on_clear_recent)
        self.lst_videos.itemClicked.connect(self._on_video_item_clicked)

        # Player
        self.btn_play.clicked.connect(self._on_play)
        self.btn_pause.clicked.connect(self._on_pause)
        self.btn_stop.clicked.connect(self._on_stop)
        self.btn_restart.clicked.connect(self._on_restart)
        self.cmb_speed.currentIndexChanged.connect(self._on_speed_changed)
        self.chk_loop.toggled.connect(self._on_loop_toggled)

        self.sld_seek.sliderPressed.connect(lambda: setattr(self, "_slider_dragging", True))
        self.sld_seek.sliderReleased.connect(self._on_seek_released)
        self.sld_seek.valueChanged.connect(self._on_seek_slider_moved)

        # Worker
        self._worker.metadata_loaded.connect(self._on_metadata_loaded)
        self._worker.preview_ready.connect(self._on_preview_ready)
        self._worker.playback_state_changed.connect(self._on_playback_state_changed)
        self._worker.metrics_updated.connect(self._on_metrics_updated)
        self._worker.error_occurred.connect(self._on_worker_error)

        # Connection panel
        self.connection_panel.refresh_adb_requested.connect(self._refresh_adb_async)
        self.connection_panel.setup_forward_requested.connect(self._setup_adb_forward_async)
        self.connection_panel.connect_requested.connect(self._on_connect_clicked)
        self.connection_panel.disconnect_requested.connect(self._on_disconnect_clicked)
        self.connection_panel.settings_changed.connect(self._on_connection_or_stream_settings_changed)
        self.connection_panel.txt_host.editingFinished.connect(self._save_config_from_ui)
        self.connection_panel.spn_port.valueChanged.connect(lambda _: self._save_config_from_ui())

        # Scenarios
        self.scenario_panel.add_marker_requested.connect(self._on_add_marker)
        self.scenario_panel.save_requested.connect(self._on_save_scenario)
        self.scenario_panel.jump_to_marker_requested.connect(self._worker.seek)

        # Optional telemetry
        self.telemetry_panel.telemetry_changed.connect(self._sync_telemetry_settings)
        self.telemetry_panel.load_csv_requested.connect(self._on_load_csv)
        self.telemetry_panel.clear_csv_requested.connect(self._on_clear_csv)

        # Video-synchronized Map Demo controls
        self.map_sync_panel.settings_changed.connect(self._sync_map_sync_settings)
        self.map_sync_panel.play_sync_requested.connect(self._on_play_synced)
        self.map_sync_panel.pause_sync_requested.connect(self._on_pause)
        self.map_sync_panel.restart_sync_requested.connect(self._on_restart)

    def _load_config_into_ui(self) -> None:
        c = self.config.connection
        idx = self.connection_panel.cmb_mode.findData(c.mode)
        if idx >= 0:
            self.connection_panel.cmb_mode.setCurrentIndex(idx)
        self.connection_panel.txt_host.setText(c.active_host)
        self.connection_panel.spn_port.setValue(c.video_port)

        s = self.config.streaming
        self.connection_panel.spn_fps.setValue(s.target_fps)
        self.connection_panel.spn_quality.setValue(s.jpeg_quality)
        res_idx = self.connection_panel.cmb_res.findData((s.target_width, s.target_height))
        if res_idx >= 0:
            self.connection_panel.cmb_res.setCurrentIndex(res_idx)
        self.connection_panel.chk_preserve_aspect.setChecked(s.preserve_source_aspect)

        p = self.config.playback
        spd_idx = self.cmb_speed.findData(p.default_speed)
        if spd_idx >= 0:
            self.cmb_speed.setCurrentIndex(spd_idx)
        self.chk_loop.setChecked(p.loop)
        self._worker.set_playback_speed(p.default_speed)
        self._worker.set_loop(p.loop)

        t = self.config.telemetry
        tel_idx = self.telemetry_panel.cmb_mode.findData(t.mode)
        if tel_idx >= 0:
            self.telemetry_panel.cmb_mode.setCurrentIndex(tel_idx)
        self.telemetry_panel.spn_tel_port.setValue(c.telemetry_port)
        self.telemetry_panel.spn_sim_speed.setValue(t.simulated_speed_kmh)
        self.telemetry_panel.spn_sim_limit.setValue(t.simulated_speed_limit)
        self.telemetry_panel.chk_rain.setChecked(t.simulated_is_raining)
        self.telemetry_panel.chk_night.setChecked(t.simulated_is_night)
        if t.csv_path and Path(t.csv_path).is_file():
            try:
                count = self._telemetry_sender.load_csv(t.csv_path)
                self.telemetry_panel.lbl_csv.setText(f"{Path(t.csv_path).name} ({count} rows)")
            except Exception:
                pass
        self._sync_telemetry_settings()

        for vp in self.config.recent_videos:
            self._add_video_list_item(vp)

    def _save_config_from_ui(self) -> None:
        if self._suppress_settings_save:
            return
        mode = self.connection_panel.cmb_mode.currentData() or "usb_adb"
        host = self.connection_panel.txt_host.text().strip() or "127.0.0.1"
        self.config.connection.mode = mode
        if mode == "usb_adb":
            self.config.connection.usb_host = host
        else:
            self.config.connection.wifi_host = host
        self.config.connection.video_port = int(self.connection_panel.spn_port.value())
        self.config.connection.telemetry_port = int(self.telemetry_panel.spn_tel_port.value())

        self.config.streaming.target_fps = float(self.connection_panel.spn_fps.value())
        self.config.streaming.jpeg_quality = int(self.connection_panel.spn_quality.value())
        rw, rh = self.connection_panel.cmb_res.currentData() or (854, 480)
        self.config.streaming.target_width = int(rw)
        self.config.streaming.target_height = int(rh)
        self.config.streaming.preserve_source_aspect = bool(
            self.connection_panel.chk_preserve_aspect.isChecked()
        )

        self.config.playback.default_speed = float(self.cmb_speed.currentData() or 1.0)
        self.config.playback.loop = bool(self.chk_loop.isChecked())

        self.config.telemetry.mode = self.telemetry_panel.cmb_mode.currentData() or "off"
        self.config.telemetry.simulated_speed_kmh = float(self.telemetry_panel.spn_sim_speed.value())
        self.config.telemetry.simulated_speed_limit = int(self.telemetry_panel.spn_sim_limit.value())
        self.config.telemetry.simulated_is_raining = bool(self.telemetry_panel.chk_rain.isChecked())
        self.config.telemetry.simulated_is_night = bool(self.telemetry_panel.chk_night.isChecked())
        self.config.telemetry.csv_path = self._telemetry_sender.csv_path

        try:
            self.config_store.save(self.config)
        except Exception as exc:
            self.logger.warning("Failed to persist settings: %s", exc)

    # ── Log Bridge ──
    def emit_log(self, line: str) -> None:
        self._log_signal.emit(line)

    def _append_log_line(self, line: str) -> None:
        self.txt_logs.append(line)

    # ── Video Library Handlers ──
    def _on_import_video(self) -> None:
        exts = " ".join(f"*{e}" for e in SUPPORTED_VIDEO_EXTENSIONS)
        file_path, _ = QFileDialog.getOpenFileName(
            self,
            "Select Road Video Clip",
            str(self.paths.base_dir),
            f"Video Files ({exts});;All Files (*.*)",
        )
        if not file_path:
            return
        self._select_video_path(file_path)

    def _select_video_path(self, file_path: str) -> None:
        if not Path(file_path).is_file():
            QMessageBox.warning(self, "File Not Found", f"Video file does not exist:\n{file_path}")
            return
        self.config.add_recent_video(file_path)
        self._add_video_list_item(file_path, select=True)
        self._save_config_from_ui()
        self.logger.info("Loading video: %s", file_path)
        self._worker.load_video(file_path)

    def _add_video_list_item(self, file_path: str, select: bool = False) -> None:
        norm = str(Path(file_path))
        for i in range(self.lst_videos.count()):
            item = self.lst_videos.item(i)
            if item.data(Qt.ItemDataRole.UserRole) == norm:
                if select:
                    self.lst_videos.setCurrentItem(item)
                return
        item = QListWidgetItem(Path(norm).name)
        item.setToolTip(norm)
        item.setData(Qt.ItemDataRole.UserRole, norm)
        self.lst_videos.insertItem(0, item)
        if select:
            self.lst_videos.setCurrentItem(item)

    def _on_video_item_clicked(self, item: QListWidgetItem) -> None:
        path = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(path, str):
            self._select_video_path(path)

    def _on_clear_recent(self) -> None:
        self.lst_videos.clear()
        self.config.recent_videos.clear()
        self._save_config_from_ui()

    def _on_metadata_loaded(self, meta: VideoMetadata) -> None:
        self._current_meta = meta
        self.lbl_video_meta.setText(
            f"File: {meta.filename}\n"
            f"Duration: {format_timestamp(meta.duration_sec)} ({meta.duration_sec:.1f}s) | "
            f"Resolution: {meta.resolution_label} | Source FPS: {meta.fps:.2f}"
        )
        self.lbl_time_now.setText("00:00")
        self.lbl_time_total.setText(format_timestamp(meta.duration_sec))
        self.sld_seek.setEnabled(meta.duration_sec > 0)
        self.sld_seek.setValue(0)
        for btn in (self.btn_play, self.btn_pause, self.btn_stop, self.btn_restart):
            btn.setEnabled(True)

        self._load_scenario_for(meta.filename)
        self.statusBar().showMessage(f"Loaded {meta.filename} ({meta.resolution_label} @ {meta.fps:.1f} FPS)")

    # ── Playback Controls ──
    def _on_play(self) -> None:
        self._worker.play()

    def _on_pause(self) -> None:
        self._worker.pause()

    def _on_stop(self) -> None:
        self._worker.stop_playback()

    def _on_restart(self) -> None:
        self._worker.restart()

    def _on_speed_changed(self) -> None:
        spd = float(self.cmb_speed.currentData() or 1.0)
        self._worker.set_playback_speed(spd)
        self._save_config_from_ui()

    def _on_loop_toggled(self, checked: bool) -> None:
        self._worker.set_loop(checked)
        self._save_config_from_ui()

    def _on_seek_slider_moved(self, value: int) -> None:
        if not self._slider_dragging or self._current_meta is None:
            return
        target = (value / 1000.0) * self._current_meta.duration_sec
        self.lbl_time_now.setText(format_timestamp(target))

    def _on_seek_released(self) -> None:
        self._slider_dragging = False
        if self._current_meta is None:
            return
        target = (self.sld_seek.value() / 1000.0) * self._current_meta.duration_sec
        self._worker.seek(target)

    def _on_preview_ready(self, img: QImage, pos_sec: float) -> None:
        self._playback_pos_sec = pos_sec
        self.preview_widget.set_frame(img)
        self.lbl_time_now.setText(format_timestamp(pos_sec))
        if not self._slider_dragging and self._current_meta and self._current_meta.duration_sec > 0:
            ratio = max(0.0, min(1.0, pos_sec / self._current_meta.duration_sec))
            self.sld_seek.blockSignals(True)
            self.sld_seek.setValue(int(round(ratio * 1000)))
            self.sld_seek.blockSignals(False)

    def _on_playback_state_changed(self, state_val: str) -> None:
        self.btn_play.setEnabled(state_val in ("ready", "paused", "stopped", "ended"))
        self.btn_pause.setEnabled(state_val == "playing")
        self.statusBar().showMessage(f"Playback: {state_val.upper()}")

    def _on_metrics_updated(self, snap: StreamMetricsSnapshot) -> None:
        self.monitoring_panel.lbl_state.setText(self._tcp_sender.state.value.upper())
        self.monitoring_panel.lbl_source_fps.setText(f"{snap.source_video_fps:.1f} FPS")
        self.monitoring_panel.lbl_send_fps.setText(f"{snap.laptop_send_fps:.1f} FPS")
        self.monitoring_panel.lbl_sent.setText(str(snap.frames_sent))
        self.monitoring_panel.lbl_skipped.setText(str(snap.frames_skipped))
        self.monitoring_panel.lbl_res_qual.setText(f"{snap.stream_resolution} @ Q{snap.jpeg_quality}")
        self.monitoring_panel.lbl_timestamp.setText(f"{snap.playback_position_sec:.2f} s")
        self.monitoring_panel.lbl_errors.setText(str(snap.send_errors))
        self._update_map_sync_readout(snap.playback_position_sec)

    def _on_worker_error(self, message: str) -> None:
        self.logger.error(message)
        self.statusBar().showMessage(message)

    # ── ADB & TCP Connection Handlers ──
    def _on_connection_or_stream_settings_changed(self) -> None:
        if not self._suppress_settings_save:
            mode = self.connection_panel.cmb_mode.currentData() or "usb_adb"
            expected_host = (
                self.config.connection.usb_host
                if mode == "usb_adb"
                else self.config.connection.wifi_host
            )
            self.connection_panel.txt_host.blockSignals(True)
            self.connection_panel.txt_host.setText(expected_host)
            self.connection_panel.txt_host.blockSignals(False)

        rw, rh = self.connection_panel.cmb_res.currentData() or (854, 480)
        preserve_aspect = bool(self.connection_panel.chk_preserve_aspect.isChecked())
        self._worker.update_stream_settings(
            target_fps=float(self.connection_panel.spn_fps.value()),
            jpeg_quality=int(self.connection_panel.spn_quality.value()),
            target_width=int(rw),
            target_height=int(rh),
            preserve_aspect=preserve_aspect,
        )
        self._save_config_from_ui()
        self._sync_telemetry_settings()

    def _refresh_adb_async(self) -> None:
        port = int(self.connection_panel.spn_port.value())

        def task() -> None:
            snap = self._adb.inspect_status(video_port=port)
            self._adb_snapshot_signal.emit(snap)

        threading.Thread(target=task, daemon=True).start()

    def _on_adb_snapshot(self, snap: AdbStatusSnapshot) -> None:
        if not snap.adb_available:
            set_pill(self.connection_panel.pill_adb, "ADB: Missing", "err")
            set_pill(self.connection_panel.pill_fwd, "Forward: Unavailable", "err")
            self.connection_panel.lbl_conn_detail.setText(snap.error_message)
            return

        dev = snap.connected_device
        if dev and dev.is_ready:
            label = f"ADB: {dev.model or dev.serial}"
            set_pill(self.connection_panel.pill_adb, label, "ok")
        elif dev:
            set_pill(self.connection_panel.pill_adb, f"ADB: {dev.state}", "warn")
        else:
            set_pill(self.connection_panel.pill_adb, "ADB: No Phone", "warn")

        if snap.forward_active:
            set_pill(self.connection_panel.pill_fwd, f"Forward :{self.connection_panel.spn_port.value()} ON", "ok")
        else:
            set_pill(self.connection_panel.pill_fwd, f"Forward :{self.connection_panel.spn_port.value()} OFF", "warn")

        if snap.error_message:
            self.connection_panel.lbl_conn_detail.setText(snap.error_message)
        elif dev and dev.is_ready:
            self.connection_panel.lbl_conn_detail.setText(
                f"Ready: {dev.serial} ({dev.model}) via {snap.adb_path}"
            )

    def _setup_adb_forward_async(self) -> None:
        vport = int(self.connection_panel.spn_port.value())
        tmode = self.telemetry_panel.cmb_mode.currentData() or "off"
        tport = int(self.telemetry_panel.spn_tel_port.value()) if tmode != "off" else None

        def task() -> None:
            snap = self._adb.inspect_status(video_port=vport)
            dev = snap.connected_device
            serial = dev.serial if dev and dev.is_ready else None
            ok, msg = self._adb.setup_port_forwarding(
                video_port=vport,
                telemetry_port=tport,
                serial=serial,
            )
            self.logger.info("ADB forward result (ok=%s): %s", ok, msg)
            snap2 = self._adb.inspect_status(video_port=vport)
            self._adb_snapshot_signal.emit(snap2)
            if not ok:
                self._connect_done_signal.emit(False, msg)

        threading.Thread(target=task, daemon=True).start()

    def _on_connect_clicked(self) -> None:
        self._save_config_from_ui()
        mode = self.connection_panel.cmb_mode.currentData() or "usb_adb"
        host = self.connection_panel.txt_host.text().strip() or "127.0.0.1"
        vport = int(self.connection_panel.spn_port.value())
        tmode = self.telemetry_panel.cmb_mode.currentData() or "off"
        tport = int(self.telemetry_panel.spn_tel_port.value()) if tmode != "off" else None

        self.connection_panel.btn_connect.setEnabled(False)
        self.connection_panel.lbl_conn_detail.setText(f"Connecting to {host}:{vport}...")

        def task() -> None:
            if mode == "usb_adb" and self.config.connection.auto_adb_forward:
                snap = self._adb.inspect_status(video_port=vport)
                dev = snap.connected_device
                serial = dev.serial if dev and dev.is_ready else None
                ok_fwd, fwd_msg = self._adb.setup_port_forwarding(
                    video_port=vport,
                    telemetry_port=tport,
                    serial=serial,
                )
                self._adb_snapshot_signal.emit(self._adb.inspect_status(video_port=vport))
                if not ok_fwd:
                    self._connect_done_signal.emit(False, f"ADB forwarding failed: {fwd_msg}")
                    return

            self._tcp_sender.reset_counters()
            ok, msg = self._tcp_sender.connect(
                host,
                vport,
                timeout_sec=self.config.streaming.socket_timeout_sec,
            )
            self._connect_done_signal.emit(ok, msg)

        threading.Thread(target=task, daemon=True).start()

    def _on_connect_finished(self, ok: bool, msg: str) -> None:
        self.connection_panel.btn_connect.setEnabled(not ok)
        self.connection_panel.btn_disconnect.setEnabled(ok)
        self.connection_panel.lbl_conn_detail.setText(msg)
        if not ok:
            self.logger.warning(msg)
            self.statusBar().showMessage(msg)

    def _on_disconnect_clicked(self) -> None:
        self._tcp_sender.disconnect()
        self.connection_panel.btn_connect.setEnabled(True)
        self.connection_panel.btn_disconnect.setEnabled(False)

    def _on_tcp_state_changed(self, state_val: str, message: str) -> None:
        if state_val == TcpConnectionState.CONNECTED.value:
            set_pill(self.connection_panel.pill_tcp, "TCP: Connected", "ok")
            self.connection_panel.btn_connect.setEnabled(False)
            self.connection_panel.btn_disconnect.setEnabled(True)
        elif state_val == TcpConnectionState.CONNECTING.value:
            set_pill(self.connection_panel.pill_tcp, "TCP: Connecting", "warn")
        elif state_val == TcpConnectionState.ERROR.value:
            set_pill(self.connection_panel.pill_tcp, "TCP: Error", "err")
            self.connection_panel.btn_connect.setEnabled(True)
            self.connection_panel.btn_disconnect.setEnabled(False)
            self.logger.error(message)
        else:
            set_pill(self.connection_panel.pill_tcp, "TCP: Disconnected", "muted")
            self.connection_panel.btn_connect.setEnabled(True)
            self.connection_panel.btn_disconnect.setEnabled(False)

        self.connection_panel.lbl_conn_detail.setText(message)
        self.statusBar().showMessage(message)

    # ── Scenario Organizer Handlers ──
    def _load_scenario_for(self, filename: str) -> None:
        meta = self._scenario_mgr.load_for_video(filename)
        self._current_scenario = meta
        self.scenario_panel.cmb_category.setCurrentText(meta.category)
        self.scenario_panel.cmb_subcategory.setCurrentText(meta.subcategory)
        self.scenario_panel.txt_notes.setPlainText(meta.notes)
        self._render_markers(meta.markers)
        self.scenario_panel.lbl_saved_path.setText(
            self._scenario_mgr.metadata_path_for(filename).name
        )

    def _render_markers(self, markers: list[ScenarioMarker]) -> None:
        self.scenario_panel.lst_markers.clear()
        for m in sorted(markers, key=lambda x: x.timestamp_sec):
            item = QListWidgetItem(f"[{format_timestamp(m.timestamp_sec)}] {m.description}")
            item.setData(Qt.ItemDataRole.UserRole, m.timestamp_sec)
            self.scenario_panel.lst_markers.addItem(item)

    def _on_add_marker(self, desc: str) -> None:
        if self._current_meta is None:
            return
        if self._current_scenario is None:
            self._current_scenario = VideoScenarioMetadata(video_filename=self._current_meta.filename)
        self._current_scenario.markers.append(
            ScenarioMarker(timestamp_sec=round(self._playback_pos_sec, 2), description=desc)
        )
        self._render_markers(self._current_scenario.markers)
        self._on_save_scenario()

    def _on_save_scenario(self) -> None:
        if self._current_meta is None:
            QMessageBox.information(self, "No Video", "Load a video clip before saving scenario metadata.")
            return
        if self._current_scenario is None:
            self._current_scenario = VideoScenarioMetadata(video_filename=self._current_meta.filename)
        self._current_scenario.category = self.scenario_panel.cmb_category.currentText()
        self._current_scenario.subcategory = self.scenario_panel.cmb_subcategory.currentText()
        self._current_scenario.notes = self.scenario_panel.txt_notes.toPlainText().strip()
        saved = self._scenario_mgr.save(self._current_scenario)
        self.scenario_panel.lbl_saved_path.setText(f"Saved: {saved.name}")
        self.logger.info("Saved scenario metadata -> %s", saved)

    # ── Optional Telemetry Handlers ──
    def _sync_telemetry_settings(self) -> None:
        mode = self.telemetry_panel.cmb_mode.currentData() or "off"
        host = self.connection_panel.txt_host.text().strip() or "127.0.0.1"
        tport = int(self.telemetry_panel.spn_tel_port.value())
        speed = float(self.telemetry_panel.spn_sim_speed.value())
        limit = int(self.telemetry_panel.spn_sim_limit.value())
        rain = bool(self.telemetry_panel.chk_rain.isChecked())
        night = bool(self.telemetry_panel.chk_night.isChecked())

        self._worker.update_telemetry_settings(
            mode=mode,
            host=host,
            port=tport,
            simulated_speed_kmh=speed,
            simulated_speed_limit=limit,
            simulated_is_raining=rain,
            simulated_is_night=night,
            simulated_visibility="poor" if (rain or night) else "clear",
        )

        if mode == "off":
            self.telemetry_panel.lbl_tel_status.setText("Telemetry Status: OFF (Video-only stream)")
        elif mode == "simulated_override":
            self.telemetry_panel.lbl_tel_status.setText(
                f"Telemetry Status: SIMULATED OVERRIDE ({speed:.0f} km/h -> {host}:{tport})"
            )
        else:
            rows = self._telemetry_sender.csv_rows_loaded
            self.telemetry_panel.lbl_tel_status.setText(
                f"Telemetry Status: RECORDED CSV ({rows} rows -> {host}:{tport})"
            )
        self._save_config_from_ui()

    def _on_load_csv(self) -> None:
        path, _ = QFileDialog.getOpenFileName(
            self,
            "Select Recorded Telemetry CSV",
            str(self.paths.base_dir),
            "CSV Files (*.csv);;All Files (*.*)",
        )
        if not path:
            return
        try:
            count = self._telemetry_sender.load_csv(path)
            self.telemetry_panel.lbl_csv.setText(f"{Path(path).name} ({count} rows)")
            idx = self.telemetry_panel.cmb_mode.findData("recorded_csv")
            if idx >= 0:
                self.telemetry_panel.cmb_mode.setCurrentIndex(idx)
            self._sync_telemetry_settings()
        except Exception as exc:
            QMessageBox.warning(self, "CSV Load Failed", str(exc))

    def _on_clear_csv(self) -> None:
        self._telemetry_sender.clear_csv()
        self.telemetry_panel.lbl_csv.setText("No CSV telemetry loaded")
        idx = self.telemetry_panel.cmb_mode.findData("off")
        if idx >= 0:
            self.telemetry_panel.cmb_mode.setCurrentIndex(idx)
        self._sync_telemetry_settings()

    # ── Video-Synchronized Map Demo Handlers ──
    def _parse_optional_float(self, text: str) -> float | None:
        raw = text.strip()
        if not raw:
            return None
        try:
            return float(raw)
        except ValueError:
            return None

    def _sync_map_sync_settings(self) -> None:
        enabled = bool(self.map_sync_panel.chk_enable.isChecked())
        speed = float(self.map_sync_panel.spn_speed_kmh.value())
        slat = self._parse_optional_float(self.map_sync_panel.txt_start_lat.text())
        slon = self._parse_optional_float(self.map_sync_panel.txt_start_lon.text())
        dlat = self._parse_optional_float(self.map_sync_panel.txt_dest_lat.text())
        dlon = self._parse_optional_float(self.map_sync_panel.txt_dest_lon.text())
        self._worker.update_map_sync_settings(
            enabled=enabled,
            speed_kmh=speed,
            start_lat=slat,
            start_lon=slon,
            dest_lat=dlat,
            dest_lon=dlon,
        )
        self._update_map_sync_readout(self._playback_pos_sec)

    def _on_play_synced(self) -> None:
        if not self.map_sync_panel.chk_enable.isChecked():
            self.map_sync_panel.chk_enable.setChecked(True)
        self._sync_map_sync_settings()
        self._worker.play()

    def _update_map_sync_readout(self, pos_sec: float) -> None:
        import math

        slat = self._parse_optional_float(self.map_sync_panel.txt_start_lat.text())
        slon = self._parse_optional_float(self.map_sync_panel.txt_start_lon.text())
        if slat is None or slon is None:
            self.map_sync_panel.lbl_sim_pos.setText("Simulated Position: invalid start coords")
            return
        dlat = self._parse_optional_float(self.map_sync_panel.txt_dest_lat.text())
        dlon = self._parse_optional_float(self.map_sync_panel.txt_dest_lon.text())
        speed_mps = float(self.map_sync_panel.spn_speed_kmh.value()) / 3.6
        dist_m = speed_mps * max(0.0, pos_sec)

        if dlat is not None and dlon is not None:
            phi1, phi2 = math.radians(slat), math.radians(dlat)
            dl = math.radians(dlon - slon)
            y = math.sin(dl) * math.cos(phi2)
            x = math.cos(phi1) * math.sin(phi2) - math.sin(phi1) * math.cos(phi2) * math.cos(dl)
            brng = math.atan2(y, x)
            # Clamp to total distance
            a = math.sin((phi2 - phi1) / 2) ** 2 + math.cos(phi1) * math.cos(phi2) * math.sin(dl / 2) ** 2
            total_m = 6371000.0 * 2.0 * math.atan2(math.sqrt(a), math.sqrt(max(0.0, 1.0 - a)))
            dist_m = min(dist_m, total_m)
        else:
            brng = 0.0  # North default

        ang = dist_m / 6371000.0
        lat1 = math.radians(slat)
        lon1 = math.radians(slon)
        lat2 = math.asin(math.sin(lat1) * math.cos(ang) + math.cos(lat1) * math.sin(ang) * math.cos(brng))
        lon2 = lon1 + math.atan2(
            math.sin(brng) * math.sin(ang) * math.cos(lat1),
            math.cos(ang) - math.sin(lat1) * math.sin(lat2),
        )
        state_tag = "ON" if self.map_sync_panel.chk_enable.isChecked() else "OFF"
        self.map_sync_panel.lbl_sim_pos.setText(
            f"Map Sync [{state_tag}]: {math.degrees(lat2):.5f}, {math.degrees(lon2):.5f} "
            f"(t={pos_sec:.1f}s, {dist_m:.0f}m)"
        )

    # ── Clean Shutdown ──
    def closeEvent(self, event) -> None:  # noqa: N802
        self._save_config_from_ui()
        self.logger.info("Shutting down ContextDrive Demo Studio...")
        self._worker.shutdown()
        self._tcp_sender.disconnect()
        self._telemetry_sender.close()
        super().closeEvent(event)

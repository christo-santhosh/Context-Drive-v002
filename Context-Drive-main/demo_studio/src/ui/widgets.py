"""Modular PySide6 UI widgets for ContextDrive Demo Studio."""

from __future__ import annotations

from PySide6.QtCore import Qt, Signal
from PySide6.QtGui import QImage, QPixmap
from PySide6.QtWidgets import (
    QCheckBox,
    QComboBox,
    QDoubleSpinBox,
    QFormLayout,
    QGridLayout,
    QGroupBox,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QListWidget,
    QPushButton,
    QSizePolicy,
    QSpinBox,
    QTextEdit,
    QVBoxLayout,
    QWidget,
)


def format_timestamp(seconds: float) -> str:
    sec = max(0, int(seconds))
    mins, rem = divmod(sec, 60)
    hrs, mins = divmod(mins, 60)
    if hrs > 0:
        return f"{hrs:02d}:{mins:02d}:{rem:02d}"
    return f"{mins:02d}:{rem:02d}"


def set_pill(label: QLabel, text: str, kind: str) -> None:
    obj = {
        "ok": "statusPillOk",
        "warn": "statusPillWarn",
        "err": "statusPillErr",
    }.get(kind, "statusPillMuted")
    label.setObjectName(obj)
    label.setText(text)
    label.style().unpolish(label)
    label.style().polish(label)


class VideoPreviewWidget(QLabel):
    """Aspect-preserving preview surface fed directly by PlaybackStreamWorker."""

    def __init__(self) -> None:
        super().__init__("Select a road video clip to begin")
        self.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.setMinimumSize(480, 270)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Expanding)
        self.setStyleSheet(
            "background-color: #07090D; border: 1px solid #2A313C; border-radius: 10px; color: #8B949E;"
        )
        self._last_pixmap: QPixmap | None = None

    def set_frame(self, image: QImage) -> None:
        self._last_pixmap = QPixmap.fromImage(image)
        self._render_scaled()

    def clear_preview(self, message: str = "No video loaded") -> None:
        self._last_pixmap = None
        self.setPixmap(QPixmap())
        self.setText(message)

    def resizeEvent(self, event) -> None:  # noqa: N802
        super().resizeEvent(event)
        if self._last_pixmap is not None:
            self._render_scaled()

    def _render_scaled(self) -> None:
        if self._last_pixmap is None or self.width() <= 0 or self.height() <= 0:
            return
        scaled = self._last_pixmap.scaled(
            self.size(),
            Qt.AspectRatioMode.KeepAspectRatio,
            Qt.TransformationMode.SmoothTransformation,
        )
        self.setPixmap(scaled)


class StreamMonitoringPanel(QGroupBox):
    """Displays live laptop stream metrics without conflating with Android inference FPS."""

    def __init__(self) -> None:
        super().__init__("Stream Monitoring (Laptop Sender)")
        grid = QGridLayout(self)
        grid.setHorizontalSpacing(14)
        grid.setVerticalSpacing(6)

        self.lbl_state = self._make_val("DISCONNECTED")
        self.lbl_source_fps = self._make_val("0.0 FPS")
        self.lbl_send_fps = self._make_val("0.0 FPS")
        self.lbl_sent = self._make_val("0")
        self.lbl_skipped = self._make_val("0")
        self.lbl_res_qual = self._make_val("854x480 @ Q75")
        self.lbl_timestamp = self._make_val("0.00 s")
        self.lbl_errors = self._make_val("0")

        rows = [
            ("Stream State:", self.lbl_state, "Source Video FPS:", self.lbl_source_fps),
            ("Laptop Send FPS:", self.lbl_send_fps, "Frames Sent:", self.lbl_sent),
            ("Frames Skipped:", self.lbl_skipped, "Stream Profile:", self.lbl_res_qual),
            ("Frame Timestamp:", self.lbl_timestamp, "Tx Errors:", self.lbl_errors),
        ]
        for r, (l1, v1, l2, v2) in enumerate(rows):
            grid.addWidget(QLabel(l1), r, 0)
            grid.addWidget(v1, r, 1)
            grid.addWidget(QLabel(l2), r, 2)
            grid.addWidget(v2, r, 3)

    @staticmethod
    def _make_val(text: str) -> QLabel:
        lbl = QLabel(text)
        lbl.setObjectName("metricValue")
        return lbl


class PhoneConnectionPanel(QGroupBox):
    """USB/ADB and Wi-Fi connection setup and diagnostics panel."""

    refresh_adb_requested = Signal()
    setup_forward_requested = Signal()
    connect_requested = Signal()
    disconnect_requested = Signal()
    settings_changed = Signal()

    def __init__(self) -> None:
        super().__init__("Phone Connection (CDVF Receiver :8088)")
        layout = QVBoxLayout(self)
        layout.setSpacing(8)

        form = QFormLayout()
        form.setSpacing(6)

        self.cmb_mode = QComboBox()
        self.cmb_mode.addItem("USB / ADB (Recommended)", "usb_adb")
        self.cmb_mode.addItem("Wi-Fi TCP Direct", "wifi")
        form.addRow("Connection Mode:", self.cmb_mode)

        host_row = QHBoxLayout()
        self.txt_host = QLineEdit("127.0.0.1")
        self.spn_port = QSpinBox()
        self.spn_port.setRange(1024, 65535)
        self.spn_port.setValue(8088)
        host_row.addWidget(self.txt_host, 3)
        host_row.addWidget(QLabel(":"))
        host_row.addWidget(self.spn_port, 1)
        form.addRow("Target Host / Port:", host_row)

        profile_row = QHBoxLayout()
        self.spn_fps = QDoubleSpinBox()
        self.spn_fps.setRange(1.0, 30.0)
        self.spn_fps.setValue(12.0)
        self.spn_fps.setSuffix(" FPS")

        self.spn_quality = QSpinBox()
        self.spn_quality.setRange(20, 95)
        self.spn_quality.setValue(75)
        self.spn_quality.setPrefix("Q")

        self.cmb_res = QComboBox()
        self.cmb_res.addItem("480x360 (Low Bandwidth)", (480, 360))
        self.cmb_res.addItem("640x480 (Balanced 4:3)", (640, 480))
        self.cmb_res.addItem("854x480 (Dashcam 480p)", (854, 480))
        self.cmb_res.addItem("960x540 (Dashcam HD)", (960, 540))
        self.cmb_res.addItem("1280x720 (720p High Detail)", (1280, 720))
        self.cmb_res.addItem("Source Resolution", (0, 0))
        self.cmb_res.setCurrentIndex(2)

        self.chk_preserve_aspect = QCheckBox("Keep Aspect")
        self.chk_preserve_aspect.setChecked(True)

        profile_row.addWidget(self.spn_fps)
        profile_row.addWidget(self.spn_quality)
        profile_row.addWidget(self.cmb_res)
        profile_row.addWidget(self.chk_preserve_aspect)
        form.addRow("Stream Profile:", profile_row)

        layout.addLayout(form)

        # Status indicators
        pills = QHBoxLayout()
        self.pill_adb = QLabel("ADB: Checking...")
        set_pill(self.pill_adb, "ADB: Checking...", "muted")
        self.pill_fwd = QLabel("Forward :8088: --")
        set_pill(self.pill_fwd, "Forward :8088: --", "muted")
        self.pill_tcp = QLabel("TCP: Disconnected")
        set_pill(self.pill_tcp, "TCP: Disconnected", "muted")
        pills.addWidget(self.pill_adb)
        pills.addWidget(self.pill_fwd)
        pills.addWidget(self.pill_tcp)
        layout.addLayout(pills)

        self.lbl_conn_detail = QLabel("Connect Nothing Phone 2a via USB, switch app to CARLA source, then Connect.")
        self.lbl_conn_detail.setWordWrap(True)
        self.lbl_conn_detail.setStyleSheet("color: #8B949E; font-size: 12px;")
        layout.addWidget(self.lbl_conn_detail)

        btns = QHBoxLayout()
        self.btn_refresh_adb = QPushButton("Check USB / ADB")
        self.btn_adb_fwd = QPushButton("ADB Forward :8088")
        self.btn_connect = QPushButton("Connect Stream")
        self.btn_connect.setObjectName("primaryBtn")
        self.btn_disconnect = QPushButton("Disconnect")
        self.btn_disconnect.setEnabled(False)

        btns.addWidget(self.btn_refresh_adb)
        btns.addWidget(self.btn_adb_fwd)
        btns.addWidget(self.btn_connect)
        btns.addWidget(self.btn_disconnect)
        layout.addLayout(btns)

        self.btn_refresh_adb.clicked.connect(self.refresh_adb_requested)
        self.btn_adb_fwd.clicked.connect(self.setup_forward_requested)
        self.btn_connect.clicked.connect(self.connect_requested)
        self.btn_disconnect.clicked.connect(self.disconnect_requested)
        self.cmb_mode.currentIndexChanged.connect(lambda _: self.settings_changed.emit())
        self.spn_fps.valueChanged.connect(lambda _: self.settings_changed.emit())
        self.spn_quality.valueChanged.connect(lambda _: self.settings_changed.emit())
        self.cmb_res.currentIndexChanged.connect(lambda _: self.settings_changed.emit())
        self.chk_preserve_aspect.toggled.connect(lambda _: self.settings_changed.emit())


class ScenarioPanel(QWidget):
    """Scenario organizer + timestamp marker manager (presentation metadata only)."""

    save_requested = Signal()
    add_marker_requested = Signal(str)
    jump_to_marker_requested = Signal(float)

    def __init__(self, taxonomy: dict[str, list[str]]) -> None:
        super().__init__()
        self._taxonomy = taxonomy
        layout = QVBoxLayout(self)
        layout.setSpacing(8)

        info = QLabel(
            "For demo organization only — labels are stored locally as JSON and never sent to ContextDrive as detections."
        )
        info.setWordWrap(True)
        info.setStyleSheet("color: #8B949E; font-size: 11.5px;")
        layout.addWidget(info)

        form = QFormLayout()
        self.cmb_category = QComboBox()
        self.cmb_category.addItems(list(taxonomy.keys()))
        self.cmb_subcategory = QComboBox()
        self._refresh_subcategories()
        form.addRow("Category:", self.cmb_category)
        form.addRow("Sub-Scenario:", self.cmb_subcategory)
        layout.addLayout(form)

        self.txt_notes = QTextEdit()
        self.txt_notes.setMaximumHeight(56)
        self.txt_notes.setPlaceholderText("Notes for evaluator explanation...")
        layout.addWidget(self.txt_notes)

        marker_add_row = QHBoxLayout()
        self.txt_marker_desc = QLineEdit()
        self.txt_marker_desc.setPlaceholderText("Event description at current playback time...")
        self.btn_add_marker = QPushButton("+ Marker @ Now")
        marker_add_row.addWidget(self.txt_marker_desc, 1)
        marker_add_row.addWidget(self.btn_add_marker)
        layout.addLayout(marker_add_row)

        self.lst_markers = QListWidget()
        self.lst_markers.setMaximumHeight(110)
        layout.addWidget(self.lst_markers)

        save_row = QHBoxLayout()
        self.lbl_saved_path = QLabel("")
        self.lbl_saved_path.setStyleSheet("color: #8B949E; font-size: 11px;")
        self.btn_save = QPushButton("Save Scenario JSON")
        save_row.addWidget(self.lbl_saved_path, 1)
        save_row.addWidget(self.btn_save)
        layout.addLayout(save_row)

        self.cmb_category.currentTextChanged.connect(self._refresh_subcategories)
        self.btn_add_marker.clicked.connect(self._emit_add_marker)
        self.btn_save.clicked.connect(self.save_requested)
        self.lst_markers.itemDoubleClicked.connect(self._on_marker_dbl_click)

    def _refresh_subcategories(self) -> None:
        cat = self.cmb_category.currentText()
        self.cmb_subcategory.clear()
        self.cmb_subcategory.addItems(self._taxonomy.get(cat, []))

    def _emit_add_marker(self) -> None:
        desc = self.txt_marker_desc.text().strip() or "Notable scenario event"
        self.txt_marker_desc.clear()
        self.add_marker_requested.emit(desc)

    def _on_marker_dbl_click(self, item) -> None:
        ts = item.data(Qt.ItemDataRole.UserRole)
        if isinstance(ts, (int, float)):
            self.jump_to_marker_requested.emit(float(ts))


class OptionalTelemetryPanel(QWidget):
    """Explicitly labeled optional HTTP :8080 telemetry panel."""

    telemetry_changed = Signal()
    load_csv_requested = Signal()
    clear_csv_requested = Signal()

    def __init__(self) -> None:
        super().__init__()
        layout = QVBoxLayout(self)
        layout.setSpacing(8)

        note = QLabel(
            "Video-only mode works without telemetry. No GPS/IMU values are ever fabricated."
        )
        note.setWordWrap(True)
        note.setStyleSheet("color: #8B949E; font-size: 11.5px;")
        layout.addWidget(note)

        form = QFormLayout()
        self.cmb_mode = QComboBox()
        self.cmb_mode.addItem("Off (Video Only — Real Phone GPS/IMU)", "off")
        self.cmb_mode.addItem("Simulated Speed Override (Marked 'replay')", "simulated_override")
        self.cmb_mode.addItem("Recorded CSV Log (Synchronized Timestamp)", "recorded_csv")
        form.addRow("Telemetry Source:", self.cmb_mode)

        self.spn_tel_port = QSpinBox()
        self.spn_tel_port.setRange(1024, 65535)
        self.spn_tel_port.setValue(8080)
        form.addRow("HTTP Telemetry Port:", self.spn_tel_port)

        self.spn_sim_speed = QDoubleSpinBox()
        self.spn_sim_speed.setRange(0.0, 180.0)
        self.spn_sim_speed.setValue(40.0)
        self.spn_sim_speed.setSuffix(" km/h (SIMULATED)")
        form.addRow("Simulated Speed:", self.spn_sim_speed)

        self.spn_sim_limit = QSpinBox()
        self.spn_sim_limit.setRange(20, 140)
        self.spn_sim_limit.setValue(50)
        self.spn_sim_limit.setSuffix(" km/h")
        form.addRow("Speed Limit Tag:", self.spn_sim_limit)

        env_row = QHBoxLayout()
        self.chk_rain = QCheckBox("Simulated Rain")
        self.chk_night = QCheckBox("Simulated Night")
        env_row.addWidget(self.chk_rain)
        env_row.addWidget(self.chk_night)
        form.addRow("Environment Tag:", env_row)

        layout.addLayout(form)

        csv_row = QHBoxLayout()
        self.lbl_csv = QLabel("No CSV telemetry loaded")
        self.lbl_csv.setStyleSheet("color: #8B949E; font-size: 11.5px;")
        self.btn_load_csv = QPushButton("Load CSV...")
        self.btn_clear_csv = QPushButton("Clear")
        csv_row.addWidget(self.lbl_csv, 1)
        csv_row.addWidget(self.btn_load_csv)
        csv_row.addWidget(self.btn_clear_csv)
        layout.addLayout(csv_row)

        self.lbl_tel_status = QLabel("Telemetry Status: OFF (Video-only stream)")
        self.lbl_tel_status.setStyleSheet("color: #79C0FF; font-weight: 600;")
        layout.addWidget(self.lbl_tel_status)
        layout.addStretch()

        for sig in (
            self.cmb_mode.currentIndexChanged,
            self.spn_tel_port.valueChanged,
            self.spn_sim_speed.valueChanged,
            self.spn_sim_limit.valueChanged,
            self.chk_rain.stateChanged,
            self.chk_night.stateChanged,
        ):
            sig.connect(lambda *_: self.telemetry_changed.emit())

        self.btn_load_csv.clicked.connect(self.load_csv_requested)
        self.btn_clear_csv.clicked.connect(self.clear_csv_requested)


class MapSyncPanel(QWidget):
    """Controls for video-synchronized simulated GPS sent over CDVF metadata."""

    settings_changed = Signal()
    play_sync_requested = Signal()
    pause_sync_requested = Signal()
    restart_sync_requested = Signal()

    def __init__(self) -> None:
        super().__init__()
        layout = QVBoxLayout(self)
        layout.setContentsMargins(6, 6, 6, 6)
        layout.setSpacing(6)

        self.chk_enable = QCheckBox("Enable Map Synchronization (DEMO-only simulated GPS)")
        self.chk_enable.setStyleSheet("color: #79F2D0; font-weight: 600;")
        layout.addWidget(self.chk_enable)

        form = QFormLayout()
        form.setSpacing(5)

        start_row = QHBoxLayout()
        self.txt_start_lat = QLineEdit("12.971600")
        self.txt_start_lon = QLineEdit("77.594600")
        start_row.addWidget(QLabel("Lat:"))
        start_row.addWidget(self.txt_start_lat)
        start_row.addWidget(QLabel("Lon:"))
        start_row.addWidget(self.txt_start_lon)
        form.addRow("Start Pos:", start_row)

        dest_row = QHBoxLayout()
        self.txt_dest_lat = QLineEdit("")
        self.txt_dest_lat.setPlaceholderText("optional")
        self.txt_dest_lon = QLineEdit("")
        self.txt_dest_lon.setPlaceholderText("optional")
        dest_row.addWidget(QLabel("Lat:"))
        dest_row.addWidget(self.txt_dest_lat)
        dest_row.addWidget(QLabel("Lon:"))
        dest_row.addWidget(self.txt_dest_lon)
        form.addRow("Dest Pos:", dest_row)

        self.spn_speed_kmh = QDoubleSpinBox()
        self.spn_speed_kmh.setRange(1.0, 140.0)
        self.spn_speed_kmh.setValue(36.0)
        self.spn_speed_kmh.setSuffix(" km/h")
        form.addRow("Sim Speed:", self.spn_speed_kmh)
        layout.addLayout(form)

        btn_row = QHBoxLayout()
        self.btn_play_sync = QPushButton("Start Synced Play")
        self.btn_pause_sync = QPushButton("Pause")
        self.btn_restart_sync = QPushButton("Restart")
        btn_row.addWidget(self.btn_play_sync)
        btn_row.addWidget(self.btn_pause_sync)
        btn_row.addWidget(self.btn_restart_sync)
        layout.addLayout(btn_row)

        self.lbl_sim_pos = QLabel("Simulated Position: 12.97160, 77.59460 (t=0.0s)")
        self.lbl_sim_pos.setStyleSheet("color: #C9D1D9; font-family: Consolas, monospace; font-size: 11px;")
        layout.addWidget(self.lbl_sim_pos)

        note = QLabel(
            "All auto-created road hazards & proximity warnings run on-device in "
            "ContextDrive's Road Map tab (DEMO / SIMULATED only; never uploaded to physical feed)."
        )
        note.setWordWrap(True)
        note.setStyleSheet("color: #8B949E; font-size: 10.5px;")
        layout.addWidget(note)
        layout.addStretch()

        self.chk_enable.stateChanged.connect(lambda *_: self.settings_changed.emit())
        self.spn_speed_kmh.valueChanged.connect(lambda *_: self.settings_changed.emit())
        for w in (self.txt_start_lat, self.txt_start_lon, self.txt_dest_lat, self.txt_dest_lon):
            w.editingFinished.connect(self.settings_changed.emit)
        self.btn_play_sync.clicked.connect(self.play_sync_requested)
        self.btn_pause_sync.clicked.connect(self.pause_sync_requested)
        self.btn_restart_sync.clicked.connect(self.restart_sync_requested)

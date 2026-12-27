"""Modern dark theme styling for ContextDrive Demo Studio."""

DARK_QSS = """
QMainWindow, QWidget {
    background-color: #0E1117;
    color: #E6EDF3;
    font-family: "Segoe UI", "Inter", sans-serif;
    font-size: 13px;
}

QGroupBox {
    background-color: #161B22;
    border: 1px solid #2A313C;
    border-radius: 10px;
    margin-top: 10px;
    padding: 12px 10px 10px 10px;
    font-weight: 600;
    color: #9CC2FF;
}

QGroupBox::title {
    subcontrol-origin: margin;
    subcontrol-position: top left;
    left: 12px;
    padding: 0 6px;
    background-color: #161B22;
}

QPushButton {
    background-color: #21262D;
    color: #E6EDF3;
    border: 1px solid #30363D;
    border-radius: 7px;
    padding: 6px 12px;
    font-weight: 600;
}

QPushButton:hover {
    background-color: #2D333B;
    border-color: #4B5563;
}

QPushButton:pressed {
    background-color: #1B2027;
}

QPushButton:disabled {
    color: #6E7681;
    background-color: #161B22;
    border-color: #21262D;
}

QPushButton#primaryBtn {
    background-color: #0078D4;
    border-color: #1A8CE6;
    color: #FFFFFF;
}

QPushButton#primaryBtn:hover {
    background-color: #1084E0;
}

QPushButton#successBtn {
    background-color: #1F7A4C;
    border-color: #2EA043;
    color: #FFFFFF;
}

QPushButton#successBtn:hover {
    background-color: #27965E;
}

QPushButton#dangerBtn {
    background-color: #9E2A2B;
    border-color: #C93B3D;
    color: #FFFFFF;
}

QPushButton#dangerBtn:hover {
    background-color: #B53233;
}

QLineEdit, QComboBox, QSpinBox, QDoubleSpinBox, QTextEdit, QListWidget {
    background-color: #0D1117;
    color: #E6EDF3;
    border: 1px solid #30363D;
    border-radius: 6px;
    padding: 5px 8px;
}

QListWidget::item {
    padding: 6px 8px;
    border-radius: 5px;
}

QListWidget::item:selected {
    background-color: #1F3A5F;
    color: #79C0FF;
}

QSlider::groove:horizontal {
    height: 6px;
    background: #2A313C;
    border-radius: 3px;
}

QSlider::handle:horizontal {
    background: #58A6FF;
    border: 2px solid #0E1117;
    width: 14px;
    margin: -5px 0;
    border-radius: 8px;
}

QSlider::sub-page:horizontal {
    background: #388BFD;
    border-radius: 3px;
}

QTabWidget::pane {
    border: 1px solid #2A313C;
    border-radius: 8px;
    background: #161B22;
}

QTabBar::tab {
    background: #161B22;
    color: #8B949E;
    padding: 7px 14px;
    border-top-left-radius: 6px;
    border-top-right-radius: 6px;
    margin-right: 3px;
}

QTabBar::tab:selected {
    background: #21262D;
    color: #58A6FF;
    font-weight: 600;
}

QLabel#metricValue {
    color: #79C0FF;
    font-family: "Consolas", "Cascadia Mono", monospace;
    font-weight: 700;
    font-size: 13px;
}

QLabel#statusPillOk {
    background-color: #123524;
    color: #56D364;
    border: 1px solid #2EA043;
    border-radius: 10px;
    padding: 3px 10px;
    font-weight: 600;
}

QLabel#statusPillWarn {
    background-color: #3B2D0B;
    color: #E3B341;
    border: 1px solid #D29922;
    border-radius: 10px;
    padding: 3px 10px;
    font-weight: 600;
}

QLabel#statusPillErr {
    background-color: #3D1418;
    color: #FF7B72;
    border: 1px solid #F85149;
    border-radius: 10px;
    padding: 3px 10px;
    font-weight: 600;
}

QLabel#statusPillMuted {
    background-color: #21262D;
    color: #8B949E;
    border: 1px solid #30363D;
    border-radius: 10px;
    padding: 3px 10px;
    font-weight: 600;
}
"""

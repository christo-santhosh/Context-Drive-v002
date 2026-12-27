"""Portable entry point for ContextDrive Demo Studio."""

from __future__ import annotations

from pathlib import Path
import sys

from PySide6.QtWidgets import QApplication

# Ensure `src` imports resolve purely relative to this file's directory
BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

from src.core.config import AppPaths, ConfigStore
from src.core.logger import setup_logging
from src.ui.main_window import DemoStudioMainWindow
from src.ui.theme import DARK_QSS


def main() -> int:
    paths = AppPaths.from_base_dir(BASE_DIR)
    paths.ensure_directories()

    config_store = ConfigStore(paths)
    config = config_store.load()

    ui_log_target: DemoStudioMainWindow | None = None

    def forward_to_ui(line: str) -> None:
        if ui_log_target is not None:
            ui_log_target.emit_log(line)

    logger = setup_logging(paths.logs_dir, ui_callback=forward_to_ui)

    app = QApplication(sys.argv)
    app.setApplicationName("ContextDrive Demo Studio")
    app.setStyleSheet(DARK_QSS)

    window = DemoStudioMainWindow(paths, config, config_store, logger)
    ui_log_target = window
    window.show()
    return app.exec()


if __name__ == "__main__":
    raise SystemExit(main())

# ContextDrive Demo Studio — Portable Desktop Video Controller

**ContextDrive Demo Studio** is a standalone, portable Windows PySide6 desktop application that decodes real road videos (MP4, AVI, MOV, MKV) and streams frames over USB/ADB (`CDVF` v1 over TCP port `8088`) or Wi-Fi directly into the **ContextDrive** Android application on your Nothing Phone 2a.

All object detection (`YOLO26n`), road-hazard detection (`RoadGuard YOLOv8n INT8`), tracking (`ObjectTracker`, `TemporalRiskMemory`), risk assessment (`RiskEngine`, `RiskManager`), and voice/HUD alerts run **on the Android phone**. This desktop controller never depends on CARLA, Unreal Engine, or the main repository after setup.

---

## 1. Prerequisites

1. **Windows 10 / 11 (64-bit)**
2. **Python 3.12** installed (verify in PowerShell or CMD: `py -3.12 --version`)
3. **Android Platform Tools (`adb.exe`)** installed (e.g., `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe` or on `PATH`)
4. **Nothing Phone 2a** running the **ContextDrive** Android app

---

## 2. First-Time Setup (or Setup After Copying Folder)

> **Important:** Because Python `.venv` scripts embed absolute paths, whenever you copy `demo_studio/` to a new location (e.g. `D:\ContextDrive Demo Studio\`), always run `setup.bat` once inside the new folder.

1. Open the `demo_studio` folder in File Explorer or Terminal.
2. Double-click **`setup.bat`** (or run `.\setup.bat` in PowerShell/CMD).
3. Wait for `.venv` creation and package installation (`PySide6`, `opencv-python-headless`, `numpy`, `requests`).

---

## 3. Launch the Application

- Double-click **`run.bat`** (or run `.\run.bat` / `.venv\Scripts\python.exe main.py`).
- Configuration and logs are stored strictly inside this folder:
  - `config/settings.json`
  - `scenarios/metadata/`
  - `logs/demo_studio.log`

---

## 4. Connect Nothing Phone 2a Over USB (Recommended)

1. On your **Nothing Phone 2a**:
   - Open **Settings → About phone** and tap **Build number** 7 times to enable Developer Options.
   - Open **Settings → System → Developer options** and enable **USB debugging**.
   - Connect the phone to the laptop with a data-capable USB-C cable and tap **Allow** on the *"Allow USB debugging?"* prompt.
2. Open **ContextDrive** on the phone:
   - Tap the top-right perception source pill (**`PHONE` → `CARLA`**) so the app switches to its Virtual Camera (`CDVF` port `8088`) listener.
   - *(Optional telemetry only)* If you plan to use **Simulated Speed Override** or **Recorded CSV** telemetry (`:8080`), also tap the **`PHYSICAL` / `CARLA`** telemetry pill on the phone.
3. In **ContextDrive Demo Studio**:
   - Confirm Connection Mode is **`USB / ADB (Recommended)`**, host **`127.0.0.1`**, port **`8088`**.
   - Click **`Check USB / ADB`** $\to$ verify the phone shows `ADB: A142` (or your device serial) in green.
   - Click **`ADB Forward :8088`** $\to$ `adb forward tcp:8088 tcp:8088` is applied automatically.
   - Click **`Connect Stream`** $\to$ **`TCP: Connected`** turns green and the phone screen switches out of *"WAITING FOR CARLA CAMERA STREAM"*.

*(Wi-Fi alternative: select **`Wi-Fi TCP Direct`**, enter the phone's Wi-Fi IP address and port `8088`, ensure both devices are on the same hotspot/Wi-Fi without client isolation, and click **`Connect Stream`**.)*

---

## 5. Stream Road Videos & Use Playback Controls

1. Click **`Open Video File...`** and select any local `.mp4` / `.avi` / `.mov` road clip (e.g., approaching vehicles, potholes, speed breakers, pavement cracks, or clean-road negative clips).
2. The clip preview, filename, duration, source resolution, and source FPS appear immediately.
3. Use **`Play`**, **`Pause`**, **`Stop`**, **`Restart`**, the **timeline seek slider**, **playback speed (`0.5x`, `1x`, `1.5x`, `2x`)**, and **`Loop`** while watching live inference on the phone.
4. Both the desktop preview and the `CDVF` stream share **one unified playback clock**. When streaming falls behind over a slow link, the 1-slot latest-frame mailbox drops intermediate queued frames and reports **Frames Skipped** in **Stream Monitoring**.
5. *(Note)* **Laptop Send FPS** measures how fast frames leave the laptop; check the phone's **Diagnostics** tab / `DIAG` overlay pill for actual Android `YOLO26` and `RoadGuard` inference FPS & `p50`/`p95` latencies.

---

## 6. Scenario Organization & Optional Telemetry

- **Scenario Info tab:** Assign each clip a category (**Traffic**, **Road hazards**, **Mixed scenarios**, **Negative scenarios**), add notes, and click **`+ Marker @ Now`** during playback to record timestamped demo markers in `scenarios/metadata/*.scenario.json`. Double-click any marker to jump directly to that timestamp. These labels are purely for presenter organization and are **never** sent to the phone as detections.
- **Telemetry (Opt) tab:** Defaults to **`Off (Video Only)`** so the phone's real GPS/IMU or in-app overrides are left untouched. You may optionally select **`Simulated Speed Override`** (explicitly tagged `sessionSource: "replay"`) or **`Recorded CSV Log`** (synchronizing timestamps to `timestamp_sec` + `speed_kmh` rows). Never fabricates GPS coordinates or IMU shocks.

---

## 7. Moving `demo_studio/` to Another Location

You can copy the entire `demo_studio/` folder anywhere (e.g., `D:\ContextDrive Demo Studio\`, a USB drive, or another Windows 11 laptop) without copying the rest of the `ContextDrive` repository:

1. Copy `demo_studio/` to the destination folder.
2. Delete `.venv` if copied (or let `setup.bat` recreate it automatically).
3. Run **`setup.bat`** once in the new folder.
4. Run **`run.bat`**.

---

## 8. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `ADB: Missing` | `adb.exe` not in PATH or default SDK folder | Install Android Platform Tools or set `"custom_adb_path"` in `config/settings.json`. |
| `ADB: unauthorized` | USB debugging trust prompt not accepted | Unlock phone and tap **Allow USB debugging**. |
| `TCP connect failed (127.0.0.1:8088)` | Phone app is still in `PHONE` camera mode or forwarding not set | Tap **`PHONE` → `CARLA`** in ContextDrive on phone, then click **`ADB Forward :8088`** $\to$ **`Connect Stream`**. |
| Phone shows *CAMERA DATA STALE (>1s)* | Playback is paused or stopped for > 1 second | Expected when paused (`CarlaCameraStreamService` watchdog is `1000 ms`). Press **Play** to resume frames. |
| Road hazards detected in video, no phone bounding box | App overlay mode is `DRIVER` or RoadGuard skipped due to thermal/budget | Tap **`DRIVER` → `DIAG`** pill on the phone video feed to view detailed class boxes and latency. |

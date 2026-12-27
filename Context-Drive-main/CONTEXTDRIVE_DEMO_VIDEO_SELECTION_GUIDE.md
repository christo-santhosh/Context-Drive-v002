# ContextDrive — College Demo Video Selection Guide

**Scope:** Video-only demonstration via **ContextDrive Demo Studio** (`:8088` CDVF stream) to **Nothing Phone 2a** running ContextDrive (`yolo26n_w8a32.tflite` + `roadguard_yolov8n_int8.tflite`).  
**Excluded:** Telemetry/sensor-dependent alerts (overspeeding, IMU hard braking/sharp turning, weather, GPS).

---

## 1. Executive Summary

ContextDrive evaluates recorded dashcam clips on-device using two independent perception pipelines fed from Demo Studio's `854x480 @ Q75` (`12 FPS`, aspect-preserved) TCP stream:

1. **Traffic & VRU Pipeline (`yolo26n_w8a32.tflite`, `conf >= 0.25`, `iou = 0.45`):** Tracks `car`, `truck`, `bus`, `motorcycle`, `person`, and `bicycle` via [`ObjectTracker`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/managers/object_tracker.dart) (`IoU >= 0.30`, `maxMissedFrames = 3`) and scores collision risk in [`TemporalRiskMemory`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/engine/temporal_risk_memory.dart) using geometric-mean fusion $R = (c_t \cdot a_t \cdot p_t)^{1/3}$ over image-space closure rate, bounding-box area growth, and consecutive approaching persistence, followed by `3`-frame asymmetric hysteresis and `RiskConfirmationPolicy` (`150–250 ms`).
2. **Road-Surface Pipeline (`roadguard_yolov8n_int8.tflite`, `512x512`, bottom `70%` ROI, `conf >= 0.25`):** Runs every `6–10` traffic frames (`<= 2.0 FPS` in `carlaDemo` profile), tracks 5 pavement classes via [`RoadHazardTracker`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/managers/road_hazard_tracker.dart) (`confirmationFrames = 2`), computes a `0–100` safety score in [`RoadGuardRiskEngine`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/engine/roadguard_risk_engine.dart), and **only promotes confirmed acute shock hazards (`Pothole`, `Speed Breaker`)** into interruptive HUD + TTS alerts. Road cracks (`Longitudinal`, `Transverse`, `Alligator`) update the `0–100` safety score and dashboard/logs passively without interrupting the driver.

**Key takeaway for video selection:** Because ContextDrive uses **image-space temporal accumulation** (no radar, depth, or crossing-intention network), clips must keep the target hazard cleanly visible in a **forward-facing dashcam view** long enough to satisfy warmup + hysteresis + confirmation (`>= 1.0–1.5 s` of continuous closing for vehicles; `>= 2.5–3.5 s` inside the lower 70% frame for potholes/speed breakers).

---

## 2. Actual Implemented Alert Inventory (Video-Only Scope)

| Domain / Class | Exact Implemented Conditions | HUD Severity & Title | Spoken TTS (`RiskAlertService`) |
|---|---|---|---|
| **Traffic — Vehicle** (`car`, `truck`, `bus`, `motorcycle`) | `visibleFrames >= 4`, sustained `meanClosureRate > 0.002` or forward-corridor `meanAreaGrowth > 0.015`, `R >= 0.56` (`0.62` if `sceneDensity > 0.55`) held `>= 3` frames + `250 ms` confirmation | `CAUTION` (`>= 0.437`), `HIGH RISK` (`>= 0.62`), `CRITICAL HAZARD` (`>= 0.80`) — `<Class> Approaching` | **Yes** (`6s` High/Critical, `12s` Moderate cooldown) |
| **Traffic — VRU** (`person` / `bicycle`) | Same TempoRisk pipeline + `1.18x` corridor boost when approaching in forward corridor (`150 ms` confirmation) | `CAUTION` / `HIGH RISK` / `CRITICAL HAZARD` — `Pedestrian Ahead` or `Cyclist Ahead` | **Yes** (`"Yield immediately and allow extra clearance..."`) |
| **Road — Acute Shock** (`Pothole`, `Speed Breaker`) | Detected in lower `70%` ROI (`conf >= 0.25`), `visibleFrames >= 2` (`RoadHazardTracker`), `250 ms` confirmation. Without speed telemetry, maps to `MODERATE` (`< 0.55`) or `HIGH` (`improvedRisk >= 0.55`) | `CAUTION` or `HIGH RISK` — `Pothole Detected` / `Speed Breaker Ahead` (Note: Traffic ties beat Road `3 > 2`) | **Yes** (`"Pothole detected ahead. Reduce speed and avoid sudden manoeuvres."` / `"Speed breaker detected ahead. Reduce speed."`) |
| **Road — Passive Cracks** (`Longitudinal`, `Transverse`, `Alligator`) | Detected in lower `70%` ROI (`conf >= 0.25`). Updates `roadSafetyScore` (`0–100`), `RoadHazardTracker`, and `conditionExplanation` (`isPassive = true`) | **No interruptive alert** (HUD stays `MONITORING` unless another hazard triggers; safety score drops) | **No** (explicitly blocked in `RiskEngine` & `RiskAlertService`) |

---

## 3. Category A — Vehicle Approaching & Collision-Risk Scenario Guide

[`TemporalRiskMemory`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/engine/temporal_risk_memory.dart) does **not** alert merely because a car is visible or large. It distinguishes benign traffic from risky interactions via **three coupled requirements**:
- **Closure & Growth Agreement:** Geometric mean $(c_t \cdot a_t \cdot p_t)^{1/3}$ collapses if either downward bottom-edge closure ($c_t$) or area expansion ($a_t$) is flat.
- **Persistence ($p_t$):** Resets `persistenceFrames = 0` immediately whenever `meanClosureRate <= 0.002` and forward `meanAreaGrowth <= 0.015`.
- **Forward Corridor (`corridorHalfWidth = 0.34`):** Center bearing $|b| \le 0.22$ gets `1.0x`; $0.22 < |b| \le 0.34$ gets `0.78x`; lateral traffic $|b| > 0.34$ gets attenuated to `0.35x` **unless** inward cut-in velocity is detected ($b \cdot \bar{v}_x < -0.03 \rightarrow 0.92\text{x}$).

### Scenario Breakdown
1. **Gradual vehicle approach:** **FULLY SUPPORTED.** Car centered in lane (`|bearing| <= 0.22`) smoothly grows over `1.5–3.0 s`. Exercises `CAUTION` -> `HIGH RISK` (`Car Approaching`, `"Car ahead closing steadily/slowly"`). Ideal for demonstrating early temporal build-up.
2. **Rapidly closing distance:** **FULLY SUPPORTED.** Fast-expanding vehicle ahead (`normPerSec >= 0.12` or `areaGrowth >= 0.05`) drives $R \ge 0.80$, triggering `HIGH RISK` -> `CRITICAL HAZARD` (`"Car ahead closing rapidly"` + TTS). Best primary collision demo clip.
3. **Vehicle ahead suddenly slowing/stopping:** **FULLY SUPPORTED (visually).** Even without CAN/IMU speed, rapid visual growth of the decelerating lead vehicle triggers the exact same TempoRisk closure/area-growth escalation as rapid closing. (Note: `"Hard braking"` motion rule itself requires IMU/CARLA acceleration and is excluded.)
4. **Vehicle cutting into ego lane:** **FULLY SUPPORTED.** An off-center vehicle (`|bearing| > 0.22`) moving inward (`bearing * meanVel.dx < -0.03`) activates `cutIn` corridor relevance (`0.92x`) and `inForwardCorridor = true`, raising `CAUTION`/`HIGH RISK` as it enters center and expands. Needs `>= 1.5 s` of continuous tracked cut-in.
5. **Vehicle merging into driving path:** **PARTIALLY SUPPORTED.** Works when the merge is angled cleanly in front of the dashcam over `>= 1.5 s` with growing bounding box; fails or triggers late if the merging car enters sharply from the extreme side edge (`IoU` gap or `< 4` visible frames before near-miss).
6. **Vehicle passing in adjacent lane:** **FULLY SUPPORTED (suppression demo).** A vehicle moving down the left/right lane (`|bearing| > 0.34`) without cutting inward is scaled by `0.35x` (`corridorRelevance`), keeping $R$ below `0.56` so HUD stays `MONITORING` (or low `CAUTION` only if overtaking very close). Crucial negative-control clip to prove corridor filtering works.
7. **Dense traffic with multiple vehicles:** **PARTIALLY SUPPORTED.** [`TempoRiskConfig.contextDrive2`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/engine/temporal_risk_memory.dart#L68-L82) raises `effectiveThreshold` from `0.56` to `0.62` when `sceneDensity > 0.55` to curb false alarms. However, heavy occlusion or overlapping cars can still fragment IoU tracks or cause `highestRiskEntity` swaps. Good for stress testing, poor as a primary clarity clip.
8. **Normal traffic with no collision risk:** **FULLY SUPPORTED.** Vehicles maintaining steady following distance (`meanClosureRate <= 0.002`) keep `persistenceFrames = 0` and `R < 0.43`, leaving HUD green (`MONITORING`) despite visible bounding boxes. Essential baseline clip.

---

## 4. Category B — Pothole & Road-Hazard Scenario Guide

Implemented via [`RoadHazardDetectorService`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/services/road_hazard_detector_service.dart) (`roadguard_yolov8n_int8.tflite`, `512x512`, bottom `70%` ROI, `conf >= 0.25`, `iou = 0.45`) and [`RoadHazardTracker`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/managers/road_hazard_tracker.dart) (`iou >= 0.20` or downward center shift `<= 0.24`, `confirmationFrames = 2`).

**Important spatial limitation:** ContextDrive **does NOT detect lane lines or filter road hazards to the ego wheel track**. Any pothole or speed breaker detected inside the **lower 70% of the frame** (`y = 0.30..1.00`) is evaluated, and `AlertExplanationGenerator.cameraDirectionFromBoxX()` labels horizontal placement only (`front-left` if `cx < 0.28`, `front-right` if `cx > 0.72`, else `ahead`).

### Class-by-Class Support
1. **Pothole in driving path (Priority #1):** **FULLY SUPPORTED.** Detected anywhere in lower `70%` ROI; confirms after `2` RoadGuard detections (`~1.0–2.0 s` at `1–2 FPS` stride) + `250 ms` confirmation. Triggers `CAUTION` or `HIGH RISK` (`Pothole Detected`) + **spoken TTS** + drops `0–100` road safety score. Needs clear daylight asphalt contrast, hoodless/low-hood camera angle showing road `5–20 m` ahead, and slow-to-moderate approach (`20–40 km/h` visual speed) so it stays in ROI `>= 2.5–3.5 s`.
2. **Pothole near road edge:** **PARTIALLY SUPPORTED.** Model detects it identically (`front-left`/`front-right` label) and **still alerts** because there is no lane-boundary exclusion! Avoid in primary demo unless demonstrating lateral `front-left`/`front-right` labeling, as evaluators may ask why a shoulder pothole triggered a warning.
3. **Multiple potholes:** **PARTIALLY SUPPORTED.** All detected potholes render on the overlay and drop `roadSafetyScore`; `RoadGuardRiskEngine` selects the highest `baselineSeverity * meanConfidence` pothole as `primaryHazard`. Rapidly passing clusters can flicker IDs at `1–2 FPS` road stride.
4. **Longitudinal road cracks / 5. Transverse road cracks / 6. Alligator cracks:** **DETECTION ONLY (Passive Scoring).** `RoadHazardClass.isAcuteShockHazard` is `false`. Detected in lower `70%` ROI, drawn on overlay, logged to SQLite (`conditionExplanation`), and lower the `Road: <score>` tray metric, **but `RiskEngine` (`L410`) explicitly blocks them from interruptive HUD alerts and TTS.** Needs crisp close-range pavement texture (blurred `480p` compression easily washes out thin cracks; use `854x480` or `960x540` at `Q >= 75`).
7. **Speed breakers:** **FULLY SUPPORTED.** Highest paper severity (`25` vs pothole `20`), confirms after `2` detections in lower `70%` ROI, triggers `CAUTION`/`HIGH RISK` (`Speed Breaker Ahead`) + **spoken TTS** (`"Speed breaker detected ahead. Reduce speed."`). Works best with painted/marked speed humps (unmarked asphalt bumps have lower COCO/RDD recall).

---

## 5. Category C — Pedestrian & Vulnerable-Road-User (VRU) Scenario Guide

[`DetectionLabelNormalizer`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/models/detected_object.dart#L13-L89) maps `person`/`pedestrian` -> `person` (`trackingGroup: 'pedestrian'`) and `bicycle`/`cyclist`/`rider` -> `bicycle` (`trackingGroup: 'cyclist'`), both classified as `RoadObjectType.vulnerableRoadUser`.

**CRITICAL DISTINCTION:** ContextDrive performs **pedestrian detection, IoU tracking, and TempoRisk image-space approach scoring**, **NOT pedestrian crossing-intention prediction**. It has no pose estimator, skeleton/gaze model, or trajectory-intent classifier. In [`RiskEngine`](file:///c:/Users/chris/Documents/projects/ContextDrive/app/lib/engine/risk_engine.dart#L345-L374), a VRU triggers `"Pedestrian Ahead"` / `"Yield immediately..."` **only** if its bounding box closes toward the bottom-center camera corridor over `>= 4` frames (`TemporalRiskMemory` applies a `1.18x` VRU corridor multiplier when `inForwardCorridor && meanClosureRate > 0`).

### Scenario Breakdown
1. **Pedestrian standing beside road:** **DETECTION ONLY.** Detected & tracked (`cyanAccent` box), but outside forward corridor (`|bearing| > 0.34`, `0.35x` weight) with zero closure -> no collision alert (`MONITORING`).
2. **Pedestrian walking alongside road (shoulder/sidewalk):** **DETECTION ONLY.** Tracked cleanly; unless walking toward camera center, remains `MONITORING`.
3. **Pedestrian entering road from curb:** **PARTIALLY SUPPORTED.** Once stepping inward (`bearing * meanVel.dx < -0.03`), cut-in logic (`0.92x`) + `1.18x` VRU boost activates. However, small lateral pixels and `4`-frame warmup mean alerts only fire if the person enters `>= 1.5 s` before close proximity.
4. **Pedestrian crossing road (mid-distance):** **PARTIALLY SUPPORTED.** Triggers `CAUTION` / `HIGH RISK` (`Pedestrian Ahead`) if approaching/growing inside the central corridor (`|bearing| <= 0.34`) across `>= 4` frames; pure horizontal sideways walking at constant depth (`deltaDist ~ 0`) has low closure signal and may only show detection boxes.
5. **Pedestrian crossing directly in front of vehicle:** **FULLY SUPPORTED.** Centered in forward corridor (`|bearing| <= 0.22`) while camera advances toward them (`deltaDist > 0`, `areaGrowth > 0`, `1.18x` boost) triggers `Pedestrian Ahead` + TTS (`150 ms` fast confirmation).
6. **Cyclist near driving path:** **FULLY SUPPORTED (same VRU rule).** `bicycle` gets identical `1.18x` VRU corridor boost and `"Cyclist Ahead"` alert when closing in the forward corridor, or detection-only when riding stably outside the corridor.

---

## 6. Complete Scenario-to-Alert Matrix

| Scenario | Required video content | Actual implementation support | Expected alert / UI response | Required duration | Reliability / limitations |
|---|---|---|---|---|---|
| **Normal steady traffic** | Cars ahead at steady headway, clear lane | **FULLY SUPPORTED** | Green `MONITORING`, bounding boxes drawn, `Closing: NO` | `6–10 s` | High reliability; avoid sudden zooms |
| **Vehicle gradually approaching** | Lead car centered, steadily growing in frame | **FULLY SUPPORTED** | `MONITORING` -> `CAUTION` -> `HIGH RISK` (`Car Approaching`) + TTS | `5–8 s` | Needs smooth `>= 1.5 s` monotonic growth |
| **Vehicle rapidly closing / sudden stop ahead** | Lead car centered, rapidly expanding toward bottom | **FULLY SUPPORTED** | `HIGH RISK` -> `CRITICAL HAZARD` + urgent TTS | `4–7 s` | Very high if box fills `> 20%` height cleanly |
| **Vehicle cutting into lane** | Adjacent car drifting smoothly into center lane while closing | **FULLY SUPPORTED** | `CAUTION` / `HIGH RISK` once `bearing * vx < -0.03` & growing | `5–8 s` | Misses sudden `0.5 s` side-swipes (`< 4` frames) |
| **Vehicle merging into path** | Ramp/side vehicle angling into forward corridor | **PARTIALLY SUPPORTED** | `CAUTION` / `HIGH RISK` after entering forward box | `6–8 s` | Fails if car appears clipped at frame edge |
| **Adjacent-lane passing** | Car overtaking in neighbor lane (`\|x - 0.5\| > 0.34`), no cut-in | **FULLY SUPPORTED** | Box drawn, stays `MONITORING` (`0.35x` lateral attenuation) | `5–8 s` | Very close wide trucks can still edge near `0.34` |
| **Dense multi-vehicle traffic** | 4+ cars across lanes with mild headway changes | **PARTIALLY SUPPORTED** | `MONITORING` or occasional `CAUTION` (`0.62` density gate) | `6–10 s` | Occlusions can swap IDs or drop persistence |
| **Pothole in driving path** | Distinct dark/broken pothole in lower 70% frame, daylight | **FULLY SUPPORTED** | `CAUTION` / `HIGH RISK` (`Pothole Detected`) + TTS + lower `Road` score | `5–8 s` (`>= 2.5 s` in ROI) | RoadGuard runs at `1–2 FPS`; fast highway speed passes too fast |
| **Pothole near road edge** | Pothole near left/right asphalt shoulder | **PARTIALLY SUPPORTED** | Alerts identically (`front-left`/`front-right`) — no lane filter | `5–8 s` | No lane geometry; shoulder pothole triggers alert |
| **Multiple potholes** | 2–3 potholes in sequence on damaged road | **PARTIALLY SUPPORTED** | Multiple boxes, drops `Road` score, alerts on highest severity | `6–10 s` | Fast cluster passes can miss `2`-frame confirm |
| **Road cracks (Long. / Trans. / Alligator)** | Crisp close asphalt cracks in lower 70% frame | **DETECTION ONLY** | Boxes drawn + `Road` score drops + logged; **no banner/TTS** | `5–8 s` | Thin cracks easily lost if clip compressed `< 720p` |
| **Speed breaker** | Visible painted/raised speed hump across lower 70% frame | **FULLY SUPPORTED** | `CAUTION` / `HIGH RISK` (`Speed Breaker Ahead`) + TTS | `5–8 s` (`>= 2.5 s` in ROI) | Unmarked asphalt humps have poor recall |
| **Pedestrian standing / walking on side** | Person on sidewalk/shoulder outside lane center | **DETECTION ONLY** | Cyan box drawn; HUD stays `MONITORING` | `5–8 s` | No intention prediction |
| **Pedestrian entering / crossing ahead** | Person crossing into central corridor while ego approaches | **PARTIALLY SUPPORTED** (crossing in front: **FULLY SUPPORTED**) | `CAUTION` / `HIGH RISK` (`Pedestrian Ahead`) + `1.18x` boost + TTS | `5–8 s` | Pure sideways crossing at constant distance may not trigger closure |
| **Cyclist in / near driving path** | Cyclist ahead in lane closing vs riding on edge | **FULLY SUPPORTED** | `Cyclist Ahead` + TTS if closing in corridor; box-only on edge | `5–8 s` | Small distant cyclists require `>= 854x480` |
| **Pedestrian intention prediction** | Subtle head turn / curb hesitation before stepping | **NOT SUPPORTED** | Cannot predict intent before physical trajectory change | N/A | No pose/gaze/intent model in codebase |
| **Speeding / Weather / IMU Braking / GPS** | Highway speed, rain, phone jerk | **REQUIRES TELEMETRY OR OTHER SENSOR INPUT** | Excluded from video-only Demo Studio selection | N/A | Cannot be demonstrated from MP4 pixels alone |

---

## 7. Video Quality & Selection Requirements

To match Demo Studio's streaming profile (`854x480 @ Q75`, `12 FPS`, `Keep Aspect`) and ContextDrive's `640x640` / `512x512` TFLite inputs:
- **Perspective:** Rigid forward-facing windshield dashcam (horizontal horizon centered around `y = 0.35–0.45`, **minimal hood obstruction** so the lower `70%` RoadGuard ROI sees clean asphalt).
- **Resolution & FPS:** Source video `>= 1280x720` (720p `16:9` or `4:3`) at `24–30 FPS` (Demo Studio cleanly samples `12 FPS` at `852x480 Q75`).
- **Lighting & Clarity:** Clear daytime footage strongly preferred for potholes, cracks, and distant vehicles (night glare hides pavement distress and degrades COCO recall).
- **Clip Duration & Focus:** Trim clips to **`6–12 seconds`** containing **one clear primary event** preceded by `1.5–2 s` of clean lead-in (for tracker + TempoRisk warmup). Avoid `> 30 s` uncut drives with mixed random events.
- **Unsuitable Footage (Avoid):** Wide fisheye action cams with heavy barrel distortion, shaky handheld walking videos, wipers blocking the lens, extreme dashboard reflections, side-mounted cameras, or multi-hazard chaos clips.

---

## 8. Dataset Recommendations & Download Strategy

1. **Vehicles (Approaching, Cut-in, Normal, Adjacent Passing) — Nexar Dashcam Collision Prediction Dataset:**
   - **Why:** Standard forward-facing dashcam benchmark (`~40 s` clips, `1280x720`) directly aligned with TempoRisk's evaluation domain (`Nexar`).
   - **Shortlisting Strategy (No Blind Downloading):** Inspect the dataset's metadata CSV first:
     - Filter `target == 1` (positive near-collision/collision clips) with `time_of_day == 'Day'` and `weather == 'Clear'` to shortlist **rapid closing**, **sudden braking ahead**, and **cut-in** candidates.
     - Filter `target == 0` (negative clips) with daytime clear tags for **normal traffic** and **adjacent-lane passing**.
     - **Important:** Nexar CSV labels indicate positive/negative incident presence and timestamps, **not** whether a clip contains a cut-in vs. rear-end approach vs. pedestrian. Preview each shortlisted clip locally and trim a clean `7–10 s` window around the single target interaction before loading into Demo Studio.
   - **Source:** Official Kaggle / Nexar Dashcam Collision Prediction Challenge page (`kaggle.com/competitions/nexar-collision-prediction` — download selectively or preview individual clips rather than pulling the full multi-GB archive).

2. **Potholes, Speed Breakers & Cracks — RoadGuard / RDD2022 / Self-Recorded Indian Road Clips:**
   - **Why:** Top-down pavement datasets (e.g., pure vertical drone/handheld crack photos) fail in ContextDrive because `roadguard_yolov8n_int8.tflite` expects a **forward oblique vehicle perspective**.
   - **Recommended Sources:**
     - **RDD2022 (Road Damage Dataset — India/Japan subsets, forward windshield view):** Matches longitudinal/transverse/alligator cracks and potholes from a vehicle mount (`github.com/sekilab/RoadDamageDataset`). Note: image sequences or short converted clips work; for live Demo Studio streaming, **video** at `12–30 FPS` is far better than static frames.
     - **Self-Recorded Dashcam / Phone-Mount Clips (Highest Reliability for Potholes & Speed Breakers):** Mount a phone horizontally on a car/scooter windshield in clear daylight and record `10–15 s` approaches at `20–35 km/h` toward (a) a clear pothole, (b) a painted speed breaker, and (c) cracked asphalt. This guarantees exact camera angle (`70%` bottom ROI), `>= 2.5 s` dwell inside ROI for RoadGuard's `1–2 FPS` stride, and `1080p` clarity.

3. **Pedestrians & Cyclists — Indian Pedestrian / JAAD / Self-Recorded Clips:**
   - **JAAD (Joint Attention in Autonomous Driving, `data.nvision2.eecs.yorku.ca/JAAD_dataset/`):** Front-facing dashcam MP4 clips (`1080p`, `30 FPS`) with clear single-pedestrian crossings and sidewalk pedestrians—download only individual small clip subsets.
   - **Indian Pedestrian Intention / Local Dashcam Recordings:** Ideal for Indian road clothing, two-wheelers, and unmarked crossings. Again, visually verify that the pedestrian crosses into or stands inside the **central forward corridor** rather than far on the frame edge.

---

## 9. Recommended College Demonstration Sequence

Run all clips in **Demo Studio (`854x480`, `Q75`, `12 FPS`, Telemetry `OFF`)** with the phone in **CARLA** camera mode (`VIDEO ONLY` badge, Driver view by default, toggling `DIAG` briefly on Step 2 to show Track IDs if asked):

1. **Clip 1 — Normal Steady Traffic (Baseline Negative Control):**
   - *Audience sees:* Vehicles ahead with stable green bounding boxes; HUD remains green `MONITORING`, `Closing: NO`.
   - *Proves:* ContextDrive does **not** cry wolf just because cars are detected.
2. **Clip 2 — Adjacent-Lane Passing (Corridor Suppression):**
   - *Audience sees:* Car overtaking rapidly in the left/right lane while HUD stays `MONITORING`.
   - *Proves:* TempoRisk's `corridorHalfWidth = 0.34` (`0.35x` lateral attenuation) suppresses harmless adjacent passes.
3. **Clip 3 — Vehicle Gradually & Rapidly Approaching (Core Collision Anticipation):**
   - *Audience sees:* Lead car grows steadily then rapidly -> HUD escalates `MONITORING` -> `CAUTION` -> `HIGH RISK` / `CRITICAL HAZARD` (`"Car ahead closing rapidly. Tracked for X.X seconds."`) + spoken TTS.
   - *Proves:* Temporal memory ($R = (c_t \cdot a_t \cdot p_t)^{1/3}$), asymmetric hysteresis, dwell, and deterministic explanations work without telemetry.
   - *Limitation to state:* Image-space proxy only (no metric TTC/meters).
4. **Clip 4 — Vehicle Cutting Into Lane:**
   - *Audience sees:* Side-lane car drifting inward triggers `CAUTION` / `HIGH RISK` as inward velocity flips `inForwardCorridor = true`.
   - *Proves:* Cut-in velocity check distinguishes lane intruders from parallel traffic.
5. **Clip 5 — Pothole Ahead (RoadGuard Alert + TTS):**
   - *Audience sees:* Pothole enters bottom ROI -> `Road` safety score drops -> `CAUTION`/`HIGH RISK` (`Pothole Detected`) + TTS `"Pothole detected ahead. Reduce speed and avoid sudden manoeuvres."`.
   - *Proves:* Dual-model scheduling (`YOLO26n` + `RoadGuard INT8`), 2-frame confirmation, and unified arbitration.
   - *Limitation to state:* Evaluates the full bottom `70%` ROI (no lane-boundary filtering).
6. **Clip 6 — Road Cracks (Passive Condition Logging):**
   - *Audience sees:* Cracked road boxes appear and `Road: <score>` drops, while HUD stays calm (`MONITORING`) with zero TTS spam.
   - *Proves:* Intentional separation of acute shock hazards (`Pothole`, `Speed Breaker`) from passive pavement wear (`Cracks`).
7. **Clip 7 — Pedestrian Crossing in Front of Vehicle:**
   - *Audience sees:* Pedestrian enters forward corridor -> `Pedestrian Ahead` + TTS `"Yield immediately and allow extra clearance..."` (plus optionally a standing-on-curb clip showing detection-only `MONITORING`).
   - *Proves:* VRU detection, tracking, and `1.18x` corridor sensitivity—while honestly stating that crossing **intention prediction** is not implemented.

---

## 10. Unsupported or Unreliable Scenarios (Do Not Include)

- **Excluded telemetry-dependent rules:** Overspeeding, GPS speed display, IMU hard braking / rapid acceleration / sharp turning, OpenWeather rain/fog advisories, and night-speed rules.
- **Unimplemented computer-vision claims:** Pedestrian crossing-intention prediction, lane-line / ego-lane boundary detection, metric distance (`m`) or physical time-to-collision (`TTC`), and static-image pothole detection from single `0.3 s` flashes (`< 2` RoadGuard frames).
- **Unreliable footage:** Nighttime rain glare, extreme fisheye lenses, occluded `0.5 s` cut-ins, or overcrowded intersections with >10 overlapping vehicles.

---

## 11. Prioritized Final Video Acquisition Checklist (Initial 10 Clips)

### 1. **Scenario:** Vehicle rapidly approaching / sudden stop ahead
**Select a video showing:** Forward daytime dashcam view with a single centered lead vehicle whose bounding area expands rapidly over `3–6 s` as distance closes.  
**Why:** Exercises `ObjectTracker` continuity, `TemporalRiskMemory` $(c_t \cdot a_t \cdot p_t)^{1/3}$ saturation, `hysteresisFrames = 3`, and `CRITICAL`/`HIGH` escalation.  
**Expected result:** HUD escalates to `HIGH RISK` / `CRITICAL HAZARD` (`Car Approaching`) with `"Car ahead closing rapidly..."` and spoken TTS alert.  
**Source:** Nexar Collision Prediction dataset (`target == 1`, daytime clear, trimmed `6–8 s` before event).  
**Classification:** Fully supported.

### 2. **Scenario:** Pothole in driving path
**Select a video showing:** Clear daytime road approaching a distinct pothole centered in the lower `70%` of the frame at moderate speed (`>= 2.5–3.5 s` visibility before passing under hood).  
**Why:** Exercises `RoadGuard` (`roadguard_yolov8n_int8.tflite`) bottom ROI crop, `RoadHazardTracker` `2`-frame confirmation at `1–2 FPS` stride, and `RiskEngine` road-domain arbitration.  
**Expected result:** Road score drops (`< 80`), HUD raises `CAUTION` / `HIGH RISK` (`Pothole Detected`), and TTS speaks `"Pothole detected ahead. Reduce speed and avoid sudden manoeuvres."`.  
**Source:** Self-recorded daytime phone dashcam clip (most reliable) or forward-view RoadGuard/RDD video sample.  
**Classification:** Fully supported.

### 3. **Scenario:** Normal steady traffic (Negative control)
**Select a video showing:** Clear daytime highway/urban road with `1–3` cars ahead maintaining steady spacing for `6–10 s`.  
**Why:** Proves `persistenceFrames` stays `0` when `meanClosureRate <= 0.002`, preventing false alarms from detections alone.  
**Expected result:** Traffic bounding boxes appear on camera feed (`Closing: NO`), HUD stays green `MONITORING`, zero TTS.  
**Source:** Nexar (`target == 0`, daytime) or self-recorded dashcam clip.  
**Classification:** Fully supported.

### 4. **Scenario:** Vehicle passing in adjacent lane (Negative corridor control)
**Select a video showing:** Vehicle overtaking cleanly in the left or right neighbor lane (`|bearing| > 0.34`) without drifting toward the center of the camera view.  
**Why:** Directly demonstrates TempoRisk's `corridorHalfWidth = 0.34` (`0.35x` lateral attenuation).  
**Expected result:** Passing vehicle is tracked on overlay, but HUD remains `MONITORING` without triggering a collision warning.  
**Source:** Nexar (`target == 0`, multi-lane highway) or self-recorded dashcam clip.  
**Classification:** Fully supported.

### 5. **Scenario:** Pedestrian crossing in front of vehicle
**Select a video showing:** Daytime street where a pedestrian walks across the forward center lane (`|bearing| <= 0.25`) while the camera vehicle moves steadily toward them over `3–5 s`.  
**Why:** Exercises VRU normalization (`person`), `1.18x` VRU corridor multiplier, and fast `150 ms` VRU confirmation.  
**Expected result:** HUD triggers `CAUTION` / `HIGH RISK` (`Pedestrian Ahead`) and TTS announces `"Yield immediately and allow extra clearance for pedestrian or cyclist."`.  
**Source:** JAAD dataset (single-pedestrian crossing clip) or controlled self-recorded campus/parking-lot clip.  
**Classification:** Fully supported.

### 6. **Scenario:** Vehicle cutting into driving lane
**Select a video showing:** Adjacent-lane car drifting smoothly inward into the center lane over `2–3 s` while closer/slower than the ego camera.  
**Why:** Exercises `TemporalRiskMemory` cut-in condition (`bearing * meanVel.dx < -0.03` -> `0.92x` relevance) and `front-left` / `front-right` explanation directions.  
**Expected result:** HUD triggers `CAUTION` / `HIGH RISK` (`Car Approaching`, direction `front-left`/`front-right` -> `ahead`) + TTS.  
**Source:** Nexar (`target == 1`, daytime lane-change/cut-in clip).  
**Classification:** Fully supported.

### 7. **Scenario:** Speed breaker ahead
**Select a video showing:** Clear daytime approach (`20–30 km/h` visual speed, `>= 2.5 s` in lower `70%` ROI) toward a painted/marked speed breaker across the road.  
**Why:** Exercises RoadGuard `Speed Breaker` class (baseline severity `25`), 2-frame confirmation, and acute road-hazard alert path.  
**Expected result:** HUD raises `CAUTION` / `HIGH RISK` (`Speed Breaker Ahead`) and TTS speaks `"Speed breaker detected ahead. Reduce speed."`.  
**Source:** Self-recorded Indian road dashcam clip (painted speed hump).  
**Classification:** Fully supported.

### 8. **Scenario:** Road cracks (Longitudinal / Transverse / Alligator)
**Select a video showing:** Crisp daytime slow pass over clearly visible longitudinal, transverse, or alligator pavement cracks in the lower `70%` ROI (no potholes).  
**Why:** Demonstrates that ContextDrive detects cracks and lowers the `0–100` `Road` safety score while keeping passive defects non-interruptive (`isAcuteShockHazard == false`).  
**Expected result:** Crack boxes appear on overlay and `Road` score decreases, while HUD stays `MONITORING` with zero TTS interruption.  
**Source:** Self-recorded high-clarity daylight dashcam clip (`>= 720p`) or RDD2022 forward-view sequence.  
**Classification:** Detection only.

### 9. **Scenario:** Vehicle gradually approaching
**Select a video showing:** Lead car centered ahead whose bounding box grows smoothly and gradually over `4–6 s` (e.g., catching up to slower traffic).  
**Why:** Demonstrates smooth `CAUTION` -> `HIGH RISK` transition and `"closing slowly"` / `"closing steadily"` deterministic phrasing.  
**Expected result:** HUD transitions `MONITORING` -> `CAUTION` (and `HIGH RISK` if close enough) with matching TTS.  
**Source:** Nexar (`target == 0` or `1` slow catch-up) or self-recorded dashcam clip.  
**Classification:** Fully supported.

### 10. **Scenario:** Pedestrian standing beside the road + Cyclist near lane
**Select a video showing:** Clear daylight street with a pedestrian standing/walking on the sidewalk (`|bearing| > 0.34`) or a cyclist riding stably on the road edge.  
**Why:** Demonstrates honest boundary between **detection/tracking** vs **collision risk** (and clarifies absence of crossing-intention prediction).  
**Expected result:** Cyan VRU bounding boxes render cleanly; HUD remains `MONITORING` unless the cyclist/pedestrian moves into and closes in the forward corridor.  
**Source:** JAAD (sidewalk pedestrian) or self-recorded campus clip.  
**Classification:** Detection only (sidewalk) / Partially supported (edge cyclist).

# Community Road Hazard Sharing & Demo Mode Setup

ContextDrive extends its existing SQLite `HazardStore` (schema v2) and `CloudSyncService` to support **two-way sharing of road-surface hazards only** (`pothole`, `longitudinal_crack`, `transverse_crack`, `alligator_crack`, `speed_breaker`), plus a strictly isolated **Demo Mode** for manual hazard placement and simulated driver warnings.

## 1. Strict Data Separation

| Origin | `source` | `is_simulated` | Cloud Table | Included in Real Route Scoring? |
| --- | --- | --- | --- | --- |
| Physical drive detection | `physical` | `false` | `road_hazards` | Yes |
| Community report | `community` | `false` | `road_hazards` (downloaded) | Yes |
| CARLA / Video replay | `carla` / `replay` | `false` | *Never uploaded* | Yes (local only) |
| Local manual demo hazard | `demo` | `true` | *Local SQLite only* | **No** |
| Explicitly shared demo hazard | `demo_shared` | `true` | `demo_shared_hazards` (isolated) | **No** |

`HazardStore.fetchPendingSyncHazards()` strictly filters to `source = 'physical' AND is_simulated = 0`, so demo, CARLA, replay, and cached community hazards can never be uploaded as real detections.

## 2. Supabase Backend Setup (Zero Hardcoded Secrets)

1. Create a free Supabase project at [supabase.com](https://supabase.com).
2. Open the **SQL Editor** and run [SUPABASE_COMMUNITY_HAZARDS.sql](SUPABASE_COMMUNITY_HAZARDS.sql).
3. Copy your **Project URL** and **anon/public key**.
4. Either pass them at build/run time:
   ```powershell
   flutter build apk --debug `
     --dart-define=SUPABASE_URL=https://<project>.supabase.co `
     --dart-define=SUPABASE_ANON_KEY=<anon_key>
   ```
   **or** enter them at runtime on the **Road Map → Sync** dialog.

Without Supabase configured, ContextDrive continues working **offline-first** using local SQLite and the built-in **Demo JSON** share/import tool.

## 3. Primary Acceptance Scenario (User A → User B)

### Option A: With Supabase configured (Two devices/instances)
1. **User A:** Open **Road Map** → tap **Demo Mode** → **Tap Add Hazard** (or **Coords**) → select **Pothole**, **High (20)**, enable **Share to isolated demo feed** → **Save Demo Hazard**.
2. **User B:** Open **Road Map** → enable **Demo Mode** → tap **Sync** → the simulated pothole appears with a purple **`DEMO`** badge and **`SIMULATED DEMO`** origin pill.
3. **User B (approach simulation):** Tap **Sim Start** behind the pothole → **Sim Dest** ahead of the pothole → **Play Sim** (or **Step** / **Move Sim**).
4. Within `120 m` (and urgently within `45 m`), ContextDrive shows the **proximity warning banner** (`Simulated Pothole Ahead — ~XX m`) and speaks a single TTS warning (cooldown prevents repeats).

### Option B: Zero-Backend Offline Demo (No Supabase needed)
1. **User A:** Place simulated hazard(s) in **Demo Mode** → tap **Demo JSON** → **Copy User A Demo JSON**.
2. **User B:** Open **Demo Mode** → tap **Demo JSON** → paste JSON → **Import as Simulated Demo Hazards**.
3. Run **Sim Start → Sim Dest → Play Sim** to trigger proximity warnings.

## 4. Cleanup
Tap **Clear Demo** in Demo Mode to delete **only** `demo` / `demo_shared` records. Real `physical` and `community` records remain untouched.

## 5. Honest Verification Status
Automated tests verify two-way HTTP protocol behavior, SQLite v2 migration, spatial/key deduplication, strict source isolation, offline caching, demo JSON transfer, and proximity warnings using mocked HTTP clients and `sqflite_common_ffi`. Live two-device end-to-end cloud sharing against a real Supabase project should be verified after deploying `SUPABASE_COMMUNITY_HAZARDS.sql` and supplying project credentials.

-- ContextDrive Community Road Hazard Sharing — Supabase PostgreSQL Schema
--
-- Design goals:
--   1. Only road-surface hazards are stored (no vehicles, pedestrians, weather).
--   2. Real physical/community hazards live in `road_hazards` with a strict
--      DB-level CHECK constraint forbidding `is_simulated = true`.
--   3. Explicitly shared demo/simulated hazards live in a completely isolated
--      `demo_shared_hazards` table so demonstrations never pollute real data.
--
-- Run this script in the Supabase SQL Editor for your project.

-- 1. Real Community Road Hazards (physical drives only)
CREATE TABLE IF NOT EXISTS public.road_hazards (
  id BIGSERIAL PRIMARY KEY,
  dedup_key TEXT NOT NULL UNIQUE,
  hazard_class TEXT NOT NULL CHECK (
    hazard_class IN (
      'pothole',
      'longitudinal_crack',
      'transverse_crack',
      'alligator_crack',
      'speed_breaker'
    )
  ),
  observation_lat DOUBLE PRECISION NOT NULL CHECK (observation_lat BETWEEN -90 AND 90),
  observation_lon DOUBLE PRECISION NOT NULL CHECK (observation_lon BETWEEN -180 AND 180),
  estimated_hazard_lat DOUBLE PRECISION NOT NULL CHECK (estimated_hazard_lat BETWEEN -90 AND 90),
  estimated_hazard_lon DOUBLE PRECISION NOT NULL CHECK (estimated_hazard_lon BETWEEN -180 AND 180),
  location_accuracy_m DOUBLE PRECISION NOT NULL DEFAULT 15.0 CHECK (location_accuracy_m >= 0),
  bearing_deg DOUBLE PRECISION,
  confidence DOUBLE PRECISION NOT NULL CHECK (confidence BETWEEN 0 AND 1),
  severity INTEGER NOT NULL CHECK (severity BETWEEN 1 AND 25),
  repeat_count INTEGER NOT NULL DEFAULT 1 CHECK (repeat_count >= 1),
  report_count INTEGER NOT NULL DEFAULT 1 CHECK (report_count >= 1),
  sensor_corroborated BOOLEAN NOT NULL DEFAULT FALSE,
  source TEXT NOT NULL DEFAULT 'physical' CHECK (source = 'physical'),
  is_simulated BOOLEAN NOT NULL DEFAULT FALSE CHECK (is_simulated = FALSE),
  description TEXT,
  reporter_id TEXT,
  first_observed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_confirmed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_road_hazards_lat_lon
  ON public.road_hazards (estimated_hazard_lat, estimated_hazard_lon);
CREATE INDEX IF NOT EXISTS idx_road_hazards_last_confirmed
  ON public.road_hazards (last_confirmed_at DESC);
CREATE INDEX IF NOT EXISTS idx_road_hazards_class
  ON public.road_hazards (hazard_class);

-- 2. Isolated Shared Simulated Demo Hazards (explicit Demo Mode sharing only)
CREATE TABLE IF NOT EXISTS public.demo_shared_hazards (
  id BIGSERIAL PRIMARY KEY,
  dedup_key TEXT NOT NULL UNIQUE,
  hazard_class TEXT NOT NULL CHECK (
    hazard_class IN (
      'pothole',
      'longitudinal_crack',
      'transverse_crack',
      'alligator_crack',
      'speed_breaker'
    )
  ),
  observation_lat DOUBLE PRECISION NOT NULL CHECK (observation_lat BETWEEN -90 AND 90),
  observation_lon DOUBLE PRECISION NOT NULL CHECK (observation_lon BETWEEN -180 AND 180),
  estimated_hazard_lat DOUBLE PRECISION NOT NULL CHECK (estimated_hazard_lat BETWEEN -90 AND 90),
  estimated_hazard_lon DOUBLE PRECISION NOT NULL CHECK (estimated_hazard_lon BETWEEN -180 AND 180),
  location_accuracy_m DOUBLE PRECISION NOT NULL DEFAULT 1.0 CHECK (location_accuracy_m >= 0),
  bearing_deg DOUBLE PRECISION,
  confidence DOUBLE PRECISION NOT NULL CHECK (confidence BETWEEN 0 AND 1),
  severity INTEGER NOT NULL CHECK (severity BETWEEN 1 AND 25),
  repeat_count INTEGER NOT NULL DEFAULT 1 CHECK (repeat_count >= 1),
  report_count INTEGER NOT NULL DEFAULT 1 CHECK (report_count >= 1),
  sensor_corroborated BOOLEAN NOT NULL DEFAULT FALSE,
  source TEXT NOT NULL DEFAULT 'demo_shared' CHECK (source = 'demo_shared'),
  is_simulated BOOLEAN NOT NULL DEFAULT TRUE CHECK (is_simulated = TRUE),
  description TEXT,
  reporter_id TEXT,
  first_observed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_confirmed_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_demo_shared_hazards_lat_lon
  ON public.demo_shared_hazards (estimated_hazard_lat, estimated_hazard_lon);
CREATE INDEX IF NOT EXISTS idx_demo_shared_hazards_last_confirmed
  ON public.demo_shared_hazards (last_confirmed_at DESC);

-- 3. Row Level Security (Prototype anonymous read/upsert policies)
-- For production deployments, require Supabase Auth (`auth.uid()`), server-side
-- rate limiting, and moderation before marking any hazard as verified.
ALTER TABLE public.road_hazards ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.demo_shared_hazards ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Allow anonymous read road_hazards" ON public.road_hazards;
CREATE POLICY "Allow anonymous read road_hazards"
  ON public.road_hazards FOR SELECT
  TO anon, authenticated
  USING (is_simulated = FALSE);

DROP POLICY IF EXISTS "Allow anonymous insert physical road_hazards" ON public.road_hazards;
CREATE POLICY "Allow anonymous insert physical road_hazards"
  ON public.road_hazards FOR INSERT
  TO anon, authenticated
  WITH CHECK (source = 'physical' AND is_simulated = FALSE);

DROP POLICY IF EXISTS "Allow anonymous update physical road_hazards" ON public.road_hazards;
CREATE POLICY "Allow anonymous update physical road_hazards"
  ON public.road_hazards FOR UPDATE
  TO anon, authenticated
  USING (source = 'physical' AND is_simulated = FALSE)
  WITH CHECK (source = 'physical' AND is_simulated = FALSE);

DROP POLICY IF EXISTS "Allow anonymous read demo_shared_hazards" ON public.demo_shared_hazards;
CREATE POLICY "Allow anonymous read demo_shared_hazards"
  ON public.demo_shared_hazards FOR SELECT
  TO anon, authenticated
  USING (is_simulated = TRUE);

DROP POLICY IF EXISTS "Allow anonymous insert demo_shared_hazards" ON public.demo_shared_hazards;
CREATE POLICY "Allow anonymous insert demo_shared_hazards"
  ON public.demo_shared_hazards FOR INSERT
  TO anon, authenticated
  WITH CHECK (source = 'demo_shared' AND is_simulated = TRUE);

DROP POLICY IF EXISTS "Allow anonymous update demo_shared_hazards" ON public.demo_shared_hazards;
CREATE POLICY "Allow anonymous update demo_shared_hazards"
  ON public.demo_shared_hazards FOR UPDATE
  TO anon, authenticated
  USING (source = 'demo_shared' AND is_simulated = TRUE)
  WITH CHECK (source = 'demo_shared' AND is_simulated = TRUE);

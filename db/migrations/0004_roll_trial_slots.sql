-- Custom migration (no schema change): keeps the "next 14 days" of trial slots filled.
--
-- The seed (db/seed-data.ts, generateSlots) builds slots for the 14 days after the day it runs,
-- and it ran once. Two weeks later every slot was in the past and the agent had nothing to offer.
-- roll_trial_slots() repeats the weekly pattern of the last two weeks of slots (program, New York
-- weekday and time, coach, capacity) for the days ahead, with the same ids the seed would write
-- (<program>-<yyyy-mm-dd>-<hhmm>), so a later `pnpm db:seed` and this function never collide.
-- A new session in SLOT_PLAN needs one `pnpm db:seed`; after that the function carries it forward.
--
-- Every statement can run again: this file is applied by drizzle and may also be applied by hand.
-- The function is created in the schema the migration runs in (public, or test).
DO $do$
BEGIN
  EXECUTE format($f$
    CREATE OR REPLACE FUNCTION %1$I.roll_trial_slots(days_ahead integer DEFAULT 14)
    RETURNS integer
    LANGUAGE sql
    SET search_path = %1$I, pg_temp
    AS $fn$
      WITH recent AS (
        SELECT program_id, starts_at, coach, capacity,
               extract(dow FROM (starts_at AT TIME ZONE 'America/New_York'))::int AS dow,
               (starts_at AT TIME ZONE 'America/New_York')::time AS local_time
        FROM trial_slots
        WHERE starts_at > (SELECT max(starts_at) FROM trial_slots) - interval '14 days'
      ), pattern AS (
        SELECT DISTINCT ON (program_id, dow, local_time) program_id, dow, local_time, coach, capacity
        FROM recent
        ORDER BY program_id, dow, local_time, starts_at DESC
      ), day AS (
        SELECT ((now() AT TIME ZONE 'America/New_York')::date + d) AS on_date
        FROM generate_series(1, days_ahead) AS d
      ), ins AS (
        INSERT INTO trial_slots (id, program_id, starts_at, coach, capacity)
        SELECT p.program_id || '-' || to_char(day.on_date, 'YYYY-MM-DD') || '-' || to_char(p.local_time, 'HH24MI'),
               p.program_id,
               (day.on_date + p.local_time) AT TIME ZONE 'America/New_York',
               p.coach,
               p.capacity
        FROM pattern p
        JOIN day ON extract(dow FROM day.on_date)::int = p.dow
        ON CONFLICT (id) DO NOTHING
        RETURNING 1
      )
      SELECT count(*)::int FROM ins
    $fn$
  $f$, current_schema());
END
$do$;
--> statement-breakpoint
-- Not an API: Supabase would expose a public function to the anon role as an RPC.
DO $do$
DECLARE
  r text;
BEGIN
  EXECUTE format('REVOKE ALL ON FUNCTION %I.roll_trial_slots(integer) FROM PUBLIC', current_schema());
  FOREACH r IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN
      EXECUTE format('REVOKE ALL ON FUNCTION %I.roll_trial_slots(integer) FROM %I', current_schema(), r);
    END IF;
  END LOOP;
END
$do$;
--> statement-breakpoint
-- Daily job, only for the public schema and only where pg_cron exists (Supabase has it; a plain
-- local Postgres may not, and the test schema must not get a job). 09:15 UTC is early morning in
-- New York. cron.schedule with a job name replaces a job of the same name.
DO $do$
BEGIN
  IF current_schema() = 'public' AND EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
    PERFORM cron.schedule('roll-trial-slots', '15 9 * * *', 'SELECT public.roll_trial_slots()');
  END IF;
END
$do$;

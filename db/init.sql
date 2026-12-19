CREATE TABLE targets (
  id SERIAL PRIMARY KEY,
  name TEXT NOT NULL,
  health_url TEXT NOT NULL,
  enabled BOOLEAN NOT NULL DEFAULT true
);

CREATE TABLE checks (
  id BIGSERIAL PRIMARY KEY,
  target_id INT NOT NULL REFERENCES targets(id) ON DELETE CASCADE,
  checked_at TIMESTAMPTZ NOT NULL,
  ok BOOLEAN NOT NULL,
  http_status INT,
  latency_ms INT,
  error TEXT
);

CREATE INDEX ON checks (target_id, checked_at);

CREATE TABLE settings (
  key TEXT PRIMARY KEY,
  value JSONB NOT NULL
);

CREATE TABLE IF NOT EXISTS poller_lease (
  id INT PRIMARY KEY CHECK (id = 1),
  holder_id TEXT NOT NULL,
  acquired_at TIMESTAMPTZ NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL
);

CREATE TABLE IF NOT EXISTS daily_stats (
  target_id INT NOT NULL REFERENCES targets(id) ON DELETE CASCADE,
  day_ist DATE NOT NULL,
  total INT NOT NULL DEFAULT 0,
  failed INT NOT NULL DEFAULT 0,
  PRIMARY KEY (target_id, day_ist)
);

CREATE INDEX IF NOT EXISTS idx_daily_stats_day ON daily_stats (day_ist);

CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE OR REPLACE FUNCTION rollup_daily_stats(p_keep_days INT DEFAULT 1)
RETURNS TABLE(targets_processed BIGINT, checks_archived BIGINT)
LANGUAGE plpgsql
AS $$
DECLARE
  v_cutoff TIMESTAMPTZ;
  v_target_id INT;
  v_target_archived BIGINT;
  v_targets BIGINT := 0;
  v_total_archived BIGINT := 0;
BEGIN
  v_cutoff := (
    ((now() AT TIME ZONE 'Asia/Kolkata')::date - make_interval(days => GREATEST(0, p_keep_days)))
    AT TIME ZONE 'Asia/Kolkata'
  );

  FOR v_target_id IN
    SELECT id FROM targets ORDER BY id ASC
  LOOP
    WITH purged AS (
      DELETE FROM checks
      WHERE target_id = v_target_id
        AND checked_at < v_cutoff
      RETURNING
        target_id,
        (checked_at AT TIME ZONE 'Asia/Kolkata')::date AS day_ist,
        ok
    ),
    aggregated AS (
      SELECT
        target_id,
        day_ist,
        count(*)::int AS total,
        count(*) FILTER (WHERE NOT ok)::int AS failed
      FROM purged
      GROUP BY target_id, day_ist
    ),
    upserted AS (
      INSERT INTO daily_stats (target_id, day_ist, total, failed)
      SELECT target_id, day_ist, total, failed
      FROM aggregated
      ON CONFLICT (target_id, day_ist) DO UPDATE
        SET total  = daily_stats.total + EXCLUDED.total,
            failed = daily_stats.failed + EXCLUDED.failed
      RETURNING 1
    )
    SELECT COALESCE(
      (SELECT sum(a.total)::bigint FROM aggregated a WHERE EXISTS (SELECT 1 FROM upserted)),
      0
    )
    INTO v_target_archived;

    v_targets := v_targets + 1;
    v_total_archived := v_total_archived + v_target_archived;
  END LOOP;

  RETURN QUERY SELECT v_targets, v_total_archived;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'nightly-daily-stats-rollup') THEN
    PERFORM cron.schedule(
      'nightly-daily-stats-rollup',
      '0 0 * * *',
      $cron$SELECT * FROM rollup_daily_stats(1);$cron$
    );
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION notify_status_invalidated()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
  IF TG_TABLE_NAME = 'settings' THEN
    IF COALESCE(NEW.key, OLD.key) = 'last_cycle_at' THEN
      RETURN NULL;
    END IF;
  END IF;
  PERFORM pg_notify('status_invalidated', TG_TABLE_NAME);
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_targets_status_invalidated ON targets;
CREATE TRIGGER trg_targets_status_invalidated
  AFTER INSERT OR UPDATE OR DELETE ON targets
  FOR EACH STATEMENT
  EXECUTE FUNCTION notify_status_invalidated();

DROP TRIGGER IF EXISTS trg_settings_status_invalidated ON settings;
CREATE TRIGGER trg_settings_status_invalidated
  AFTER INSERT OR UPDATE OR DELETE ON settings
  FOR EACH ROW
  EXECUTE FUNCTION notify_status_invalidated();

INSERT INTO targets (name, health_url) VALUES
  ('server1', 'http://server1:3000/health'),
  ('server2', 'http://server2:3000/health'),
  ('server3', 'http://server3:3000/health');

INSERT INTO settings (key, value) VALUES
  ('interval_seconds', '60'::jsonb),
  ('timeout_ms', '5000'::jsonb),
  ('retention_days', '90'::jsonb),
  ('failure_threshold', '1'::jsonb);

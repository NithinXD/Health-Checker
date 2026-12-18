import { pathToFileURL } from 'node:url';
import pg from 'pg';

const { Pool } = pg;

const DEFAULT_INTERVAL_SECONDS = 60;
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_RETENTION_DAYS = 90;
const RETENTION_INTERVAL_MS = 24 * 60 * 60 * 1000;

let pool = null;
let lastRetentionAt = 0;

function getPool() {
  if (!pool) {
    if (!process.env.DATABASE_URL) {
      throw new Error('DATABASE_URL environment variable is required');
    }
    pool = new Pool({
      connectionString: process.env.DATABASE_URL,
      max: 5,
    });
  }
  return pool;
}

function extractErrorName(err) {
  if (!err) return 'Error';
  const cause = err.cause;
  if (cause && typeof cause === 'object') {
    if (cause.code) return String(cause.code);
    if (Array.isArray(cause.errors) && cause.errors[0]?.code) {
      return String(cause.errors[0].code);
    }
    if (cause.name && cause.name !== 'Error') return String(cause.name);
  }
  return err.name || 'Error';
}

export async function checkOne(target, timeoutMs) {
  const start = performance.now();
  try {
    const res = await fetch(target.health_url, {
      method: 'GET',
      signal: AbortSignal.timeout(timeoutMs),
    });
    await res.body?.cancel().catch(() => {});
    const latencyMs = Math.round(performance.now() - start);
    const ok = res.status === 200;
    return {
      targetId: target.id,
      ok,
      httpStatus: res.status,
      latencyMs,
      error: ok ? null : `HTTP ${res.status}`,
    };
  } catch (err) {
    const latencyMs = Math.round(performance.now() - start);
    return {
      targetId: target.id,
      ok: false,
      httpStatus: null,
      latencyMs,
      error: extractErrorName(err),
    };
  }
}

async function insertCheckResults(checkedAt, results) {
  if (results.length === 0) return;

  const values = [];
  const placeholders = results.map((r, idx) => {
    const base = idx * 6;
    values.push(r.targetId, checkedAt, r.ok, r.httpStatus, r.latencyMs, r.error);
    return `($${base + 1}, $${base + 2}, $${base + 3}, $${base + 4}, $${base + 5}, $${base + 6})`;
  });

  await getPool().query(
    `INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error)
     VALUES ${placeholders.join(', ')}`,
    values,
  );
}

function parsePositiveInt(val, fallback) {
  const n = Number(val);
  return Number.isInteger(n) && n >= 1 ? n : fallback;
}

async function loadSettings(db) {
  const { rows } = await db.query(
    "SELECT key, value FROM settings WHERE key IN ('interval_seconds', 'timeout_ms', 'retention_days')",
  );
  const map = new Map(rows.map((r) => [r.key, r.value]));
  return {
    intervalSeconds: parsePositiveInt(
      map.get('interval_seconds'),
      DEFAULT_INTERVAL_SECONDS,
    ),
    timeoutMs: parsePositiveInt(map.get('timeout_ms'), DEFAULT_TIMEOUT_MS),
    retentionDays: parsePositiveInt(
      map.get('retention_days'),
      DEFAULT_RETENTION_DAYS,
    ),
  };
}

async function runRetentionIfDue(db, retentionDays) {
  const now = Date.now();
  if (lastRetentionAt !== 0 && now - lastRetentionAt < RETENTION_INTERVAL_MS) {
    return;
  }
  const res = await db.query(
    "DELETE FROM checks WHERE checked_at < now() - ($1::int * INTERVAL '1 day')",
    [retentionDays],
  );
  lastRetentionAt = now;
  console.log(
    `[poller] retention cleanup deleted=${res.rowCount} retention_days=${retentionDays}`,
  );
}

async function upsertLastCycleAt(db) {
  const iso = new Date().toISOString();
  await db.query(
    `INSERT INTO settings (key, value)
     VALUES ('last_cycle_at', $1::jsonb)
     ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`,
    [JSON.stringify(iso)],
  );
  return iso;
}

export async function cycle() {
  const db = getPool();
  const { intervalSeconds, timeoutMs, retentionDays } = await loadSettings(db);
  await runRetentionIfDue(db, retentionDays);
  const checkedAt = new Date();
  const { rows: targets } = await db.query(
    'SELECT id, name, health_url FROM targets WHERE enabled = true ORDER BY id',
  );

  const results = await Promise.all(
    targets.map((target) => checkOne(target, timeoutMs)),
  );

  await insertCheckResults(checkedAt, results);
  const lastCycleAt = await upsertLastCycleAt(db);
  return { intervalSeconds, count: results.length, lastCycleAt };
}

let timer = null;
let stopping = false;

async function runLoop() {
  if (stopping) return;

  const startedAt = Date.now();
  let intervalSeconds = DEFAULT_INTERVAL_SECONDS;

  try {
    const result = await cycle();
    intervalSeconds = result.intervalSeconds;
    console.log(`[poller] cycle completed: targets=${result.count}`);
  } catch (err) {
    console.error('[poller] cycle error:', err);
  }

  if (stopping) return;

  const elapsedMs = Date.now() - startedAt;
  const delayMs = Math.max(1000, intervalSeconds * 1000 - elapsedMs);
  timer = setTimeout(runLoop, delayMs);
}

async function shutdown(signal) {
  if (stopping) return;
  stopping = true;
  console.log(`[poller] received ${signal}, shutting down`);
  if (timer) clearTimeout(timer);
  if (pool) await pool.end();
  process.exit(0);
}

const isMain =
  Boolean(process.argv[1]) &&
  import.meta.url === pathToFileURL(process.argv[1]).href;

if (isMain) {
  getPool();
  process.on('SIGINT', () => void shutdown('SIGINT'));
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  void runLoop();
}

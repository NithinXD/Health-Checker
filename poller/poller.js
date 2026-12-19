import { randomUUID } from 'node:crypto';
import os from 'node:os';
import { pathToFileURL } from 'node:url';
import pg from 'pg';

const { Pool } = pg;

const DEFAULT_INTERVAL_SECONDS = 60;
const DEFAULT_TIMEOUT_MS = 5000;
const DEFAULT_RETENTION_DAYS = 90;
const DEFAULT_LEASE_TTL_SECONDS = 15;
const DEFAULT_LEASE_RENEW_MS = 5000;
const DEFAULT_POLL_BATCH_SIZE = 50;
const DEFAULT_INSERT_CHUNK_SIZE = 1000;
const RETENTION_INTERVAL_MS = 24 * 60 * 60 * 1000;

const LEASE_SCHEMA_SQL = `
CREATE TABLE IF NOT EXISTS poller_lease (
  id INT PRIMARY KEY CHECK (id = 1),
  holder_id TEXT NOT NULL,
  acquired_at TIMESTAMPTZ NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL
);`;

let pool = null;
let lastRetentionAt = 0;
const initializedLeaseDbs = new WeakSet();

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

async function insertCheckResults(checkedAt, results, db = getPool()) {
  if (results.length === 0) return;

  for (let offset = 0; offset < results.length; offset += DEFAULT_INSERT_CHUNK_SIZE) {
    const chunk = results.slice(offset, offset + DEFAULT_INSERT_CHUNK_SIZE);
    const values = [];
    const placeholders = chunk.map((r, idx) => {
      const base = idx * 6;
      values.push(r.targetId, checkedAt, r.ok, r.httpStatus, r.latencyMs, r.error);
      return `($${base + 1}, $${base + 2}, $${base + 3}, $${base + 4}, $${base + 5}, $${base + 6})`;
    });

    await db.query(
      `INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error)
       VALUES ${placeholders.join(', ')}`,
      values,
    );
  }
}

function parsePositiveInt(val, fallback) {
  const n = Number(val);
  return Number.isInteger(n) && n >= 1 ? n : fallback;
}

export function getPollBatchSize() {
  return parsePositiveInt(process.env.POLLER_BATCH_SIZE, DEFAULT_POLL_BATCH_SIZE);
}

export function getHolderId() {
  const configured = process.env.POLLER_ID?.trim();
  if (configured) return configured;
  return `${os.hostname()}-${randomUUID().slice(0, 8)}`;
}

export function getLeaseTtlSeconds() {
  return parsePositiveInt(
    process.env.POLLER_LEASE_TTL_SECONDS,
    DEFAULT_LEASE_TTL_SECONDS,
  );
}

export function getLeaseRenewMs(ttlSeconds = getLeaseTtlSeconds()) {
  if (process.env.POLLER_LEASE_RENEW_MS !== undefined) {
    return parsePositiveInt(
      process.env.POLLER_LEASE_RENEW_MS,
      DEFAULT_LEASE_RENEW_MS,
    );
  }
  return Math.min(
    DEFAULT_LEASE_RENEW_MS,
    Math.max(250, Math.floor((ttlSeconds * 1000) / 3)),
  );
}

export async function ensureLeaseTable(db = getPool()) {
  if (initializedLeaseDbs.has(db)) return;
  try {
    await db.query(LEASE_SCHEMA_SQL);
  } catch (err) {
    // Ignore concurrent CREATE TABLE IF NOT EXISTS race across pollers
    if (err?.code !== '23505' && err?.code !== '42P07') {
      throw err;
    }
  }
  initializedLeaseDbs.add(db);
}

export async function tryAcquireOrRenewLease(
  db = getPool(),
  holderId = getHolderId(),
  ttlSeconds = getLeaseTtlSeconds(),
) {
  await ensureLeaseTable(db);
  const { rows } = await db.query(
    `INSERT INTO poller_lease (id, holder_id, acquired_at, expires_at)
     VALUES (1, $1, now(), now() + ($2::double precision * INTERVAL '1 second'))
     ON CONFLICT (id) DO UPDATE
       SET holder_id = EXCLUDED.holder_id,
           acquired_at = CASE
             WHEN poller_lease.holder_id = EXCLUDED.holder_id THEN poller_lease.acquired_at
             ELSE EXCLUDED.acquired_at
           END,
           expires_at = EXCLUDED.expires_at
     WHERE poller_lease.holder_id = EXCLUDED.holder_id
        OR poller_lease.expires_at <= now()
     RETURNING holder_id, acquired_at, expires_at`,
    [holderId, ttlSeconds],
  );

  if (rows.length > 0) {
    return {
      acquired: true,
      holderId: rows[0].holder_id,
      acquiredAt: rows[0].acquired_at,
      expiresAt: rows[0].expires_at,
    };
  }

  const curRes = await db.query(
    'SELECT holder_id, acquired_at, expires_at FROM poller_lease WHERE id = 1',
  );
  const cur = curRes.rows[0];
  return {
    acquired: false,
    holderId: cur?.holder_id ?? null,
    acquiredAt: cur?.acquired_at ?? null,
    expiresAt: cur?.expires_at ?? null,
  };
}

export async function releaseLease(db = getPool(), holderId) {
  if (!holderId) return false;
  await ensureLeaseTable(db);
  const res = await db.query(
    'DELETE FROM poller_lease WHERE id = 1 AND holder_id = $1 RETURNING holder_id',
    [holderId],
  );
  return res.rowCount > 0;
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
  await db.query("SELECT pg_notify('cycle_completed', $1)", [iso]);
  return iso;
}

export async function cycle({
  holderId = null,
  ttlSeconds = getLeaseTtlSeconds(),
  db = getPool(),
  batchSize = getPollBatchSize(),
} = {}) {
  if (holderId) {
    const lease = await tryAcquireOrRenewLease(db, holderId, ttlSeconds);
    if (!lease.acquired) {
      return { lostLease: true, holderId: lease.holderId };
    }
  }

  const { intervalSeconds, timeoutMs, retentionDays } = await loadSettings(db);
  await runRetentionIfDue(db, retentionDays);
  const checkedAt = new Date();

  const results = [];
  let lastTargetId = 0;
  while (true) {
    if (stopping && holderId) {
      return { lostLease: true };
    }
    const { rows: batch } = await db.query(
      `SELECT id, name, health_url
       FROM targets
       WHERE enabled = true AND id > $1
       ORDER BY id ASC
       LIMIT $2`,
      [lastTargetId, batchSize],
    );
    if (batch.length === 0) break;
    lastTargetId = batch[batch.length - 1].id;

    const batchResults = await Promise.all(
      batch.map((target) => checkOne(target, timeoutMs)),
    );
    results.push(...batchResults);
  }

  if (stopping && holderId) {
    return { lostLease: true };
  }

  if (!holderId) {
    await insertCheckResults(checkedAt, results, db);
    const lastCycleAt = await upsertLastCycleAt(db);
    return {
      intervalSeconds,
      count: results.length,
      lastCycleAt,
      lostLease: false,
    };
  }

  const client = await db.connect();
  try {
    await client.query('BEGIN');
    const leaseRes = await client.query(
      `UPDATE poller_lease
       SET expires_at = now() + ($2::double precision * INTERVAL '1 second')
       WHERE id = 1 AND holder_id = $1
       RETURNING holder_id`,
      [holderId, ttlSeconds],
    );
    if (leaseRes.rowCount === 0) {
      await client.query('ROLLBACK');
      return { lostLease: true };
    }
    await insertCheckResults(checkedAt, results, client);
    const lastCycleAt = await upsertLastCycleAt(client);
    await client.query('COMMIT');
    return {
      intervalSeconds,
      count: results.length,
      lastCycleAt,
      lostLease: false,
    };
  } catch (err) {
    await client.query('ROLLBACK').catch(() => {});
    throw err;
  } finally {
    client.release();
  }
}

let cycleTimer = null;
let leaseTimer = null;
let isLeader = false;
let cycleRunning = false;
let stopping = false;
let lastLoggedStandbyHolder = null;
let activeHolderId = null;

function stepDownToStandby(reason) {
  if (isLeader) {
    console.log(
      `[poller] ${reason}; stepping down to standby (holder=${activeHolderId})`,
    );
  }
  isLeader = false;
  if (cycleTimer) {
    clearTimeout(cycleTimer);
    cycleTimer = null;
  }
}

function scheduleCycle(delayMs) {
  if (stopping || !isLeader) return;
  if (cycleTimer) clearTimeout(cycleTimer);
  cycleTimer = setTimeout(() => {
    void runCycleTick();
  }, delayMs);
}

function scheduleLeaseTick(delayMs) {
  if (stopping) return;
  if (leaseTimer) clearTimeout(leaseTimer);
  leaseTimer = setTimeout(() => {
    void runLeaseTick();
  }, delayMs);
}

async function runLeaseTick() {
  if (stopping) return;
  const ttlSeconds = getLeaseTtlSeconds();
  const renewMs = getLeaseRenewMs(ttlSeconds);

  try {
    const db = getPool();
    const lease = await tryAcquireOrRenewLease(db, activeHolderId, ttlSeconds);
    if (stopping) return;

    if (lease.acquired) {
      const becameLeader = !isLeader;
      isLeader = true;
      lastLoggedStandbyHolder = null;
      if (becameLeader) {
        console.log(
          `[poller] acquired lease: holder=${activeHolderId} expires_at=${lease.expiresAt.toISOString()}`,
        );
        scheduleCycle(0);
      }
    } else {
      if (isLeader) {
        stepDownToStandby(`lease now held by ${lease.holderId ?? 'unknown'}`);
      }
      if (lastLoggedStandbyHolder !== lease.holderId) {
        lastLoggedStandbyHolder = lease.holderId;
        console.log(
          `[poller] standby: holder=${activeHolderId} waiting on active_holder=${lease.holderId ?? 'unknown'}`,
        );
      }
    }
  } catch (err) {
    console.error('[poller] lease tick error:', err);
  } finally {
    if (!stopping) {
      scheduleLeaseTick(renewMs);
    }
  }
}

async function runCycleTick() {
  if (stopping || !isLeader || cycleRunning) return;
  cycleRunning = true;

  const startedAt = Date.now();
  let intervalSeconds = DEFAULT_INTERVAL_SECONDS;

  try {
    const result = await cycle({
      holderId: activeHolderId,
      ttlSeconds: getLeaseTtlSeconds(),
    });
    if (result.lostLease) {
      stepDownToStandby('lost lease before committing cycle');
      return;
    }
    intervalSeconds = result.intervalSeconds;
    console.log(
      `[poller] cycle completed: holder=${activeHolderId} targets=${result.count}`,
    );
  } catch (err) {
    console.error('[poller] cycle error:', err);
  } finally {
    cycleRunning = false;
  }

  if (stopping || !isLeader) return;

  const elapsedMs = Date.now() - startedAt;
  const delayMs = Math.max(1000, intervalSeconds * 1000 - elapsedMs);
  scheduleCycle(delayMs);
}

async function shutdown(signal) {
  if (stopping) return;
  stopping = true;
  console.log(`[poller] received ${signal}, shutting down (holder=${activeHolderId})`);
  if (leaseTimer) clearTimeout(leaseTimer);
  if (cycleTimer) clearTimeout(cycleTimer);
  if (isLeader && pool && activeHolderId) {
    await releaseLease(pool, activeHolderId).catch(() => {});
  }
  if (pool) await pool.end().catch(() => {});
  process.exit(0);
}

const isMain =
  Boolean(process.argv[1]) &&
  import.meta.url === pathToFileURL(process.argv[1]).href;

if (isMain) {
  activeHolderId = getHolderId();
  getPool();
  process.on('SIGINT', () => void shutdown('SIGINT'));
  process.on('SIGTERM', () => void shutdown('SIGTERM'));
  void runLeaseTick();
}

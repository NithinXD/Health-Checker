import { createHash, timingSafeEqual } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import Fastify from 'fastify';
import fastifyJwt from '@fastify/jwt';
import fastifyRateLimit from '@fastify/rate-limit';
import fastifyStatic from '@fastify/static';
import pg from 'pg';

const { Client, Pool } = pg;

if (!process.env.DATABASE_URL) {
  throw new Error('DATABASE_URL environment variable is required');
}
if (!process.env.JWT_SECRET) {
  throw new Error('JWT_SECRET environment variable is required');
}
if (!process.env.ADMIN_PASSWORD) {
  throw new Error('ADMIN_PASSWORD environment variable is required');
}

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
  max: 5,
});

await pool.query(`
  CREATE TABLE IF NOT EXISTS daily_stats (
    target_id INT NOT NULL REFERENCES targets(id) ON DELETE CASCADE,
    day_ist DATE NOT NULL,
    total INT NOT NULL DEFAULT 0,
    failed INT NOT NULL DEFAULT 0,
    PRIMARY KEY (target_id, day_ist)
  );
  CREATE INDEX IF NOT EXISTS idx_daily_stats_day ON daily_stats (day_ist);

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

  DO $$
  BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_targets_status_invalidated') THEN
      CREATE TRIGGER trg_targets_status_invalidated
        AFTER INSERT OR UPDATE OR DELETE ON targets
        FOR EACH STATEMENT
        EXECUTE FUNCTION notify_status_invalidated();
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_settings_status_invalidated') THEN
      CREATE TRIGGER trg_settings_status_invalidated
        AFTER INSERT OR UPDATE OR DELETE ON settings
        FOR EACH ROW
        EXECUTE FUNCTION notify_status_invalidated();
    END IF;
  END;
  $$;
`);

const DEFAULT_TRUST_PROXY = 'loopback, linklocal, uniquelocal';

function parseTrustProxy(raw) {
  if (raw === undefined || raw === null) return DEFAULT_TRUST_PROXY;
  const trimmed = String(raw).trim();
  if (!trimmed) return DEFAULT_TRUST_PROXY;
  const lower = trimmed.toLowerCase();
  if (lower === 'true' || lower === 'on') return true;
  if (lower === 'false' || lower === '0' || lower === 'off') return false;
  return trimmed;
}

const trustProxy = parseTrustProxy(process.env.TRUST_PROXY);
const app = Fastify({ logger: true, trustProxy });

await app.register(fastifyRateLimit, {
  max: 120,
  timeWindow: '1 minute',
});

await app.register(fastifyJwt, {
  secret: process.env.JWT_SECRET,
  sign: { expiresIn: '8h' },
});

await app.register(fastifyStatic, {
  root: fileURLToPath(new URL('./web', import.meta.url)),
  prefix: '/',
});

function sha256(value) {
  return createHash('sha256').update(value, 'utf8').digest();
}

function passwordsMatch(candidate, expected) {
  if (typeof candidate !== 'string' || candidate.length === 0) return false;
  return timingSafeEqual(sha256(candidate), sha256(expected));
}

async function adminOnly(req, reply) {
  try {
    await req.jwtVerify();
    if (req.user?.role !== 'admin') {
      return reply.code(401).send({ error: 'Unauthorized' });
    }
  } catch {
    return reply.code(401).send({ error: 'Unauthorized' });
  }
}

const DEFAULT_PAGE = 1;
const DEFAULT_PAGE_LIMIT = 50;
const MAX_PAGE_LIMIT = 200;

function parsePagination(query = {}) {
  const rawPage = Number.parseInt(String(query?.page ?? ''), 10);
  const rawLimit = Number.parseInt(String(query?.limit ?? ''), 10);
  const page = Number.isFinite(rawPage) && rawPage >= 1 ? rawPage : DEFAULT_PAGE;
  const limit =
    Number.isFinite(rawLimit) && rawLimit >= 1
      ? Math.min(MAX_PAGE_LIMIT, rawLimit)
      : DEFAULT_PAGE_LIMIT;
  const rawSearch = typeof query?.q === 'string' ? query.q.trim() : '';
  const searchPattern = rawSearch
    ? `%${rawSearch.replace(/[\\%_]/g, '\\$&')}%`
    : '';
  return {
    page,
    limit,
    offset: (page - 1) * limit,
    searchPattern,
  };
}

function buildPaginationMeta(page, limit, total) {
  return {
    page,
    limit,
    total,
    total_pages: Math.max(1, Math.ceil(total / limit)),
  };
}

const MAX_STATUS_CACHE_ENTRIES = 500;
const MAX_PREAMBLE_CACHE_ENTRIES = 500;
const LISTEN_RECONNECT_INITIAL_MS = 1000;
const LISTEN_RECONNECT_MAX_MS = 5000;

const statusCache = new Map();
const inFlightStatusQueries = new Map();
const preambleCache = new Map();
const inFlightPreambleQueries = new Map();
let statusCacheEpoch = 0;
let preambleEpoch = 0;
let latestNotifiedCycle = null;

let listenClient = null;
let listenReady = false;
let listenReconnectTimer = null;
let listenReconnectDelayMs = LISTEN_RECONNECT_INITIAL_MS;
let listenShuttingDown = false;

function invalidatePreambleCache() {
  preambleEpoch += 1;
  preambleCache.clear();
}

function invalidateStatusCache() {
  statusCacheEpoch += 1;
  statusCache.clear();
  invalidatePreambleCache();
}

function setLruEntry(map, key, value, maxEntries) {
  if (map.has(key)) {
    map.delete(key);
  } else if (map.size >= maxEntries) {
    const oldestKey = map.keys().next().value;
    if (oldestKey !== undefined) {
      map.delete(oldestKey);
    }
  }
  map.set(key, value);
}

function getLruEntry(map, key) {
  const entry = map.get(key);
  if (!entry) return null;
  map.delete(key);
  map.set(key, entry);
  return entry;
}

function getCachedStatusEntry(key) {
  return getLruEntry(statusCache, key);
}

function setCachedStatusEntry(key, entry) {
  setLruEntry(statusCache, key, entry, MAX_STATUS_CACHE_ENTRIES);
}

function handlePgNotification(msg) {
  if (msg.channel === 'cycle_completed') {
    const iso =
      typeof msg.payload === 'string' && msg.payload.length > 0
        ? msg.payload
        : null;
    if (iso) {
      latestNotifiedCycle = iso;
      preambleEpoch += 1;
      for (const entry of preambleCache.values()) {
        entry.pollerLastCycle = iso;
      }
    }
    return;
  }

  if (msg.channel === 'status_invalidated') {
    invalidateStatusCache();
  }
}

function scheduleListenReconnect() {
  if (listenShuttingDown || listenReconnectTimer) return;
  const delay = listenReconnectDelayMs;
  listenReconnectDelayMs = Math.min(LISTEN_RECONNECT_MAX_MS, listenReconnectDelayMs * 2);
  listenReconnectTimer = setTimeout(() => {
    listenReconnectTimer = null;
    void startPgListener();
  }, delay);
}

async function startPgListener() {
  if (listenShuttingDown) return;
  const client = new Client({ connectionString: process.env.DATABASE_URL });
  listenClient = client;

  client.on('notification', handlePgNotification);
  client.on('error', (err) => {
    app.log.warn({ err: err.message }, 'pg LISTEN client error');
    if (listenClient === client) {
      listenReady = false;
      listenClient = null;
      invalidateStatusCache();
      scheduleListenReconnect();
    }
  });
  client.on('end', () => {
    if (listenClient === client) {
      listenReady = false;
      listenClient = null;
      if (!listenShuttingDown) {
        invalidateStatusCache();
        scheduleListenReconnect();
      }
    }
  });

  try {
    await client.connect();
    await client.query('LISTEN cycle_completed; LISTEN status_invalidated;');
    if (listenShuttingDown || listenClient !== client) {
      await client.end().catch(() => {});
      return;
    }
    listenReady = true;
    listenReconnectDelayMs = LISTEN_RECONNECT_INITIAL_MS;
    latestNotifiedCycle = null;
    invalidateStatusCache();
    app.log.info('pg LISTEN subscribed to cycle_completed and status_invalidated');
  } catch (err) {
    app.log.warn({ err: err.message }, 'pg LISTEN connect failed, retrying');
    if (listenClient === client) {
      listenReady = false;
      listenClient = null;
    }
    await client.end().catch(() => {});
    scheduleListenReconnect();
  }
}

function setCacheHeaders(reply, status, cachedFor, lastCachedAt) {
  reply.header('X-Cache', status);
  if (cachedFor) {
    reply.header('X-Cached-For', cachedFor);
  }
  if (lastCachedAt) {
    reply.header('X-Last-Cached', lastCachedAt);
  }
}

async function resolveCachedStatus({
  reply,
  cacheKey,
  pollerLastCycle,
  targetsSig,
  settingVal,
  loader,
}) {
  const cached = getCachedStatusEntry(cacheKey);
  if (
    pollerLastCycle &&
    cached &&
    cached.cachedFor === pollerLastCycle &&
    cached.targetsSig === targetsSig &&
    cached.settingVal === settingVal
  ) {
    setCacheHeaders(reply, 'HIT', cached.cachedFor, cached.lastCachedAt);
    return cached.payload;
  }

  const epochAtStart = statusCacheEpoch;
  const flightKey = `${cacheKey}|${pollerLastCycle ?? ''}|${targetsSig}|${settingVal}|${epochAtStart}`;
  const existingFlight = inFlightStatusQueries.get(flightKey);
  if (existingFlight) {
    const result = await existingFlight;
    setCacheHeaders(reply, 'COALESCE', result.cachedFor, result.lastCachedAt);
    return result.payload;
  }

  const flightPromise = (async () => {
    const payload = await loader();
    const lastCachedAt = new Date().toISOString();
    if (pollerLastCycle && epochAtStart === statusCacheEpoch) {
      setCachedStatusEntry(cacheKey, {
        cachedFor: pollerLastCycle,
        lastCachedAt,
        targetsSig,
        settingVal,
        payload,
      });
    }
    return {
      payload,
      cachedFor: pollerLastCycle,
      lastCachedAt,
    };
  })().finally(() => {
    if (inFlightStatusQueries.get(flightKey) === flightPromise) {
      inFlightStatusQueries.delete(flightKey);
    }
  });

  inFlightStatusQueries.set(flightKey, flightPromise);
  const result = await flightPromise;
  setCacheHeaders(reply, 'MISS', result.cachedFor, result.lastCachedAt);
  return result.payload;
}

async function queryStatusPreambleFromDb(searchPattern) {
  const [settingsRes, sigRes] = await Promise.all([
    pool.query(
      "SELECT key, value FROM settings WHERE key IN ('last_cycle_at', 'failure_threshold', 'interval_seconds')",
    ),
    pool.query(
      `SELECT count(*)::int AS total, COALESCE(sum(id), 0)::bigint AS id_sum
       FROM targets
       WHERE enabled = true
         AND ($1::text = '' OR name ILIKE $1 ESCAPE '\\')`,
      [searchPattern],
    ),
  ]);

  const settingsMap = new Map(settingsRes.rows.map((r) => [r.key, r.value]));
  const rawLastCycle = settingsMap.get('last_cycle_at');
  const pollerLastCycle =
    typeof rawLastCycle === 'string' && rawLastCycle.length > 0
      ? rawLastCycle
      : null;

  const rawThreshold = Number(settingsMap.get('failure_threshold'));
  const failureThreshold =
    Number.isInteger(rawThreshold) && rawThreshold >= 1 ? rawThreshold : 1;

  const rawInterval = Number(settingsMap.get('interval_seconds'));
  const intervalSeconds =
    Number.isInteger(rawInterval) && rawInterval >= 1 ? rawInterval : 60;

  const totalTargets = sigRes.rows[0]?.total ?? 0;
  const targetIdSum = String(sigRes.rows[0]?.id_sum ?? 0);

  return {
    pollerLastCycle,
    failureThreshold,
    intervalSeconds,
    totalTargets,
    targetsSig: `${totalTargets}:${targetIdSum}`,
  };
}

async function loadStatusPreamble(searchPattern, reply) {
  if (listenReady) {
    const cached = getLruEntry(preambleCache, searchPattern);
    if (cached) {
      reply.header('X-Preamble-Source', 'memory');
      return cached;
    }
  }

  const epochAtStart = preambleEpoch;
  const flightKey = `${searchPattern}|${epochAtStart}`;
  const existing = inFlightPreambleQueries.get(flightKey);
  if (existing) {
    const result = await existing;
    reply.header('X-Preamble-Source', 'coalesce');
    return result;
  }

  const flightPromise = (async () => {
    const preamble = await queryStatusPreambleFromDb(searchPattern);
    if (listenReady && epochAtStart === preambleEpoch) {
      setLruEntry(preambleCache, searchPattern, preamble, MAX_PREAMBLE_CACHE_ENTRIES);
    } else if (
      listenReady &&
      latestNotifiedCycle &&
      (!preamble.pollerLastCycle || latestNotifiedCycle > preamble.pollerLastCycle)
    ) {
      preamble.pollerLastCycle = latestNotifiedCycle;
    }
    return preamble;
  })().finally(() => {
    if (inFlightPreambleQueries.get(flightKey) === flightPromise) {
      inFlightPreambleQueries.delete(flightKey);
    }
  });

  inFlightPreambleQueries.set(flightKey, flightPromise);
  const preamble = await flightPromise;
  reply.header('X-Preamble-Source', 'db');
  return preamble;
}

app.get('/health', async () => {
  return { status: 'ok' };
});

app.get('/api/status/current', async (req, reply) => {
  const { page, limit, offset, searchPattern } = parsePagination(req.query);
  const {
    pollerLastCycle,
    failureThreshold,
    totalTargets,
    targetsSig,
  } = await loadStatusPreamble(searchPattern, reply);

  return resolveCachedStatus({
    reply,
    cacheKey: `current:${page}:${limit}:${searchPattern}`,
    pollerLastCycle,
    targetsSig,
    settingVal: failureThreshold,
    loader: async () => {
      const targetsRes = await pool.query(
        `WITH paged_targets AS (
           SELECT id, name
           FROM targets
           WHERE enabled = true
             AND ($2::text = '' OR name ILIKE $2 ESCAPE '\\')
           ORDER BY id ASC
           LIMIT $3::int OFFSET $4::int
         )
         SELECT
           t.id,
           t.name,
           s.checked_at,
           s.latency_ms,
           s.recent_count,
           s.recent_all_failed
         FROM paged_targets t
         LEFT JOIN LATERAL (
           SELECT
             max(checked_at) AS checked_at,
             (array_agg(latency_ms ORDER BY checked_at DESC))[1] AS latency_ms,
             count(*)::int AS recent_count,
             bool_and(NOT ok) AS recent_all_failed
           FROM (
             SELECT ok, checked_at, latency_ms
             FROM checks
             WHERE target_id = t.id
             ORDER BY checked_at DESC
             LIMIT $1::int
           ) latest
         ) s ON true
         ORDER BY t.id ASC`,
        [failureThreshold, searchPattern, limit, offset],
      );

      const targets = targetsRes.rows.map((row) => {
        const count = row.recent_count ?? 0;
        let ok = null;
        if (count > 0) {
          const isDown = count >= failureThreshold && row.recent_all_failed === true;
          ok = !isDown;
        }
        return {
          id: row.id,
          name: row.name,
          ok,
          checked_at: row.checked_at ? row.checked_at.toISOString() : null,
          latency_ms: row.latency_ms ?? null,
        };
      });

      return {
        poller_last_cycle: pollerLastCycle,
        pagination: buildPaginationMeta(page, limit, totalTargets),
        targets,
      };
    },
  });
});

app.get('/api/status/daily', async (req, reply) => {
  const rawDays = req.query?.days;
  let days = 30;
  if (rawDays !== undefined && rawDays !== '') {
    const parsed = Number.parseInt(String(rawDays), 10);
    if (Number.isFinite(parsed)) {
      days = Math.min(365, Math.max(1, parsed));
    }
  }
  const { page, limit, offset, searchPattern } = parsePagination(req.query);
  const {
    pollerLastCycle,
    intervalSeconds,
    totalTargets,
    targetsSig,
  } = await loadStatusPreamble(searchPattern, reply);

  return resolveCachedStatus({
    reply,
    cacheKey: `daily:${days}:${page}:${limit}:${searchPattern}`,
    pollerLastCycle,
    targetsSig,
    settingVal: intervalSeconds,
    loader: async () => {
      const dailyRes = await pool.query(
        `WITH paged_targets AS (
           SELECT id, name
           FROM targets
           WHERE enabled = true
             AND ($2::text = '' OR name ILIKE $2 ESCAPE '\\')
           ORDER BY id ASC
           LIMIT $3::int OFFSET $4::int
         ),
         combined AS (
           SELECT ds.target_id, ds.day_ist AS day, ds.total, ds.failed
           FROM daily_stats ds
           JOIN paged_targets pt ON pt.id = ds.target_id
           WHERE ds.day_ist >= ((now() AT TIME ZONE 'Asia/Kolkata')::date - ($1::int - 1))

           UNION ALL

           SELECT
             c.target_id,
             (c.checked_at AT TIME ZONE 'Asia/Kolkata')::date AS day,
             count(*)::int AS total,
             count(*) FILTER (WHERE NOT c.ok)::int AS failed
           FROM checks c
           JOIN paged_targets pt ON pt.id = c.target_id
           WHERE c.checked_at >= (((now() AT TIME ZONE 'Asia/Kolkata')::date - ($1::int - 1) * INTERVAL '1 day') AT TIME ZONE 'Asia/Kolkata')
           GROUP BY c.target_id, (c.checked_at AT TIME ZONE 'Asia/Kolkata')::date
         )
         SELECT
           pt.name,
           to_char(a.day, 'YYYY-MM-DD') AS day,
           sum(a.failed)::int AS failed,
           sum(a.total)::int AS total
         FROM combined a
         JOIN paged_targets pt ON pt.id = a.target_id
         GROUP BY pt.id, pt.name, a.day
         ORDER BY pt.id ASC, day ASC`,
        [days, searchPattern, limit, offset],
      );

      return {
        days,
        interval_seconds: intervalSeconds,
        pagination: buildPaginationMeta(page, limit, totalTargets),
        rows: dailyRes.rows,
      };
    },
  });
});

const EDITABLE_SETTINGS_KEYS = [
  'interval_seconds',
  'timeout_ms',
  'retention_days',
  'failure_threshold',
];
const EDITABLE_SETTINGS_SET = new Set(EDITABLE_SETTINGS_KEYS);

async function loadEditableSettings() {
  const { rows } = await pool.query(
    'SELECT key, value FROM settings WHERE key = ANY($1::text[])',
    [EDITABLE_SETTINGS_KEYS],
  );
  const out = {};
  for (const row of rows) {
    out[row.key] = Number(row.value);
  }
  return out;
}

app.post(
  '/api/admin/login',
  {
    config: {
      rateLimit: {
        max: 5,
        timeWindow: '1 minute',
      },
    },
  },
  async (req, reply) => {
    const password = req.body?.password;
    if (!passwordsMatch(password, process.env.ADMIN_PASSWORD)) {
      return reply.code(401).send({ error: 'Invalid password' });
    }
    const token = app.jwt.sign({ role: 'admin' }, { expiresIn: '8h' });
    return { token };
  },
);

app.get('/api/admin/session', { preHandler: [adminOnly] }, async (req) => {
  return { ok: true, role: req.user.role };
});

app.get('/api/admin/settings', { preHandler: [adminOnly] }, async () => {
  return loadEditableSettings();
});

app.put('/api/admin/settings', { preHandler: [adminOnly] }, async (req, reply) => {
  const body = req.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be an object' });
  }

  const entries = Object.entries(body);
  if (entries.length === 0) {
    return reply.code(400).send({ error: 'At least one setting key is required' });
  }

  for (const [key, val] of entries) {
    if (!EDITABLE_SETTINGS_SET.has(key)) {
      return reply.code(400).send({ error: `Unknown setting key: ${key}` });
    }
    if (typeof val !== 'number' || !Number.isInteger(val) || val < 1) {
      return reply
        .code(400)
        .send({ error: `Setting ${key} must be an integer >= 1` });
    }
  }

  const keys = entries.map(([k]) => k);
  const values = entries.map(([, v]) => JSON.stringify(v));

  await pool.query(
    `INSERT INTO settings (key, value)
     SELECT k, v::jsonb FROM unnest($1::text[], $2::text[]) AS t(k, v)
     ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value`,
    [keys, values],
  );
  invalidateStatusCache();

  const settings = await loadEditableSettings();
  return { ok: true, ...settings };
});

function isValidHttpUrl(raw) {
  if (typeof raw !== 'string') return false;
  const trimmed = raw.trim();
  if (!trimmed) return false;
  try {
    const parsed = new URL(trimmed);
    return parsed.protocol === 'http:' || parsed.protocol === 'https:';
  } catch {
    return false;
  }
}

function parsePositiveId(raw) {
  const str = String(raw ?? '');
  if (!/^\d+$/.test(str)) return null;
  const id = Number.parseInt(str, 10);
  return Number.isSafeInteger(id) && id >= 1 ? id : null;
}

app.get('/api/admin/targets', { preHandler: [adminOnly] }, async (req) => {
  const { page, limit, offset, searchPattern } = parsePagination(req.query);
  const [countRes, listRes] = await Promise.all([
    pool.query(
      `SELECT count(*)::int AS total
       FROM targets
       WHERE ($1::text = '' OR name ILIKE $1 ESCAPE '\\')`,
      [searchPattern],
    ),
    pool.query(
      `SELECT id, name, health_url, enabled
       FROM targets
       WHERE ($1::text = '' OR name ILIKE $1 ESCAPE '\\')
       ORDER BY id ASC
       LIMIT $2::int OFFSET $3::int`,
      [searchPattern, limit, offset],
    ),
  ]);
  const total = countRes.rows[0]?.total ?? 0;
  return {
    pagination: buildPaginationMeta(page, limit, total),
    targets: listRes.rows,
  };
});

app.post('/api/admin/targets', { preHandler: [adminOnly] }, async (req, reply) => {
  const body = req.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be an object' });
  }

  const name = typeof body.name === 'string' ? body.name.trim() : '';
  const healthUrl =
    typeof body.health_url === 'string' ? body.health_url.trim() : '';
  const enabled = body.enabled === undefined ? true : body.enabled;

  if (!name) {
    return reply.code(400).send({ error: 'name is required' });
  }
  if (!isValidHttpUrl(healthUrl)) {
    return reply
      .code(400)
      .send({ error: 'health_url must be a valid http(s) URL' });
  }
  if (typeof enabled !== 'boolean') {
    return reply.code(400).send({ error: 'enabled must be a boolean' });
  }

  const { rows } = await pool.query(
    'INSERT INTO targets (name, health_url, enabled) VALUES ($1, $2, $3) RETURNING id, name, health_url, enabled',
    [name, healthUrl, enabled],
  );
  invalidateStatusCache();
  return reply.code(201).send(rows[0]);
});

app.put('/api/admin/targets/:id', { preHandler: [adminOnly] }, async (req, reply) => {
  const id = parsePositiveId(req.params.id);
  if (id === null) {
    return reply.code(400).send({ error: 'Invalid target id' });
  }

  const body = req.body;
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return reply.code(400).send({ error: 'Request body must be an object' });
  }

  let name = null;
  let healthUrl = null;
  let enabled = null;
  let hasField = false;

  if ('name' in body) {
    if (typeof body.name !== 'string' || !body.name.trim()) {
      return reply.code(400).send({ error: 'name must be a non-empty string' });
    }
    name = body.name.trim();
    hasField = true;
  }

  if ('health_url' in body) {
    if (!isValidHttpUrl(body.health_url)) {
      return reply
        .code(400)
        .send({ error: 'health_url must be a valid http(s) URL' });
    }
    healthUrl = body.health_url.trim();
    hasField = true;
  }

  if ('enabled' in body) {
    if (typeof body.enabled !== 'boolean') {
      return reply.code(400).send({ error: 'enabled must be a boolean' });
    }
    enabled = body.enabled;
    hasField = true;
  }

  if (!hasField) {
    return reply
      .code(400)
      .send({ error: 'At least one of name, health_url, or enabled is required' });
  }

  const { rows, rowCount } = await pool.query(
    `UPDATE targets
     SET name = COALESCE($1, name),
         health_url = COALESCE($2, health_url),
         enabled = COALESCE($3, enabled)
     WHERE id = $4
     RETURNING id, name, health_url, enabled`,
    [name, healthUrl, enabled, id],
  );

  if (rowCount === 0) {
    return reply.code(404).send({ error: 'Target not found' });
  }
  invalidateStatusCache();
  return rows[0];
});

app.delete('/api/admin/targets/:id', { preHandler: [adminOnly] }, async (req, reply) => {
  const id = parsePositiveId(req.params.id);
  if (id === null) {
    return reply.code(400).send({ error: 'Invalid target id' });
  }

  const { rowCount } = await pool.query(
    'DELETE FROM targets WHERE id = $1 RETURNING id',
    [id],
  );

  if (rowCount === 0) {
    return reply.code(404).send({ error: 'Target not found' });
  }
  invalidateStatusCache();
  return { ok: true, id };
});

async function shutdown(signal) {
  app.log.info({ signal }, 'shutting down');
  listenShuttingDown = true;
  listenReady = false;
  if (listenReconnectTimer) clearTimeout(listenReconnectTimer);
  if (listenClient) await listenClient.end().catch(() => {});
  await app.close();
  await pool.end();
  process.exit(0);
}

process.on('SIGINT', () => void shutdown('SIGINT'));
process.on('SIGTERM', () => void shutdown('SIGTERM'));

await startPgListener();
const port = Number(process.env.PORT || 3000);
await app.listen({ port, host: '0.0.0.0' });

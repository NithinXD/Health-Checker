import { createHash, timingSafeEqual } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import Fastify from 'fastify';
import fastifyJwt from '@fastify/jwt';
import fastifyRateLimit from '@fastify/rate-limit';
import fastifyStatic from '@fastify/static';
import pg from 'pg';

const { Pool } = pg;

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
`);

const app = Fastify({ logger: true });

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

app.get('/health', async () => {
  return { status: 'ok' };
});

app.get('/api/status/current', async (req) => {
  const { page, limit, offset, searchPattern } = parsePagination(req.query);

  const [settingsRes, countRes] = await Promise.all([
    pool.query(
      "SELECT key, value FROM settings WHERE key IN ('last_cycle_at', 'failure_threshold')",
    ),
    pool.query(
      `SELECT count(*)::int AS total
       FROM targets
       WHERE enabled = true
         AND ($1::text = '' OR name ILIKE $1 ESCAPE '\\')`,
      [searchPattern],
    ),
  ]);
  const settingsMap = new Map(settingsRes.rows.map((r) => [r.key, r.value]));
  const pollerLastCycle = settingsMap.get('last_cycle_at') ?? null;
  const rawThreshold = Number(settingsMap.get('failure_threshold'));
  const failureThreshold =
    Number.isInteger(rawThreshold) && rawThreshold >= 1 ? rawThreshold : 1;
  const totalTargets = countRes.rows[0]?.total ?? 0;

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
});

app.get('/api/status/daily', async (req) => {
  const rawDays = req.query?.days;
  let days = 30;
  if (rawDays !== undefined && rawDays !== '') {
    const parsed = Number.parseInt(String(rawDays), 10);
    if (Number.isFinite(parsed)) {
      days = Math.min(365, Math.max(1, parsed));
    }
  }
  const { page, limit, offset, searchPattern } = parsePagination(req.query);

  const [intervalRes, countRes, dailyRes] = await Promise.all([
    pool.query("SELECT value FROM settings WHERE key = 'interval_seconds'"),
    pool.query(
      `SELECT count(*)::int AS total
       FROM targets
       WHERE enabled = true
         AND ($1::text = '' OR name ILIKE $1 ESCAPE '\\')`,
      [searchPattern],
    ),
    pool.query(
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
    ),
  ]);

  const rawInterval = Number(intervalRes.rows[0]?.value);
  const intervalSeconds =
    Number.isInteger(rawInterval) && rawInterval >= 1 ? rawInterval : 60;
  const totalTargets = countRes.rows[0]?.total ?? 0;

  return {
    days,
    interval_seconds: intervalSeconds,
    pagination: buildPaginationMeta(page, limit, totalTargets),
    rows: dailyRes.rows,
  };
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
  return { ok: true, id };
});

async function shutdown(signal) {
  app.log.info({ signal }, 'shutting down');
  await app.close();
  await pool.end();
  process.exit(0);
}

process.on('SIGINT', () => void shutdown('SIGINT'));
process.on('SIGTERM', () => void shutdown('SIGTERM'));

const port = Number(process.env.PORT || 3000);
await app.listen({ port, host: '0.0.0.0' });

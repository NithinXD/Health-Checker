import { fileURLToPath } from 'node:url';
import Fastify from 'fastify';
import fastifyStatic from '@fastify/static';
import pg from 'pg';

const { Pool } = pg;

if (!process.env.DATABASE_URL) {
  throw new Error('DATABASE_URL environment variable is required');
}

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
  max: 5,
});

const app = Fastify({ logger: true });

await app.register(fastifyStatic, {
  root: fileURLToPath(new URL('./web', import.meta.url)),
  prefix: '/',
});

app.get('/health', async () => {
  return { status: 'ok' };
});

app.get('/api/status/current', async () => {
  const [heartbeatRes, targetsRes] = await Promise.all([
    pool.query("SELECT value FROM settings WHERE key = 'last_cycle_at'"),
    pool.query(
      `SELECT
         t.id,
         t.name,
         c.ok,
         c.checked_at,
         c.latency_ms
       FROM targets t
       LEFT JOIN LATERAL (
         SELECT ok, checked_at, latency_ms
         FROM checks
         WHERE target_id = t.id
         ORDER BY checked_at DESC
         LIMIT 1
       ) c ON true
       WHERE t.enabled = true
       ORDER BY t.id ASC`,
    ),
  ]);

  const pollerLastCycle = heartbeatRes.rows[0]?.value ?? null;
  const targets = targetsRes.rows.map((row) => ({
    id: row.id,
    name: row.name,
    ok: row.ok ?? null,
    checked_at: row.checked_at ? row.checked_at.toISOString() : null,
    latency_ms: row.latency_ms ?? null,
  }));

  return {
    poller_last_cycle: pollerLastCycle,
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

  const [intervalRes, dailyRes] = await Promise.all([
    pool.query("SELECT value FROM settings WHERE key = 'interval_seconds'"),
    pool.query(
      `SELECT
         t.name,
         to_char((c.checked_at AT TIME ZONE 'UTC')::date, 'YYYY-MM-DD') AS day,
         count(*) FILTER (WHERE NOT c.ok)::int AS failed,
         count(*)::int AS total
       FROM checks c
       JOIN targets t ON t.id = c.target_id
       WHERE t.enabled = true
         AND c.checked_at >= (((now() AT TIME ZONE 'UTC')::date - ($1::int - 1) * INTERVAL '1 day') AT TIME ZONE 'UTC')
       GROUP BY t.id, t.name, (c.checked_at AT TIME ZONE 'UTC')::date
       ORDER BY t.id ASC, day ASC`,
      [days],
    ),
  ]);

  const rawInterval = Number(intervalRes.rows[0]?.value);
  const intervalSeconds =
    Number.isInteger(rawInterval) && rawInterval >= 1 ? rawInterval : 60;

  return {
    days,
    interval_seconds: intervalSeconds,
    rows: dailyRes.rows,
  };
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

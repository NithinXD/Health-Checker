import Fastify from 'fastify';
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

app.get('/health', async () => {
  return { status: 'ok' };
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

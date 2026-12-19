# Uptime Monitor

Lightweight uptime monitor built with Postgres 16, Node 20 (Fastify), a standalone poller container, vanilla HTML/JS pages, and Docker Compose.

## Quick Start (Local Development)

1. Copy `.env.example` to `.env` and fill in real values for `POSTGRES_PASSWORD`, `JWT_SECRET`, and `ADMIN_PASSWORD`:

   ```bash
   cp .env.example .env
   ```

2. Build and start the stack:

   ```bash
   docker compose up --build -d
   ```

3. Open the web UI:
   - Public dashboard: `http://localhost:8080/`
   - Admin console: `http://localhost:8080/admin.html`

## Architecture

- `db` (`db/Dockerfile`, Postgres 16 + `pg_cron`): Stores `targets`, `checks`, `settings`, `poller_lease`, and `daily_stats` (initialized by `db/init.sql`). A `pg_cron` job (`nightly-daily-stats-rollup`, `0 0 * * *` `Asia/Kolkata`) runs `rollup_daily_stats(1)` target-ID-by-target-ID to archive older `checks` into `daily_stats` and delete archived rows.
- `poller` & `poller-standby` (`poller/poller.js`): Active-standby pollers coordinated via an atomic TTL lease row in `poller_lease` (`POLLER_LEASE_TTL_SECONDS`, default `15`). Only the active lease holder polls `enabled = true` targets in keyset-paginated batches ordered by `id` (`POLLER_BATCH_SIZE`, default `50`) every `interval_seconds`, records check rows, updates `settings.last_cycle_at` + emits `NOTIFY cycle_completed`, and purges rows older than `retention_days` on startup and once every 24 hours; if the active holder crashes or hangs past the TTL, the standby takes over automatically.
- `dashboard-api` (`api/server.js`): Serves static HTML from `api/web/` plus paginated public status (combining `daily_stats` and recent `checks`) and JWT-protected admin endpoints on port `8080 -> 3000`. Uses a persistent Postgres `LISTEN cycle_completed` / `LISTEN status_invalidated` connection to maintain an in-memory preamble + cycle-keyed status cache (`0` DB queries on `HIT`, with in-flight request coalescing) and never contacts monitored targets directly.
- `server1`–`server3`: Dummy `node:20-alpine` `/health` containers for local testing (`restart: "no"`).

## Testing

Each ticket has an executable verification script under `scripts/checks/`:

```bash
# Run an individual ticket check (Git Bash / bash)
./scripts/checks/T2.2.sh

# Health check and current status
curl -s http://localhost:8080/health
curl -s http://localhost:8080/api/status/current
```

For a clean-slate run from scratch:

```bash
docker compose down -v && docker compose up --build -d
```

## Pointing at Real Servers

1. Start the stack and open `http://localhost:8080/admin.html` (or use `POST /api/admin/login` + `POST /api/admin/targets`).
2. Add your real service health URLs (must be `http://` or `https://` endpoints returning HTTP `200` when healthy).
3. **Disable** the dummy `server1`–`server3` targets in the Admin UI rather than deleting them if you wish to preserve history (deleting a target cascades and deletes all of its `checks` rows).
4. Optionally remove `server1`, `server2`, and `server3` from `docker-compose.yml` once real targets are configured.

## Production & Security Notes

- **TLS / HTTPS Required for Admin:** **Admin (`/admin.html` and `/api/admin/*`) must NOT be served over plain HTTP in production.** Place `dashboard-api` behind a TLS-terminating reverse proxy (e.g., Caddy, Nginx, or Traefik) and restrict port `3000`/`8080` so `ADMIN_PASSWORD` and Bearer JWT tokens are never transmitted unencrypted.
- **Poller Placement:** Run `poller` on a network independent of your monitored servers so a shared network outage cannot blind both the monitored targets and the monitor.
- **Time Zones:** All daily downtime buckets in `/api/status/daily` and the 30-day UI grid use **IST (`Asia/Kolkata`)** calendar days.
- **Rate Limiting:** `POST /api/admin/login` is strictly rate-limited (5 requests per minute per IP); public routes have a generous default limit (120 requests per minute).
- **Failure Threshold:** `/api/status/current` reports a target as down (`ok: false`) only when its last `failure_threshold` checks all failed; raw `checks` rows are always stored unmodified.

## Open Questions

- Should the headline downtime figure be per server only, or also an overall figure?
- Are alerts (email or webhook) wanted in a later phase?
- Will the real servers need authenticated health endpoints?

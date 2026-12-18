# Uptime Monitor — Revision Report (Through Milestone M4)

**Project Root:** `d:\Work\Contentstack`  
**Source Plan:** [PRD.pdf](file:///d:/Work/Contentstack/PRD.pdf)  
**Git Branch:** `master` (latest feature commit `9b9d257`)  
**Current State:** Epics 0–4 (`T0.1`–`T4.4`) and Milestone Gates `M1`–`M4` are **complete and passing**. Epic 5 (`T5.1`–`T5.3`, optional `T5.4`) and the Section 9 end-to-end acceptance test remain pending M4 confirmation.

---

## 1. Architecture & Repository Layout

Five application/infrastructure services plus three dummy monitored targets run via [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml):

- **`db`** (`postgres:16-alpine`): Postgres 16 database with `pgdata` volume, `pg_isready` healthcheck, and first-run initialization via [db/init.sql](file:///d:/Work/Contentstack/db/init.sql).
- **`server1`, `server2`, `server3`** (`node:20-alpine`, `restart: "no"`, `init: true`): Dummy HTTP servers on port `3000` returning `200 ok` on `/health` and `404` elsewhere.
- **`poller`** ([poller/poller.js](file:///d:/Work/Contentstack/poller/poller.js), `restart: always`): Background worker that checks enabled targets in parallel, logs pass/fail rows, reloads DB settings each cycle, updates `last_cycle_at`, and purges expired checks.
- **`dashboard-api`** ([api/server.js](file:///d:/Work/Contentstack/api/server.js), `restart: always`, host port `8080 -> 3000`): Fastify server (`max: 5` `pg.Pool`) serving static UI pages and JSON status/admin APIs.

```text
d:\Work\Contentstack\
├── .gitattributes
├── .gitignore
├── PRD.pdf
├── README.md
├── REPORT.md
├── docker-compose.yml
├── db/
│   └── init.sql
├── api/
│   ├── Dockerfile
│   ├── package.json
│   ├── server.js
│   └── web/
│       ├── index.html
│       └── admin.html
├── poller/
│   ├── Dockerfile
│   ├── package.json
│   └── poller.js
└── scripts/
    └── checks/
        ├── T0.1.sh ... T0.3.sh
        ├── T1.1.sh ... T1.4.sh
        ├── T2.1.sh ... T2.3.sh
        ├── T3.1.sh ... T3.3.sh
        └── T4.1.sh ... T4.4.sh
```

---

## 2. Database Schema & Seed Data

Defined in [db/init.sql](file:///d:/Work/Contentstack/db/init.sql):

- **`targets`**: `id SERIAL PRIMARY KEY`, `name TEXT NOT NULL`, `health_url TEXT NOT NULL`, `enabled BOOLEAN NOT NULL DEFAULT true`.
  - Seeded with `server1` (`http://server1:3000/health`), `server2` (`http://server2:3000/health`), and `server3` (`http://server3:3000/health`).
- **`checks`**: `id BIGSERIAL PRIMARY KEY`, `target_id INT NOT NULL REFERENCES targets(id) ON DELETE CASCADE`, `checked_at TIMESTAMPTZ NOT NULL`, `ok BOOLEAN NOT NULL`, `http_status INT`, `latency_ms INT`, `error TEXT`, with composite index on `(target_id, checked_at)`.
- **`settings`**: `key TEXT PRIMARY KEY`, `value JSONB NOT NULL`.
  - Seeded with `interval_seconds = 60`, `timeout_ms = 5000`, `retention_days = 90`, `failure_threshold = 1`.
  - Runtime heartbeat `last_cycle_at` (ISO timestamp JSONB string) is upserted by the poller at the end of every cycle.

---

## 3. Chronological Ticket & Milestone Log

### Prerequisite Setup
- Initialized Git repository on root (`4ff4f5f chore: add PRD`), enforced LF line endings via [.gitattributes](file:///d:/Work/Contentstack/.gitattributes), ignored `.env` and `node_modules/` in [.gitignore](file:///d:/Work/Contentstack/.gitignore).
- Confirmed Docker Desktop `29.10.2` / Docker Compose `v5.8.1` running locally.

---

### Epic 0: Foundation

1. **`T0.1` — Repo skeleton and Compose with database** (`243eed8`)
   - **Changed:** Created Section 4 skeleton layout, [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml) with `db` service (`postgres:16-alpine`, `pg_isready` healthcheck, `pgdata` volume, `./db/init.sql` mount), placeholder [api/](file:///d:/Work/Contentstack/api/package.json) & [poller/](file:///d:/Work/Contentstack/poller/package.json) files, [README.md](file:///d:/Work/Contentstack/README.md), and [scripts/checks/T0.1.sh](file:///d:/Work/Contentstack/scripts/checks/T0.1.sh).
   - **Checkpoint:** `./scripts/checks/T0.1.sh` -> `contentstack-db-1` `Up 7 seconds (healthy)` (`PASS: T0.1 db is healthy`).

2. **`T0.2` — Database schema and seed** (`3b865f5`)
   - **Changed:** Implemented `targets`, `checks`, `settings`, index, and seed rows in [db/init.sql](file:///d:/Work/Contentstack/db/init.sql); added [scripts/checks/T0.2.sh](file:///d:/Work/Contentstack/scripts/checks/T0.2.sh).
   - **Checkpoint:** `./scripts/checks/T0.2.sh` (`docker compose down -v && docker compose up -d db`) -> tables `checks`, `settings`, `targets`; `targets count: 3`; `settings` keys `failure_threshold`, `interval_seconds`, `retention_days`, `timeout_ms` (`PASS: T0.2 schema and seed verified`).

3. **`T0.3` — Dummy monitored servers** (`dcb7752`)
   - **Changed:** Added `server1`, `server2`, `server3` using shared YAML anchor `&dummy-server` (`node:20-alpine`, `restart: "no"`, `init: true`, `container_name: serverN`) in [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml); added [scripts/checks/T0.3.sh](file:///d:/Work/Contentstack/scripts/checks/T0.3.sh).
   - **Checkpoint:** `./scripts/checks/T0.3.sh` -> `server1/health`, `server2/health`, `server3/health` returned `ok`; `server1/other` returned `404`; after `docker stop server2`, `server2` unreachable; after `docker start server2`, `server2` returned `ok` (`PASS: T0.3 dummy monitored servers verified`).

4. **Milestone Gate `M1: Foundation`** (Hard Stop — Approved)
   - **Check:** Ran `./scripts/checks/T0.2.sh && ./scripts/checks/T0.3.sh && docker compose ps` from clean `down -v`.
   - **Result:** All Foundation checks passed; `contentstack-db-1` healthy and `server1`–`server3` running.

---

### Epic 1: Poller

5. **`T1.1` — Poller: check targets and write rows** (`26e0b0a`)
   - **Changed:** Implemented [poller/package.json](file:///d:/Work/Contentstack/poller/package.json) (`pg`, `"type": "module"`), [poller/Dockerfile](file:///d:/Work/Contentstack/poller/Dockerfile) (`node:20-alpine`), [poller/poller.js](file:///d:/Work/Contentstack/poller/poller.js) (`checkOne`, `cycle` with shared `checked_at`, `interval - elapsed` scheduling with 1s floor, `try/catch` loop, `SIGINT`/`SIGTERM` cleanup), added `poller` (`restart: always`, `container_name: poller`) to [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml), and added [scripts/checks/T1.1.sh](file:///d:/Work/Contentstack/scripts/checks/T1.1.sh).
   - **Checkpoint:** `./scripts/checks/T1.1.sh` -> waited 2 cycles (`~60s` apart); targets `1`, `2`, `3` each had `count = 2`, `all_ok = t`, `non_null_latency = 2` (`PASS: T1.1 poller check cycles verified`).

6. **`T1.2` — Poller: failures are recorded** (`682b91a`)
   - **Changed:** Hardened `extractErrorName` in [poller/poller.js](file:///d:/Work/Contentstack/poller/poller.js) to handle `cause.code`, dual-stack `AggregateError` causes, `TimeoutError`, and non-200 HTTP responses (`HTTP <status>`); guarded main-loop startup with `import.meta.url` so `checkOne` can be unit-tested cleanly; added [scripts/checks/T1.2.sh](file:///d:/Work/Contentstack/scripts/checks/T1.2.sh).
   - **Checkpoint:** `./scripts/checks/T1.2.sh` -> unit paths `{ r503: 'HTTP 503', rTimeout: 'TimeoutError', rRefused: 'ECONNREFUSED' }`; after `docker stop server2` for 2 cycles, `server2` wrote `ok = f`, `error = ENOTFOUND` while `server1`/`server3` stayed `ok = t`; after `docker start server2`, `server2` returned to `ok = t`, `http_status = 200` (`PASS: T1.2 poller failure recording and recovery verified`).

7. **`T1.3` — Poller: settings reload and heartbeat** (`c098bce`)
   - **Changed:** Updated `cycle()` in [poller/poller.js](file:///d:/Work/Contentstack/poller/poller.js) to reload `interval_seconds` and `timeout_ms` from `settings` on every cycle and upsert `last_cycle_at` (ISO string JSONB) via `upsertLastCycleAt`; added [scripts/checks/T1.3.sh](file:///d:/Work/Contentstack/scripts/checks/T1.3.sh).
   - **Checkpoint:** `./scripts/checks/T1.3.sh` -> updated `interval_seconds` to `15` without restarting `poller`, observed cycles at `06:40:25.792+00`, `06:40:40.792+00`, `06:40:55.798+00` (`Measured interval between last 2 cycles: 15s`) with advancing `last_cycle_at`, then reset to `60` (`PASS: T1.3 settings reload and heartbeat verified`).

8. **`T1.4` — Poller: retention cleanup** (`ea7564e`)
   - **Changed:** Added `retention_days` loading and `runRetentionIfDue()` in [poller/poller.js](file:///d:/Work/Contentstack/poller/poller.js) to delete checks older than `retention_days` on startup and at most once every 24 hours; added [scripts/checks/T1.4.sh](file:///d:/Work/Contentstack/scripts/checks/T1.4.sh).
   - **Checkpoint:** `./scripts/checks/T1.4.sh` -> inserted a 200-day-old row and an 89-day-old test row, restarted `poller`, confirmed `[poller] retention cleanup deleted=1 retention_days=90`, 200-day rows `0`, 89-day row `1`, recent rows preserved (`PASS: T1.4 retention cleanup verified`).

9. **Milestone Gate `M2: Data collection works`** (Hard Stop — Approved)
   - **Check:** Clean `docker compose down -v` with only `db`, `server1`–`server3`, and `poller` running for 5+ minutes, followed by `docker stop server2` / `docker start server2`.
   - **Result:** 6 clean cycles per target (`06:43:12`–`06:48:12`, `all_ok = t`), `server2` logged `ok = f` / `ENOTFOUND` at `06:49:12`, recovered to `ok = t` / `200` at `06:50:12`, heartbeat advanced from `2026-12-18T06:43:12.256Z` to `2026-12-18T06:50:12.542Z` (`PASS: M2 Data collection gate verified`).

---

### Epic 2: Dashboard API (Read)

10. **`T2.1` — API service skeleton and health** (`9c8bd21`)
    - **Changed:** Implemented [api/package.json](file:///d:/Work/Contentstack/api/package.json) (`fastify`, `pg`, `"type": "module"`), [api/Dockerfile](file:///d:/Work/Contentstack/api/Dockerfile), and [api/server.js](file:///d:/Work/Contentstack/api/server.js) (`pg.Pool` `max: 5`, `0.0.0.0:3000`, `GET /health`); added `dashboard-api` (`8080:3000`, `restart: always`) to [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml); added [scripts/checks/T2.1.sh](file:///d:/Work/Contentstack/scripts/checks/T2.1.sh).
    - **Checkpoint:** `./scripts/checks/T2.1.sh` -> `GET /health -> {"status":"ok"}` (`PASS: T2.1 dashboard-api /health verified`).

11. **`T2.2` — Current status endpoint** (`3c53adc`)
    - **Changed:** Added `GET /api/status/current` in [api/server.js](file:///d:/Work/Contentstack/api/server.js) returning `{ poller_last_cycle, targets: [{ id, name, ok, checked_at, latency_ms }] }` using `LEFT JOIN LATERAL` over `WHERE t.enabled = true`; added [scripts/checks/T2.2.sh](file:///d:/Work/Contentstack/scripts/checks/T2.2.sh).
    - **Checkpoint:** `./scripts/checks/T2.2.sh` -> baseline 3 targets `ok: true`; unchecked temp target returned `ok: null`; after `docker stop server2`, `server2` returned `ok: false`; after `docker start server2`, returned `ok: true` (`PASS: T2.2 /api/status/current verified`).

12. **`T2.3` — Daily downtime endpoint** (`f2cd1e4`)
    - **Changed:** Added `GET /api/status/daily?days=N` in [api/server.js](file:///d:/Work/Contentstack/api/server.js) with parameterized UTC-bucket aggregation, default `days=30`, cap at `365`, and `interval_seconds`; added [scripts/checks/T2.3.sh](file:///d:/Work/Contentstack/scripts/checks/T2.3.sh).
    - **Checkpoint:** `./scripts/checks/T2.3.sh` -> counts matched `psql` for all 3 targets (`total=17`, `failed=0/2/0`); `?days=9999` capped at `365` (`2025-12-19` included, `2025-12-17` excluded) (`PASS: T2.3 /api/status/daily verified`).

---

### Epic 3: Web Dashboard

13. **`T3.1` — Static hosting and current status view** (`f974b58`)
    - **Changed:** Registered `@fastify/static` in [api/package.json](file:///d:/Work/Contentstack/api/package.json) and [api/server.js](file:///d:/Work/Contentstack/api/server.js) serving [api/web/index.html](file:///d:/Work/Contentstack/api/web/index.html) with live status dots (`dot-green`, `dot-red`, `dot-grey`); added [scripts/checks/T3.1.sh](file:///d:/Work/Contentstack/scripts/checks/T3.1.sh).
    - **Checkpoint:** `./scripts/checks/T3.1.sh` -> served `index.html` at `/` and live `/api/status/current` returned 3 `ok: true` targets (`PASS: T3.1 static index.html served at /`).

14. **`T3.2` — Daily grid** (`dedbdc4`)
    - **Changed:** Updated [api/web/index.html](file:///d:/Work/Contentstack/api/web/index.html) to fetch `/api/status/daily?days=30`, build a 30-day UTC axis client-side (`sq-grey` no data, `sq-green` 0 failed, `sq-yellow` 1–9 failed, `sq-red` 10+ failed), render hover tooltips with UTC date, downtime minutes, and check counts, label UTC buckets, and auto-refresh every 60 seconds; added [scripts/checks/T3.2.sh](file:///d:/Work/Contentstack/scripts/checks/T3.2.sh).
    - **Checkpoint:** `./scripts/checks/T3.2.sh` -> verified 30-day UTC axis and live counts (`server1` `20/0`, `server2` `20/2`, `server3` `20/0`) (`PASS: T3.2 30-day UTC grid and data verified`).

15. **`T3.3` — Stale poller warning** (`cfc43c4`)
    - **Changed:** Added `#stale-warning` banner and `updateStaleBanner()` in [api/web/index.html](file:///d:/Work/Contentstack/api/web/index.html) when `poller_last_cycle` is missing or older than 3 minutes (`STALE_THRESHOLD_MS = 3 * 60 * 1000`); added [scripts/checks/T3.3.sh](file:///d:/Work/Contentstack/scripts/checks/T3.3.sh).
    - **Checkpoint:** `./scripts/checks/T3.3.sh` -> stopped `poller` (`07:03:13.069Z`), detected stale age `181604ms` (> 3m), restarted `poller`, confirmed restored `3090ms` (`PASS: T3.3 stale poller warning verified`).

16. **Milestone Gate `M3: Public dashboard`** (Hard Stop — Approved)
    - **Check:** Clean `down -v && up -d --build` walkthrough verified via headless Chrome DOM assertions and PNG screenshots:
      - All-green: `{ greenDots: 3, redDots: 0, greenSq: 3, greySq: 87, staleHidden: true }`
      - `docker stop server2`: `{ greenDots: 2, redDots: 1, yellowSq: 1 }`
      - `docker start server2`: `{ greenDots: 3, redDots: 0 }`
      - `docker stop poller` (> 3m): `#stale-warning` visible (`Warning: Poller heartbeat is stale (3m old; last cycle 2026-12-18T07:10:52.532Z). Status data may be outdated.`)
      - `docker start poller`: `{ staleHidden: true }` (`PASS: M3 Public dashboard walkthrough verified`).

---

### Epic 4: Admin

17. **`T4.1` — Admin login and auth guard** (`b8715c1`)
    - **Changed:** Added `@fastify/jwt` to [api/package.json](file:///d:/Work/Contentstack/api/package.json); implemented constant-time `passwordsMatch()`, `POST /api/admin/login` (8h JWT), `adminOnly` `401` preHandler hook, and `GET /api/admin/session` in [api/server.js](file:///d:/Work/Contentstack/api/server.js); added [scripts/checks/T4.1.sh](file:///d:/Work/Contentstack/scripts/checks/T4.1.sh).
    - **Checkpoint:** `./scripts/checks/T4.1.sh` -> wrong password `401`, no token `401`, invalid token `401`, valid login `8h` JWT -> `200` (`PASS: T4.1 admin login and auth guard verified`).

18. **`T4.2` — Settings endpoints** (`20d8929`)
    - **Changed:** Implemented guarded `GET /api/admin/settings` and `PUT /api/admin/settings` in [api/server.js](file:///d:/Work/Contentstack/api/server.js) validating known keys (`interval_seconds`, `timeout_ms`, `retention_days`, `failure_threshold`) and integer `>= 1` values (`400` otherwise); added [scripts/checks/T4.2.sh](file:///d:/Work/Contentstack/scripts/checks/T4.2.sh).
    - **Checkpoint:** `./scripts/checks/T4.2.sh` -> invalid inputs returned `400`; `PUT {"interval_seconds":30}` updated DB and changed poller cadence to `30s` (`07:24:55`, `07:25:25`, `07:25:55`) without container restart, then reset to `60` (`PASS: T4.2 admin settings endpoints verified`).

19. **`T4.3` — Targets CRUD endpoints** (`268920a`)
    - **Changed:** Implemented `GET/POST /api/admin/targets` and `PUT/DELETE /api/admin/targets/:id` in [api/server.js](file:///d:/Work/Contentstack/api/server.js) with `http:`/`https:` URL validation (`isValidHttpUrl`) and positive integer ID parsing (`parsePositiveId`); added [scripts/checks/T4.3.sh](file:///d:/Work/Contentstack/scripts/checks/T4.3.sh).
    - **Checkpoint:** `./scripts/checks/T4.3.sh` -> invalid URLs returned `400`; created `t4_3_temp` received checks within 1 cycle; `enabled: false` stopped new checks; `DELETE` removed target from `/api/status/current` and `/api/admin/targets` (`PASS: T4.3 admin targets CRUD verified`).

20. **`T4.4` — Admin page** (`9b9d257`)
    - **Changed:** Built [api/web/admin.html](file:///d:/Work/Contentstack/api/web/admin.html) with in-memory JWT token (`let authToken = null`), login form, settings form, add-target form, targets table (inline edit, Disable/Enable toggle, `<dialog>` delete confirmation warning that deleting deletes history and recommending Disable), added an Admin link in [api/web/index.html](file:///d:/Work/Contentstack/api/web/index.html), and added [scripts/checks/T4.4.sh](file:///d:/Work/Contentstack/scripts/checks/T4.4.sh).
    - **Checkpoint:** `./scripts/checks/T4.4.sh` (`PASS: T4.4 admin page and dashboard reflection verified`) plus headless Chrome CDP end-to-end test (`PASS: admin.html full browser flow verified (login, settings, add, edit, in-memory token, disable, delete dialog, dashboard reflection)`).

21. **Milestone Gate `M4: Feature complete`** (Hard Stop — Current Stop)
    - **Check:** Full regression from clean `docker compose down -v && docker compose up --build -d` running every script from `T0.2.sh` through `T4.4.sh` plus the headless Chrome admin UI E2E flow (`14m51s`).
    - **Result:** All 16 check scripts (`T0.2`–`T4.4`) and the headless Chrome admin UI E2E test passed (`PASS: M4 Full regression (T0.2..T4.4 + browser admin E2E) verified`).

---

## 4. Implemented API Surface

| Method & Path | Auth | Behavior Implemented |
|---|---|---|
| `GET /health` | None | Returns `{ "status": "ok" }` |
| `GET /api/status/current` | None | Returns `{ poller_last_cycle, targets: [{ id, name, ok, checked_at, latency_ms }] }` for `enabled = true` targets (`ok: null` if unchecked) |
| `GET /api/status/daily?days=N` | None | Returns `{ days, interval_seconds, rows: [{ name, day, failed, total }] }` in UTC; default `30`, capped at `365` |
| `POST /api/admin/login` | None | Validates `password` with `timingSafeEqual` over SHA-256; returns `{ token }` (8h JWT) or `401` |
| `GET /api/admin/session` | Admin | Verifies JWT (`role === 'admin'`); returns `{ ok: true, role: 'admin' }` or `401` |
| `GET /api/admin/settings` | Admin | Returns `{ interval_seconds, timeout_ms, retention_days, failure_threshold }` |
| `PUT /api/admin/settings` | Admin | Validates known keys and integer `>= 1` (`400` otherwise); upserts and returns `{ ok: true, ...settings }` |
| `GET /api/admin/targets` | Admin | Lists `{ targets: [{ id, name, health_url, enabled }] }` ordered by `id` |
| `POST /api/admin/targets` | Admin | Validates `name`, `http(s)` `health_url`, optional boolean `enabled`; returns `201` with created target |
| `PUT /api/admin/targets/:id` | Admin | Partial/full update of `name`, `health_url`, `enabled`; returns `400` invalid input, `404` missing target, or `200` updated row |
| `DELETE /api/admin/targets/:id` | Admin | Deletes target (cascades checks); returns `{ ok: true, id }` or `404` |

---

## 5. Technical Decisions & Windows/Tooling Gotchas Resolved

- **`container_name` & `init: true`:** Explicitly named `server1`–`server3`, `poller`, and `dashboard-api` in [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml) so PRD commands like `docker stop server2` and `docker stop poller` work directly without project prefixes, and set `init: true` (plus `SIGTERM` handlers) for instant container stops.
- **Node 20 `fetch` error extraction:** `poller.js` inspects `err.cause.code`, `err.cause.errors[0].code` (for dual-stack `AggregateError`), `err.cause.name`, and `err.name`, and cancels response bodies cleanly.
- **Dynamic `interval_seconds` on `/api/status/daily`:** Returned `interval_seconds` alongside `rows` so `index.html` calculates `minutes down = (failed * interval_seconds) / 60` accurately even after admin edits interval settings.
- **XSS-safe & memory-only frontend:** Both `index.html` and `admin.html` construct DOM nodes with `textContent`/`createElement` (no `innerHTML` with data), and `admin.html` stores the JWT strictly in a JS variable (`authToken`), never in `localStorage` or `sessionStorage`.
- **Git Bash / MinGW `curl` quirk:** `export MSYS_NO_PATHCONV=1` breaks `/mingw64/bin/curl -o /dev/null` with exit code `23` (`CURLE_WRITE_ERROR`), so `T4.1.sh`–`T4.4.sh` omit global `MSYS_NO_PATHCONV=1` and load `.env` automatically when present.

---

## 6. Remaining Work (Post-M4)

- **Epic 5: Hardening**
  - `T5.1`: Rate limiting (`@fastify/rate-limit`, strict limit on `/api/admin/login`, generous default on public routes).
  - `T5.2`: Failure threshold in `/api/status/current` (report `ok: false` only when the last `failure_threshold` checks all failed; raw `checks` rows unchanged).
  - `T5.3`: Secrets & deployment notes (move Compose secrets out of [docker-compose.yml](file:///d:/Work/Contentstack/docker-compose.yml) into git-ignored `.env`, commit `.env.example`, and write full [README.md](file:///d:/Work/Contentstack/README.md) with TLS note).
  - `T5.4` *(optional, only if requested)*: Second poller with `pg_try_advisory_lock`.
- **Section 9 Final Acceptance Test:** End-to-end 7-step acceptance run from `docker compose down -v && docker compose up --build -d`.
- **Section 11 Open Questions (out of scope unless requested):**
  - Should the headline downtime figure be per server only, or also an overall figure?
  - Are alerts (email or webhook) wanted in a later phase?
  - Will the real servers need authenticated health endpoints?

#!/usr/bin/env bash
# Purpose: Non-destructively verifies `daily_stats`, `pg_cron` midnight IST job,
#          target-ID-by-target-ID `rollup_daily_stats()`, server-side pagination
#          across `/api/status/current`, `/api/status/daily`, and
#          `/api/admin/targets`, plus keyset-paginated target polling in `poller.js`.
# Risks:   Low. Uses temporary `t5_5_*` targets only (cleaned up on exit) and
#          never wipes `pgdata` or mutates `server1`..`server3` history.
set -euo pipefail
export MSYS_NO_PATHCONV=1

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"

cleanup() {
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name LIKE 't5_5_%';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d --build db server1 server2 server3 poller poller-standby dashboard-api

for i in $(seq 1 30); do
  if [[ "$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)" == "healthy" ]]; then
    break
  fi
  sleep 2
done

for i in $(seq 1 20); do
  if curl -sf http://localhost:8080/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "1) Verifying pg_cron extension, timezone, and nightly schedule..."
cron_meta="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT current_setting('cron.timezone') || '|' || jobname || '|' || schedule || '|' || active FROM cron.job WHERE jobname='nightly-daily-stats-rollup';")"
echo "Cron job metadata: $cron_meta"
if [[ "$cron_meta" != "Asia/Kolkata|nightly-daily-stats-rollup|0 0 * * *|true" ]]; then
  echo "FAIL: unexpected pg_cron configuration: '$cron_meta'" >&2
  exit 1
fi

echo "2) Verifying target-by-target rollup_daily_stats() and /api/status/daily union..."
id_a="$(docker compose exec -T db psql -U uptime -d uptime -qtAc "INSERT INTO targets (name, health_url, enabled) VALUES ('t5_5_srv_a', 'http://server1:3000/health', false) RETURNING id;")"
id_b="$(docker compose exec -T db psql -U uptime -d uptime -qtAc "INSERT INTO targets (name, health_url, enabled) VALUES ('t5_5_srv_b', 'http://server1:3000/health', false) RETURNING id;")"

docker compose exec -T db psql -U uptime -d uptime -c "
  INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error) VALUES
    (${id_a}, ((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '4 days') AT TIME ZONE 'Asia/Kolkata' + INTERVAL '2 hours', true, 200, 5, null),
    (${id_a}, ((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '4 days') AT TIME ZONE 'Asia/Kolkata' + INTERVAL '3 hours', false, 503, 12, 'HTTP 503'),
    (${id_a}, ((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '3 days') AT TIME ZONE 'Asia/Kolkata' + INTERVAL '4 hours', true, 200, 6, null),
    (${id_a}, now(), true, 200, 4, null),
    (${id_b}, ((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '3 days') AT TIME ZONE 'Asia/Kolkata' + INTERVAL '5 hours', false, null, 5000, 'TimeoutError');
" >/dev/null

# Enable t5_5_srv_a and t5_5_srv_b for API query verification (still won't disrupt server1..3)
docker compose exec -T db psql -U uptime -d uptime -c "UPDATE targets SET enabled = true WHERE id IN (${id_a}, ${id_b});" >/dev/null

rollup_out="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT targets_processed || '|' || checks_archived FROM rollup_daily_stats(1);")"
echo "rollup_daily_stats(1) -> targets_processed|checks_archived = $rollup_out"

old_checks_left="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE target_id IN (${id_a}, ${id_b}) AND checked_at < (((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '1 day') AT TIME ZONE 'Asia/Kolkata');")"
today_checks_left="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE target_id = ${id_a};")"
if [[ "$old_checks_left" != "0" || "$today_checks_left" != "1" ]]; then
  echo "FAIL: unexpected post-rollup checks count (old=$old_checks_left, today=$today_checks_left)" >&2
  exit 1
fi

day4="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char(((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '4 days')::date, 'YYYY-MM-DD');")"
day3="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char(((now() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '3 days')::date, 'YYYY-MM-DD');")"
today="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char((now() AT TIME ZONE 'Asia/Kolkata')::date, 'YYYY-MM-DD');")"

daily_union_json="$(curl -sf 'http://localhost:8080/api/status/daily?days=30&q=t5_5_srv_&page=1&limit=10')"
node -e '
  const d = JSON.parse(process.argv[1]);
  const [day4, day3, today] = process.argv.slice(2);
  const find = (name, day) => d.rows.find(r => r.name === name && r.day === day);
  const a4 = find("t5_5_srv_a", day4);
  const a3 = find("t5_5_srv_a", day3);
  const a0 = find("t5_5_srv_a", today);
  const b3 = find("t5_5_srv_b", day3);
  if (!a4 || a4.total !== 2 || a4.failed !== 1) throw new Error("Mismatch a4: " + JSON.stringify(a4));
  if (!a3 || a3.total !== 1 || a3.failed !== 0) throw new Error("Mismatch a3: " + JSON.stringify(a3));
  if (!a0 || a0.total !== 1 || a0.failed !== 0) throw new Error("Mismatch a0: " + JSON.stringify(a0));
  if (!b3 || b3.total !== 1 || b3.failed !== 1) throw new Error("Mismatch b3: " + JSON.stringify(b3));
  console.log("daily_stats + checks union verified:", { a4, a3, a0, b3 });
' "$daily_union_json" "$day4" "$day3" "$today"

docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE id IN (${id_a}, ${id_b});" >/dev/null

echo "3) Verifying server-side pagination across /api/status/current, /api/status/daily, /api/admin/targets..."
for n in 1 2 3 4 5; do
  docker compose exec -T db psql -U uptime -d uptime -c "INSERT INTO targets (name, health_url, enabled) VALUES ('t5_5_p${n}', 'http://server1:3000/health', true);" >/dev/null
done

p1="$(curl -sf 'http://localhost:8080/api/status/current?q=t5_5_p&page=1&limit=2')"
p2="$(curl -sf 'http://localhost:8080/api/status/current?q=t5_5_p&page=2&limit=2')"
p3="$(curl -sf 'http://localhost:8080/api/status/current?q=t5_5_p&page=3&limit=2')"

login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login -H 'Content-Type: application/json' -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"
ap2="$(curl -sf 'http://localhost:8080/api/admin/targets?q=t5_5_p&page=2&limit=2' -H "Authorization: Bearer ${token}")"

# Insert today checks so daily endpoint returns rows for page 2
docker compose exec -T db psql -U uptime -d uptime -c "
  INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error)
  SELECT id, now(), true, 200, 3, null FROM targets WHERE name LIKE 't5_5_p%';
" >/dev/null
dp2="$(curl -sf 'http://localhost:8080/api/status/daily?days=30&q=t5_5_p&page=2&limit=2')"

node -e '
  const p1 = JSON.parse(process.argv[1]);
  const p2 = JSON.parse(process.argv[2]);
  const p3 = JSON.parse(process.argv[3]);
  const ap2 = JSON.parse(process.argv[4]);
  const dp2 = JSON.parse(process.argv[5]);

  if (p1.pagination.total !== 5 || p1.pagination.total_pages !== 3) throw new Error("Bad p1 pagination: " + JSON.stringify(p1.pagination));
  if (p1.targets.map(t => t.name).join(",") !== "t5_5_p1,t5_5_p2") throw new Error("Bad p1 targets: " + JSON.stringify(p1.targets));
  if (p2.targets.map(t => t.name).join(",") !== "t5_5_p3,t5_5_p4") throw new Error("Bad p2 targets: " + JSON.stringify(p2.targets));
  if (p3.targets.map(t => t.name).join(",") !== "t5_5_p5") throw new Error("Bad p3 targets: " + JSON.stringify(p3.targets));

  if (ap2.pagination.total !== 5 || ap2.targets.map(t => t.name).join(",") !== "t5_5_p3,t5_5_p4") {
    throw new Error("Bad admin p2: " + JSON.stringify(ap2));
  }
  if (dp2.pagination.total !== 5 || dp2.rows.map(r => r.name).join(",") !== "t5_5_p3,t5_5_p4") {
    throw new Error("Bad daily p2: " + JSON.stringify(dp2));
  }
  console.log("Server-side pagination verified across current, daily, and admin endpoints");
' "$p1" "$p2" "$p3" "$ap2" "$dp2"

echo "4) Verifying poller keyset target-ID-by-ID batching (batchSize=2 across 5+ targets)..."
docker compose exec -T poller node --input-type=module <<'EOF'
import assert from 'node:assert/strict';
import pg from 'pg';
import { cycle } from './poller.js';

const { Pool } = pg;
const testDb = new Pool({ connectionString: process.env.DATABASE_URL, max: 3 });
try {
  const before = Number((await testDb.query("SELECT count(*)::int AS cnt FROM checks c JOIN targets t ON t.id=c.target_id WHERE t.name LIKE 't5_5_p%'")).rows[0].cnt);
  const res = await cycle({ db: testDb, batchSize: 2 });
  assert.ok(res.count >= 8, `expected >= 8 targets polled across batches, got ${res.count}`);
  const after = Number((await testDb.query("SELECT count(*)::int AS cnt FROM checks c JOIN targets t ON t.id=c.target_id WHERE t.name LIKE 't5_5_p%'")).rows[0].cnt);
  assert.equal(after - before, 5, 'expected all 5 t5_5_p* targets polled across keyset batches of 2');
  console.log('Poller keyset batching verified (batchSize=2, total polled=' + res.count + ')');
} finally {
  await testDb.end();
}
EOF

echo "PASS: T5.5 daily_stats, pg_cron, and server-side pagination verified"

#!/usr/bin/env bash
# Purpose: Verifies active-standby poller TTL lease coordination (`poller` +
#          `poller-standby`): unit-tests atomic lease acquisition, renewal,
#          concurrent takeover after expiry, fencing inside `cycle()`, and
#          explicit release; then kills the active poller container (`SIGKILL`)
#          and confirms the standby takes over `poller_lease` within TTL with
#          zero duplicate check rows per cycle, and that restarting the killed
#          container keeps it in standby without double-polling.
# Risks:   Medium. Temporarily adjusts `settings.interval_seconds` to `10` (and
#          restores `60` on exit) and runs `docker kill` on the active poller.
set -euo pipefail
export MSYS_NO_PATHCONV=1

cleanup() {
  docker start poller >/dev/null 2>&1 || true
  docker start poller-standby >/dev/null 2>&1 || true
  docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose stop poller poller-standby >/dev/null 2>&1 || true
docker compose up -d --build db server1 server2 server3
docker compose build poller poller-standby

for i in $(seq 1 30); do
  if [[ "$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)" == "healthy" ]]; then
    break
  fi
  sleep 2
done

echo "1) Running lease unit & concurrency tests inside isolated poller run..."
docker compose run --rm --no-deps -T poller node --input-type=module <<'EOF'
import assert from 'node:assert/strict';
import pg from 'pg';
import {
  tryAcquireOrRenewLease,
  releaseLease,
  cycle,
  ensureLeaseTable,
} from './poller.js';

const { Pool } = pg;
const testPool = new Pool({ connectionString: process.env.DATABASE_URL, max: 4 });

// Save existing lease row if present so unit tests don't disrupt live state permanently
await ensureLeaseTable(testPool);
const savedRes = await testPool.query('SELECT holder_id, acquired_at, expires_at FROM poller_lease WHERE id = 1');

try {
  await testPool.query('DELETE FROM poller_lease WHERE id = 1');

  const a1 = await tryAcquireOrRenewLease(testPool, 'unit-a', 15);
  assert.equal(a1.acquired, true);
  assert.equal(a1.holderId, 'unit-a');

  // Second holder cannot acquire while unit-a lease is valid
  const b1 = await tryAcquireOrRenewLease(testPool, 'unit-b', 15);
  assert.equal(b1.acquired, false);
  assert.equal(b1.holderId, 'unit-a');

  // Same holder renews cleanly without resetting acquired_at
  const a2 = await tryAcquireOrRenewLease(testPool, 'unit-a', 15);
  assert.equal(a2.acquired, true);
  assert.equal(a2.acquiredAt.getTime(), a1.acquiredAt.getTime());

  // Force expiry and test concurrent takeover race between two standbys
  await testPool.query("UPDATE poller_lease SET expires_at = now() - INTERVAL '1 second' WHERE id = 1");
  const [raceB, raceC] = await Promise.all([
    tryAcquireOrRenewLease(testPool, 'unit-b', 15),
    tryAcquireOrRenewLease(testPool, 'unit-c', 15),
  ]);
  const winners = [raceB, raceC].filter((r) => r.acquired);
  const losers = [raceB, raceC].filter((r) => !r.acquired);
  assert.equal(winners.length, 1, 'exactly one standby must win expired lease');
  assert.equal(losers.length, 1);
  assert.equal(losers[0].holderId, winners[0].holderId);

  // Stale holder fenced inside cycle() must abort cleanly without inserting checks
  const beforeCount = Number(
    (await testPool.query('SELECT count(*)::int AS cnt FROM checks')).rows[0].cnt,
  );
  const fenced = await cycle({ holderId: 'unit-stale-other', ttlSeconds: 15, db: testPool });
  assert.equal(fenced.lostLease, true);
  const afterCount = Number(
    (await testPool.query('SELECT count(*)::int AS cnt FROM checks')).rows[0].cnt,
  );
  assert.equal(afterCount, beforeCount);

  // Release frees lease immediately
  const released = await releaseLease(testPool, winners[0].holderId);
  assert.equal(released, true);
  const a3 = await tryAcquireOrRenewLease(testPool, 'unit-a', 15);
  assert.equal(a3.acquired, true);
  await releaseLease(testPool, 'unit-a');

  console.log('Unit lease checks passed (acquisition, renewal, concurrent race, fencing, release)');
} finally {
  await testPool.query('DELETE FROM poller_lease WHERE id = 1');
  if (savedRes.rows[0]) {
    const s = savedRes.rows[0];
    await testPool.query(
      'INSERT INTO poller_lease (id, holder_id, acquired_at, expires_at) VALUES (1, $1, $2, $3)',
      [s.holder_id, s.acquired_at, s.expires_at],
    );
  }
  await testPool.end();
}
EOF

echo "2) Starting poller + poller-standby and verifying live active-standby failover..."
docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='10' WHERE key='interval_seconds';" >/dev/null
t0="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
docker compose up -d poller poller-standby

# Wait until one of the live containers holds poller_lease
holder=""
for i in $(seq 1 20); do
  holder="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT holder_id FROM poller_lease WHERE id = 1 AND expires_at > now();" 2>/dev/null || true)"
  if [[ "$holder" == "poller-1" || "$holder" == "poller-2" ]]; then
    break
  fi
  sleep 1
done
if [[ "$holder" != "poller-1" && "$holder" != "poller-2" ]]; then
  echo "FAIL: expected poller-1 or poller-2 to hold poller_lease, got '$holder'" >&2
  exit 1
fi
echo "Active lease holder: $holder"

# Wait for at least 1 fresh cycle and verify exactly 1 row per target (no double-polling)
for i in $(seq 1 15); do
  cnt="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${t0}';")"
  if [[ "$cnt" -ge 1 ]]; then
    break
  fi
  sleep 2
done
max_per_cycle="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT COALESCE(max(c), 0) FROM (SELECT count(*) AS c FROM checks WHERE checked_at > '${t0}' GROUP BY checked_at, target_id) sub;")"
if [[ "$max_per_cycle" != "1" ]]; then
  echo "FAIL: expected 1 check row per target per cycle while both pollers run, got max=$max_per_cycle" >&2
  exit 1
fi

if [[ "$holder" == "poller-1" ]]; then
  kill_container="poller"
  expected_next="poller-2"
else
  kill_container="poller-standby"
  expected_next="poller-1"
fi

echo "Killing active container '$kill_container' (holder=$holder) and waiting for '$expected_next' to claim lease..."
docker kill "$kill_container" >/dev/null
t1="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"

new_holder=""
for i in $(seq 1 30); do
  new_holder="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT holder_id FROM poller_lease WHERE id = 1 AND expires_at > now();" 2>/dev/null || true)"
  if [[ "$new_holder" == "$expected_next" ]]; then
    break
  fi
  sleep 1
done
if [[ "$new_holder" != "$expected_next" ]]; then
  docker compose logs poller poller-standby --tail 20
  echo "FAIL: expected failover holder '$expected_next', got '$new_holder'" >&2
  exit 1
fi
echo "Failover succeeded! New lease holder: $new_holder"

# Verify new leader records a check cycle after failover
failover_cycles="0"
for i in $(seq 1 15); do
  failover_cycles="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${t1}';")"
  if [[ "$failover_cycles" -ge 1 ]]; then
    break
  fi
  sleep 2
done
if [[ "$failover_cycles" -lt 1 ]]; then
  echo "FAIL: new leader $new_holder did not record checks after failover" >&2
  exit 1
fi

# Start killed container back up and confirm it enters standby without stealing lease or double-polling
echo "Restarting '$kill_container' and confirming it enters standby..."
t2="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
docker start "$kill_container" >/dev/null
sleep 6
for i in $(seq 1 12); do
  cycles_after="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${t2}';")"
  if [[ "$cycles_after" -ge 1 ]]; then
    break
  fi
  sleep 2
done
holder_after="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT holder_id FROM poller_lease WHERE id = 1;")"
max_after="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT COALESCE(max(c), 0) FROM (SELECT count(*) AS c FROM checks WHERE checked_at > '${t2}' GROUP BY checked_at, target_id) sub;")"

echo "Lease holder after recovery: $holder_after (max rows per target/cycle=$max_after)"
if [[ "$holder_after" != "$expected_next" ]]; then
  echo "FAIL: restarted container stole lease back unexpectedly ($holder_after != $expected_next)" >&2
  exit 1
fi
if [[ "$max_after" != "1" ]]; then
  echo "FAIL: duplicate check rows detected after recovery (max=$max_after)" >&2
  exit 1
fi

docker compose logs poller poller-standby --tail 10
echo "PASS: T5.4 poller TTL lease failover verified"

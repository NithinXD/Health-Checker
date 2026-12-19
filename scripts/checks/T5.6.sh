#!/usr/bin/env bash
# Purpose: Verifies cycle-keyed caching (`cachedFor === last_polled`) on
#          `/api/status/current` and `/api/status/daily`: confirms `MISS -> HIT`
#          within a cycle (`X-Cached-For` and `X-Last-Cached` stable), `MISS`
#          with updated `X-Cached-For`/`X-Last-Cached` after a new poller cycle,
#          and immediate cache invalidation on Admin target mutations.
# Risks:   Low. Temporarily sets `interval_seconds=10` (restored to `60` on exit)
#          and adds/deletes temp target `t5_6_cache_test`; uses 1 login slot.
set -euo pipefail
export MSYS_NO_PATHCONV=1

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"
TEMP_TARGET_ID=""

cleanup() {
  if [[ -n "$TEMP_TARGET_ID" ]]; then
    docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE id = ${TEMP_TARGET_ID};" >/dev/null 2>&1 || true
  fi
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name LIKE 't5_6_%';" >/dev/null 2>&1 || true
  docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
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

fetch_headers_and_body() {
  local url="$1"
  curl -sS -i "$url" | tr -d '\r'
}

extract_header() {
  local resp="$1"
  local name="$2"
  awk -F': ' -v h="$(echo "$name" | tr '[:upper:]' '[:lower:]')" '
    BEGIN { in_hdr=1 }
    /^[[:space:]]*$/ { in_hdr=0 }
    in_hdr && tolower($1) == h { print $2; exit }
  ' <<<"$resp"
}

echo "1) Setting interval_seconds=10 and waiting for a fresh poller cycle..."
docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='10' WHERE key='interval_seconds';" >/dev/null

c0="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';" 2>/dev/null || true)"
for i in $(seq 1 35); do
  c1="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';" 2>/dev/null || true)"
  if [[ -n "$c1" && "$c1" != "$c0" ]]; then
    break
  fi
  sleep 2
done
if [[ -z "${c1:-}" || "$c1" == "$c0" ]]; then
  echo "FAIL: poller last_cycle_at did not advance" >&2
  exit 1
fi
echo "Observed cycle 1: $c1"

# Use limit=7 so this test verifies a guaranteed cold MISS -> HIT -> cycle-change MISS -> HIT
cur1="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
day1="$(fetch_headers_and_body 'http://localhost:8080/api/status/daily?days=30&page=1&limit=7')"
cur1_cache="$(extract_header "$cur1" 'X-Cache')"
cur1_for="$(extract_header "$cur1" 'X-Cached-For')"
cur1_at="$(extract_header "$cur1" 'X-Last-Cached')"
day1_cache="$(extract_header "$day1" 'X-Cache')"
day1_for="$(extract_header "$day1" 'X-Cached-For')"
day1_at="$(extract_header "$day1" 'X-Last-Cached')"

if [[ "$cur1_cache" != "MISS" || "$day1_cache" != "MISS" ]]; then
  echo "FAIL: expected initial MISS (cur=$cur1_cache day=$day1_cache)" >&2
  exit 1
fi
if [[ -n "$(extract_header "$cur1" 'X-DB-Hit')" || -n "$(extract_header "$cur1" 'X-DB-Query-Count')" || -n "$(extract_header "$cur1" 'X-Status-Source')" ]]; then
  echo "FAIL: debug headers must be omitted by default when CACHE_DEBUG_HEADERS is off" >&2
  exit 1
fi
if [[ "$cur1_for" != "$c1" || "$day1_for" != "$c1" ]]; then
  echo "FAIL: expected X-Cached-For=$c1 (cur=$cur1_for day=$day1_for)" >&2
  exit 1
fi

sleep 0.4
cur2="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
day2="$(fetch_headers_and_body 'http://localhost:8080/api/status/daily?days=30&page=1&limit=7')"
cur2_cache="$(extract_header "$cur2" 'X-Cache')"
cur2_for="$(extract_header "$cur2" 'X-Cached-For')"
cur2_at="$(extract_header "$cur2" 'X-Last-Cached')"
day2_cache="$(extract_header "$day2" 'X-Cache')"
day2_for="$(extract_header "$day2" 'X-Cached-For')"
day2_at="$(extract_header "$day2" 'X-Last-Cached')"

if [[ "$cur2_cache" != "HIT" || "$day2_cache" != "HIT" ]]; then
  echo "FAIL: expected cache HIT within same cycle (cur=$cur2_cache day=$day2_cache)" >&2
  exit 1
fi
if [[ "$(extract_header "$cur2" 'X-Preamble-Source')" != "memory" || "$(extract_header "$day2" 'X-Preamble-Source')" != "memory" ]]; then
  echo "FAIL: expected X-Preamble-Source=memory within 1.5s TTL" >&2
  exit 1
fi
if [[ "$cur2_for" != "$cur1_for" || "$cur2_at" != "$cur1_at" || "$day2_for" != "$day1_for" || "$day2_at" != "$day1_at" ]]; then
  echo "FAIL: HIT should keep X-Cached-For and X-Last-Cached identical" >&2
  exit 1
fi
echo "Within-cycle MISS -> HIT verified (cachedFor=$cur2_for lastCached=$cur2_at)"

echo "2) Waiting for next poller cycle to verify automatic cache refresh..."
c2="$c1"
for i in $(seq 1 15); do
  cur_cycle="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
  if [[ "$cur_cycle" != "$c1" ]]; then
    c2="$cur_cycle"
    break
  fi
  sleep 1
done
if [[ "$c2" == "$c1" ]]; then
  echo "FAIL: poller did not advance to cycle 2" >&2
  exit 1
fi

# Wait past the 1.5s preamble TTL before verifying cross-cycle MISS -> HIT
sleep 2

cur3="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
day3="$(fetch_headers_and_body 'http://localhost:8080/api/status/daily?days=30&page=1&limit=7')"
cur3_cache="$(extract_header "$cur3" 'X-Cache')"
cur3_for="$(extract_header "$cur3" 'X-Cached-For')"
cur3_at="$(extract_header "$cur3" 'X-Last-Cached')"
day3_cache="$(extract_header "$day3" 'X-Cache')"
day3_for="$(extract_header "$day3" 'X-Cached-For')"
day3_at="$(extract_header "$day3" 'X-Last-Cached')"

if [[ "$cur3_cache" != "MISS" || "$day3_cache" != "MISS" ]]; then
  echo "FAIL: expected MISS after new cycle $c2 (cur=$cur3_cache day=$day3_cache)" >&2
  exit 1
fi
if [[ "$cur3_for" != "$c2" || "$day3_for" != "$c2" ]]; then
  echo "FAIL: expected updated X-Cached-For=$c2 (cur=$cur3_for day=$day3_for)" >&2
  exit 1
fi
if [[ "$cur3_at" == "$cur1_at" || "$day3_at" == "$day1_at" ]]; then
  echo "FAIL: expected X-Last-Cached to update after new cycle" >&2
  exit 1
fi

cur4="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
if [[ "$(extract_header "$cur4" 'X-Cache')" != "HIT" ]]; then
  echo "FAIL: expected HIT immediately after cycle-2 MISS" >&2
  exit 1
fi
echo "Cross-cycle MISS -> HIT verified (new cachedFor=$cur3_for new lastCached=$cur3_at)"

echo "3) Verifying Admin target mutations invalidate status cache immediately..."
login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login -H 'Content-Type: application/json' -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"

created="$(curl -sf -X POST http://localhost:8080/api/admin/targets \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"name":"t5_6_cache_test","health_url":"http://server1:3000/health","enabled":true}')"
TEMP_TARGET_ID="$(node -e 'console.log(JSON.parse(process.argv[1]).id)' "$created")"

after_create="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
if [[ "$(extract_header "$after_create" 'X-Cache')" != "MISS" ]]; then
  echo "FAIL: expected cache MISS after POST /api/admin/targets" >&2
  exit 1
fi
if ! grep -qF "t5_6_cache_test" <<<"$after_create"; then
  echo "FAIL: newly created target missing after cache invalidation" >&2
  exit 1
fi

curl -sf -X DELETE "http://localhost:8080/api/admin/targets/${TEMP_TARGET_ID}" \
  -H "Authorization: Bearer ${token}" >/dev/null
TEMP_TARGET_ID=""

after_delete="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=7')"
if [[ "$(extract_header "$after_delete" 'X-Cache')" != "MISS" ]]; then
  echo "FAIL: expected cache MISS after DELETE /api/admin/targets/:id" >&2
  exit 1
fi

echo "4) Verifying in-flight promise coalescing under concurrent burst..."
node -e '
  (async () => {
    const url = "http://localhost:8080/api/status/daily?days=30&page=1&limit=13";
    const resList = await Promise.all(
      Array.from({ length: 15 }, () => fetch(url, { cache: "no-store" })),
    );
    const statuses = resList.map(r => r.headers.get("x-cache"));
    const missCount = statuses.filter(s => s === "MISS").length;
    const coalesceCount = statuses.filter(s => s === "COALESCE").length;
    const hitCount = statuses.filter(s => s === "HIT").length;
    console.log("Concurrent 15-request burst X-Cache headers:", { missCount, coalesceCount, hitCount });
    if (missCount !== 1 || coalesceCount < 1 || missCount + coalesceCount + hitCount !== 15) {
      throw new Error("Expected 1 MISS and >=1 COALESCE across 15 concurrent requests — got " + JSON.stringify({ missCount, coalesceCount, hitCount, statuses }));
    }
    const followUp = await fetch(url, { cache: "no-store" });
    if (followUp.headers.get("x-cache") !== "HIT") {
      throw new Error("Expected HIT after coalesced burst, got " + followUp.headers.get("x-cache"));
    }
  })().catch(err => { console.error(err); process.exit(1); });
'

echo "5) Verifying DB observability headers (?debug=1)..."
docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null
sleep 2
dbg_cold="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=19&debug=1')"
if [[ "$(extract_header "$dbg_cold" 'X-DB-Hit')" != "preamble+status" || "$(extract_header "$dbg_cold" 'X-DB-Query-Count')" != "3" || "$(extract_header "$dbg_cold" 'X-Preamble-Source')" != "db" || "$(extract_header "$dbg_cold" 'X-Status-Source')" != "db" ]]; then
  echo "FAIL: expected preamble+status (3) on cold ?debug=1 call, got hit=$(extract_header "$dbg_cold" 'X-DB-Hit') count=$(extract_header "$dbg_cold" 'X-DB-Query-Count') p=$(extract_header "$dbg_cold" 'X-Preamble-Source') s=$(extract_header "$dbg_cold" 'X-Status-Source')" >&2
  exit 1
fi

dbg_hit="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=19&debug=1')"
if [[ "$(extract_header "$dbg_hit" 'X-DB-Hit')" != "none" || "$(extract_header "$dbg_hit" 'X-DB-Query-Count')" != "0" || "$(extract_header "$dbg_hit" 'X-Preamble-Source')" != "memory" || "$(extract_header "$dbg_hit" 'X-Status-Source')" != "memory" ]]; then
  echo "FAIL: expected none (0) within 1.5s TTL, got hit=$(extract_header "$dbg_hit" 'X-DB-Hit') count=$(extract_header "$dbg_hit" 'X-DB-Query-Count') p=$(extract_header "$dbg_hit" 'X-Preamble-Source') s=$(extract_header "$dbg_hit" 'X-Status-Source')" >&2
  exit 1
fi

sleep 2
dbg_preamble="$(fetch_headers_and_body 'http://localhost:8080/api/status/current?page=1&limit=19&debug=1')"
if [[ "$(extract_header "$dbg_preamble" 'X-DB-Hit')" != "preamble-only" || "$(extract_header "$dbg_preamble" 'X-DB-Query-Count')" != "2" || "$(extract_header "$dbg_preamble" 'X-Preamble-Source')" != "db" || "$(extract_header "$dbg_preamble" 'X-Status-Source')" != "memory" ]]; then
  echo "FAIL: expected preamble-only (2) after 1.5s TTL, got hit=$(extract_header "$dbg_preamble" 'X-DB-Hit') count=$(extract_header "$dbg_preamble" 'X-DB-Query-Count') p=$(extract_header "$dbg_preamble" 'X-Preamble-Source') s=$(extract_header "$dbg_preamble" 'X-Status-Source')" >&2
  exit 1
fi
echo "Observability verified: preamble+status(3) -> none(0) -> preamble-only(2)"

echo "PASS: T5.6 cycle-keyed status cache verified"

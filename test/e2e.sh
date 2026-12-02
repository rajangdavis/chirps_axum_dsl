#!/usr/bin/env bash
# End-to-end verification of chirps_axum_dsl against the k6/benchmark.js
# preflight and load invariants (HTTP status, JSON shape, pagination, gzip,
# Vary: accept-encoding, 404, and genuinely uncached reads with cache_mb: 0).
set -euo pipefail

out_dir="${1:-/tmp/chirps_axum_dsl_out}"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
host="127.0.0.1"
name="chirps"

fail() { echo "FAIL: $1" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || fail "curl is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"

find_bin() {
  for candidate in "${CARGO_TARGET_DIR:-$1/target}/debug/$2" "$1/target/debug/$2"; do
    if [ -x "$candidate" ]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

bin="$(find_bin "$out_dir" "$name")" || fail "no $name binary under ${CARGO_TARGET_DIR:-$out_dir/target}/debug or $out_dir/target/debug"

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
base="http://$host:$port"

work="$(mktemp -d "${TMPDIR:-/tmp}/e2e_chirps.XXXXXX")"
db="$work/chirps.sqlite3"
log="$work/server.log"
hdr="$work/headers"
body="$work/body"
pid=""

cleanup() {
  if [ -n "${pid:-}" ]; then
    kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=""
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Start server on a fresh DB so db/migrate runs cleanly on startup.
if command -v setsid >/dev/null 2>&1; then
  PORT="$port" DATABASE_PATH="$db" setsid "$bin" >"$log" 2>&1 &
else
  PORT="$port" DATABASE_PATH="$db" "$bin" >"$log" 2>&1 &
fi
pid=$!

for i in $(seq 1 100); do
  if curl -sS --max-time 2 -o /dev/null "$base/up" 2>/dev/null; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "FAIL: $bin exited before listening on $base" >&2
    sed 's/^/  /' "$log" >&2 || true
    exit 1
  fi
  if [ "$i" -eq 100 ]; then
    echo "FAIL: $base/up did not respond within 10s" >&2
    sed 's/^/  /' "$log" >&2 || true
    exit 1
  fi
  sleep 0.1
done

# Seed deterministic dataset using python3 stdlib sqlite3 (no sqlite3 CLI needed).
python3 - "$db" "$root/db/seed.sql" <<'PY'
import sqlite3, sys
db_path, seed_path = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db_path)
with open(seed_path, encoding="utf-8") as f:
    conn.executescript(f.read())
conn.close()
PY

req() {
  local path="$1"
  shift
  status="$(curl -sS --max-time 10 -D "$hdr" -o "$body" -w '%{http_code}' "$@" "$base$path")"
}

# 1. GET /up -> 200
req "/up"
[ "$status" = "200" ] || fail "GET /up returned $status"
[ "$(cat "$body")" = "ok" ] || fail "GET /up body was '$(cat "$body")', expected 'ok'"
echo "ok: GET /up -> 200"

# 2. GET /api/v1/chirps (page 1) with gzip
req "/api/v1/chirps" -H 'Accept: application/json' -H 'Accept-Encoding: gzip'
[ "$status" = "200" ] || fail "GET /api/v1/chirps returned $status"
python3 - "$hdr" "$body" <<'PY'
import gzip, json, sys

hdr_path, body_path = sys.argv[1], sys.argv[2]
headers = {}
with open(hdr_path, encoding="utf-8") as f:
    for line in f:
        if ":" in line:
            k, v = line.split(":", 1)
            k = k.strip().lower()
            headers[k] = (headers[k] + ", " + v.strip()) if k in headers else v.strip()

ct = headers.get("content-type", "")
assert ct.lower().startswith("application/json"), f"bad Content-Type: {ct!r}"
ce = headers.get("content-encoding", "")
assert "gzip" in ce.lower(), f"missing gzip Content-Encoding: {ce!r}"
vary = headers.get("vary", "")
assert "accept-encoding" in vary.lower(), f"missing accept-encoding in Vary: {vary!r}"

raw = open(body_path, "rb").read()
payload = json.loads(gzip.decompress(raw).decode("utf-8"))
assert payload["current_page"] == 1, payload["current_page"]
assert payload["total_pages"] == 4, payload["total_pages"]
assert payload["total_count"] == 200, payload["total_count"]
assert payload["next_page_url"] == "/api/v1/chirps?page=2", payload["next_page_url"]
assert payload["prev_page_url"] is None, payload["prev_page_url"]

data = payload["data"]
assert len(data) == 50, len(data)
assert data[0]["id"] == 200, data[0]["id"]
assert data[49]["id"] == 151, data[49]["id"]
for item in data:
    assert isinstance(item["id"], int) and item["id"] > 0
    assert isinstance(item["text"], str) and item["text"] == f"Chirp {item['id']}"
    assert isinstance(item["author_id"], int) and item["author_id"] == ((item["id"] - 1) % 10) + 1
    assert isinstance(item["created_at"], str) and item["created_at"]
    assert isinstance(item["updated_at"], str) and item["updated_at"]
    author = item["author"]
    assert isinstance(author, dict)
    assert author["id"] == item["author_id"]
    assert author["username"] == f"author{item['author_id']}"
    assert isinstance(author["created_at"], str) and author["created_at"]
    assert isinstance(author["updated_at"], str) and author["updated_at"]
PY
echo "ok: GET /api/v1/chirps (page 1, gzip, Vary, 50 rows, schema)"

# 3. Follow next_page_url (?page=2)
req "/api/v1/chirps?page=2" -H 'Accept: application/json' -H 'Accept-Encoding: gzip'
[ "$status" = "200" ] || fail "GET /api/v1/chirps?page=2 returned $status"
python3 - "$body" <<'PY'
import gzip, json, sys
payload = json.loads(gzip.decompress(open(sys.argv[1], "rb").read()).decode("utf-8"))
assert payload["current_page"] == 2
assert payload["next_page_url"] == "/api/v1/chirps?page=3"
assert payload["prev_page_url"] == "/api/v1/chirps?page=1"
assert len(payload["data"]) == 50
assert payload["data"][0]["id"] == 150
assert payload["data"][49]["id"] == 101
PY
echo "ok: GET /api/v1/chirps?page=2 (ids 150..101)"

# 4. Page 4 (?page=4)
req "/api/v1/chirps?page=4" -H 'Accept: application/json' -H 'Accept-Encoding: gzip'
[ "$status" = "200" ] || fail "GET /api/v1/chirps?page=4 returned $status"
python3 - "$body" <<'PY'
import gzip, json, sys
payload = json.loads(gzip.decompress(open(sys.argv[1], "rb").read()).decode("utf-8"))
assert payload["current_page"] == 4
assert payload["next_page_url"] is None
assert payload["prev_page_url"] == "/api/v1/chirps?page=3"
assert len(payload["data"]) == 50
assert payload["data"][0]["id"] == 50
assert payload["data"][49]["id"] == 1
PY
echo "ok: GET /api/v1/chirps?page=4 (ids 50..1, next_page_url=null)"

# 5. GET /api/v1/chirps/200 with gzip
req "/api/v1/chirps/200" -H 'Accept: application/json' -H 'Accept-Encoding: gzip'
[ "$status" = "200" ] || fail "GET /api/v1/chirps/200 returned $status"
python3 - "$hdr" "$body" <<'PY'
import gzip, json, sys

hdr_path, body_path = sys.argv[1], sys.argv[2]
headers = {}
with open(hdr_path, encoding="utf-8") as f:
    for line in f:
        if ":" in line:
            k, v = line.split(":", 1)
            k = k.strip().lower()
            headers[k] = (headers[k] + ", " + v.strip()) if k in headers else v.strip()

assert headers.get("content-type", "").lower().startswith("application/json")
assert "gzip" in headers.get("content-encoding", "").lower()
assert "accept-encoding" in headers.get("vary", "").lower()

item = json.loads(gzip.decompress(open(body_path, "rb").read()).decode("utf-8"))
assert item["id"] == 200
assert item["text"] == "Chirp 200"
assert item["author_id"] == 10
assert item["author"]["id"] == 10
assert item["author"]["username"] == "author10"
PY
echo "ok: GET /api/v1/chirps/200 (gzip, Vary, embedded author)"

# 6. GET /api/v1/chirps/99999 -> 404
req "/api/v1/chirps/99999" -H 'Accept: application/json'
[ "$status" = "404" ] || fail "GET /api/v1/chirps/99999 returned $status, expected 404"
echo "ok: GET /api/v1/chirps/99999 -> 404"

# 7. Uncached verification (cache_mb: 0): mutate DB and confirm immediate read reflects change.
python3 - "$db" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute("UPDATE chirps SET text = 'Chirp 200 updated' WHERE id = 200")
conn.commit()
conn.close()
PY

req "/api/v1/chirps/200" -H 'Accept: application/json' -H 'Accept-Encoding: gzip'
[ "$status" = "200" ] || fail "uncached GET /api/v1/chirps/200 returned $status"
python3 - "$body" <<'PY'
import gzip, json, sys
item = json.loads(gzip.decompress(open(sys.argv[1], "rb").read()).decode("utf-8"))
assert item["text"] == "Chirp 200 updated", item["text"]
PY
echo "ok: uncached read verified (cache_mb: 0)"

echo "ALL E2E CHECKS PASSED"

#!/usr/bin/env bats
# Tests for modules/downloads/indexer-recovery.py against a fake Prowlarr, Radarr and Sonarr.
# The fake keeps its state in a JSON file: which apps report paused indexers, whether a re-test clears them, and the
# calls it received. Nothing contacts the real apps.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export STATE_DIR="$BATS_TEST_TMPDIR/state"
  FAKE="$BATS_TEST_TMPDIR/fake.json"
  cat > "$BATS_TEST_TMPDIR/fake.py" <<'EOF'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
path = sys.argv[1]
def load(): return json.load(open(path))
def save(s): json.dump(s, open(path, "w"))
class H(BaseHTTPRequestHandler):
    def reply(self, code, body):
        b = json.dumps(body).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def app(self): return self.path.split("/")[1]
    def do_GET(self):
        s = load(); a = self.app(); p = a in s["paused"]
        if self.path.endswith("/indexerstatus"):
            self.reply(200, [{"indexerId": 1, "disabledTill": "2999-01-01T00:00:00Z"}] if p else [])
        elif self.path.endswith("/indexer"):
            self.reply(200, [{"id": 1, "name": "SiteOne"}])
        elif self.path.endswith("/health"):
            self.reply(200, [{"source": "IndexerSearchCheck", "message": "Indexers unavailable due to failures: SiteOne"}] if p else
                       [{"source": "UpdateCheck", "message": "unrelated"}])
    def do_POST(self):
        s = load(); a = self.app(); body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
        s["calls"].append(a + " " + (self.path.rsplit("/", 1)[1] if "testall" in self.path else body.get("name", "")))
        if "testall" in self.path and a in s["fixes"]:
            s["paused"].remove(a)
        save(s); self.reply(200 if a not in s["paused"] else 400, [{"id": 1, "isValid": a not in s["paused"]}])
    def log_message(self, *x): pass
s = HTTPServer(("127.0.0.1", 0), H); print(s.server_port, flush=True); s.serve_forever()
EOF
  echo '{"paused": [], "fixes": [], "calls": []}' > "$FAKE"
  # Started in a subshell so stopping it in teardown prints no job message.
  ( python3 "$BATS_TEST_TMPDIR/fake.py" "$FAKE" > "$BATS_TEST_TMPDIR/port" & echo $! > "$BATS_TEST_TMPDIR/pid" )
  for _ in $(seq 1 50); do [ -s "$BATS_TEST_TMPDIR/port" ] && break; sleep 0.1; done
  port="$(cat "$BATS_TEST_TMPDIR/port")"
  for app in prowlarr radarr sonarr; do
    up="$(echo "$app" | tr a-z A-Z)"
    export "${up}_URL=http://127.0.0.1:$port/$app" "${up}_API_KEY=k"
  done
}
teardown() { kill "$(cat "$BATS_TEST_TMPDIR/pid")" 2>/dev/null || true; }

fake() { python3 -c "import json,sys; s=json.load(open('$FAKE')); $1; json.dump(s, open('$FAKE','w'))"; }
calls() { python3 -c "import json; print(' | '.join(json.load(open('$FAKE'))['calls']))"; }
run_it() { run python3 "$REPO/modules/downloads/indexer-recovery.py"; }

@test "indexers: nothing paused means no tests and no searches" {
  run_it
  [ "$output" = ok ]
  [ "$(calls)" = "" ]
}

@test "indexers: paused after an outage are re-tested, then missing items are searched once" {
  fake 's["paused"] = ["prowlarr", "radarr", "sonarr"]; s["fixes"] = ["prowlarr", "radarr", "sonarr"]'
  run_it
  [ "$output" = "recovered: prowlarr radarr sonarr" ]
  [ "$(calls)" = "prowlarr testall | radarr testall | radarr MissingMoviesSearch | sonarr testall | sonarr MissingEpisodeSearch" ]
  run_it                              # next run: nothing left to do, no second search
  [ "$output" = ok ]
  [ "$(calls)" = "prowlarr testall | radarr testall | radarr MissingMoviesSearch | sonarr testall | sonarr MissingEpisodeSearch" ]
}

@test "indexers: still failing (internet down) is retried, but not reported in the first hour" {
  fake 's["paused"] = ["radarr"]'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it
  [ "$output" = ok ]
  [ "$(calls)" = "radarr testall" ]
  PROWLARR_API_KEY= SONARR_API_KEY= run_it   # under 5 minutes later: no new test
  [ "$(calls)" = "radarr testall" ]
  touch -t "$(date -v-6M +%Y%m%d%H%M)" "$STATE_DIR/.indexers-tested-radarr"
  fake 's["fixes"] = ["radarr"]'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it   # 5 minutes later the internet is back
  [ "$output" = "recovered: radarr" ]
  [ "$(calls)" = "radarr testall | radarr testall | radarr MissingMoviesSearch" ]
}

@test "indexers: paused for over an hour is reported and then tested only hourly" {
  fake 's["paused"] = ["prowlarr"]'
  mkdir -p "$STATE_DIR"
  touch -t "$(date -v-2H +%Y%m%d%H%M)" "$STATE_DIR/.indexers-paused-prowlarr"
  touch -t "$(date -v-10M +%Y%m%d%H%M)" "$STATE_DIR/.indexers-tested-prowlarr"
  RADARR_API_KEY= SONARR_API_KEY= run_it
  [ "$output" = "paused: prowlarr (SiteOne)" ]
  [ "$(calls)" = "" ]                   # tested 10 minutes ago: next test after an hour
}

@test "indexers: an app that does not answer is skipped" {
  export RADARR_URL=http://127.0.0.1:9/radarr
  fake 's["paused"] = ["sonarr"]; s["fixes"] = ["sonarr"]'
  PROWLARR_API_KEY= run_it
  [ "$output" = "recovered: sonarr" ]
}

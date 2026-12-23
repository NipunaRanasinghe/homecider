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
from http.server import BaseHTTPRequestHandler
from socketserver import TCPServer
path = sys.argv[1]
def load(): return json.load(open(path))
def save(s): json.dump(s, open(path, "w"))
class H(BaseHTTPRequestHandler):
    # s["paused"][app] is "all" (every site paused) or "one" (SiteOne only); s["fixes"] lists apps a test clears.
    def reply(self, code, body):
        b = json.dumps(body).encode(); self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def app(self): return self.path.split("/")[1]
    def do_GET(self):
        s = load(); mode = s["paused"].get(self.app())
        if self.path.endswith("/indexerstatus"):
            ids = {"all": [1, 2], "one": [1]}.get(mode, [])
            self.reply(200, [{"indexerId": i, "disabledTill": "2999-01-01T00:00:00Z"} for i in ids])
        elif self.path.endswith("/indexer"):
            self.reply(200, [{"id": 1, "name": "SiteOne", "enable": True}, {"id": 2, "name": "SiteTwo", "enable": True}])
        elif self.path.endswith("/health"):
            msg = {"all": [{"source": "IndexerSearchCheck", "message": "All search-capable indexers are temporarily unavailable due to recent indexer errors"}],
                   "one": [{"source": "IndexerStatusCheck", "message": "Indexers unavailable due to failures: SiteOne"}]}.get(mode, [])
            self.reply(200, msg + [{"source": "UpdateCheck", "message": "unrelated"}])
    def do_POST(self):
        s = load(); a = self.app(); body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
        s["calls"].append(a + " " + ("testall" if "testall" in self.path else body.get("name", "")))
        if "testall" in self.path and a in s["fixes"]:
            s["paused"].pop(a, None)
        save(s); self.reply(400 if a in s["paused"] else 200, [{"id": 1, "isValid": a not in s["paused"]}])
    def log_message(self, *x): pass
# Not HTTPServer: it looks up the host name at start, which takes over 5 s on GitHub's macOS runners.
srv = TCPServer(("127.0.0.1", 0), H); print(srv.server_address[1], flush=True); srv.serve_forever()
EOF
  echo '{"paused": {}, "fixes": [], "calls": []}' > "$FAKE"
  # Started in a subshell so stopping it in teardown prints no job message.
  ( python3 "$BATS_TEST_TMPDIR/fake.py" "$FAKE" > "$BATS_TEST_TMPDIR/port" & echo $! > "$BATS_TEST_TMPDIR/pid" )
  for _ in $(seq 1 50); do [ -s "$BATS_TEST_TMPDIR/port" ] && break; sleep 0.1; done
  [ -s "$BATS_TEST_TMPDIR/port" ] || { echo "fake server did not start"; return 1; }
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

@test "indexers: an outage (every site paused) is re-tested, then missing items are searched once" {
  fake 's["paused"] = {"prowlarr": "all", "radarr": "all", "sonarr": "all"}; s["fixes"] = ["prowlarr", "radarr", "sonarr"]'
  run_it
  [ "$output" = "recovered: prowlarr radarr sonarr" ]
  [ "$(calls)" = "prowlarr testall | radarr testall | radarr MissingMoviesSearch | sonarr testall | sonarr MissingEpisodeSearch" ]
  run_it                              # next run: nothing left to do, no second search
  [ "$output" = ok ]
  [ "$(calls)" = "prowlarr testall | radarr testall | radarr MissingMoviesSearch | sonarr testall | sonarr MissingEpisodeSearch" ]
}

@test "indexers: during an outage the test is repeated every run, without a report in the first hour" {
  fake 's["paused"] = {"radarr": "all"}'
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

@test "indexers: one flaky site that pauses and recovers on its own gives no message and no search" {
  fake 's["paused"] = {"radarr": "one"}'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it   # first sight: tested once
  [ "$output" = ok ]
  fake 's["paused"] = {}'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it   # it recovers by itself
  [ "$output" = ok ]
  fake 's["paused"] = {"radarr": "one"}'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it   # paused again minutes later: not re-tested before an hour
  [ "$output" = ok ]
  [ "$(calls)" = "radarr testall" ]
}

@test "indexers: a site paused for over an hour is reported and tested hourly" {
  fake 's["paused"] = {"prowlarr": "one"}'
  mkdir -p "$STATE_DIR"
  touch -t "$(date -v-2H +%Y%m%d%H%M)" "$STATE_DIR/.indexers-paused-prowlarr"
  touch -t "$(date -v-10M +%Y%m%d%H%M)" "$STATE_DIR/.indexers-tested-prowlarr"
  RADARR_API_KEY= SONARR_API_KEY= run_it
  [ "$output" = "paused: prowlarr (SiteOne)" ]
  [ "$(calls)" = "" ]
  touch -t "$(date -v-61M +%Y%m%d%H%M)" "$STATE_DIR/.indexers-tested-prowlarr"
  RADARR_API_KEY= SONARR_API_KEY= run_it
  [ "$(calls)" = "prowlarr testall" ]
}

@test "indexers: a second outage within 6 hours does not search again" {
  fake 's["paused"] = {"radarr": "all"}; s["fixes"] = ["radarr"]'
  PROWLARR_API_KEY= SONARR_API_KEY= run_it
  [ "$output" = "recovered: radarr" ]
  fake 's["paused"] = {"radarr": "all"}'
  rm "$STATE_DIR/.indexers-tested-radarr"
  PROWLARR_API_KEY= SONARR_API_KEY= run_it
  [ "$output" = "recovered: radarr" ]
  [ "$(calls)" = "radarr testall | radarr MissingMoviesSearch | radarr testall" ]
}

@test "indexers: an app that does not answer is skipped" {
  export RADARR_URL=http://127.0.0.1:9/radarr
  fake 's["paused"] = {"sonarr": "all"}; s["fixes"] = ["sonarr"]'
  PROWLARR_API_KEY= run_it
  [ "$output" = "recovered: sonarr" ]
}

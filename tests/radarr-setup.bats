#!/usr/bin/env bats
# Tests for modules/downloads/radarr-setup.py against a fake Radarr API. Nothing contacts a real Radarr.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  FAKE="$BATS_TEST_TMPDIR/fake.json"
  cat > "$BATS_TEST_TMPDIR/fake.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler
from socketserver import TCPServer
path = sys.argv[1]
class H(BaseHTTPRequestHandler):
    def reply(self, body):
        b = json.dumps(body).encode(); self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        self.reply(json.load(open(path))["config"])
    def do_PUT(self):
        s = json.load(open(path)); s["config"] = json.loads(self.rfile.read(int(self.headers["Content-Length"]))); s["puts"] += 1
        json.dump(s, open(path, "w")); self.reply(s["config"])
    def log_message(self, *x): pass
# Not HTTPServer: it looks up the host name at start, which takes over 5 s on GitHub's macOS runners.
srv = TCPServer(("127.0.0.1", 0), H); print(srv.server_address[1], flush=True); srv.serve_forever()
PY
  # Started in a subshell so stopping it in teardown prints no job message.
  ( python3 "$BATS_TEST_TMPDIR/fake.py" "$FAKE" > "$BATS_TEST_TMPDIR/port" & echo $! > "$BATS_TEST_TMPDIR/pid" )
  for _ in $(seq 1 50); do [ -s "$BATS_TEST_TMPDIR/port" ] && break; sleep 0.1; done
  [ -s "$BATS_TEST_TMPDIR/port" ] || { echo "fake server did not start"; return 1; }
  export RADARR_URL="http://127.0.0.1:$(cat "$BATS_TEST_TMPDIR/port")" RADARR_API_KEY=k
}
teardown() { kill "$(cat "$BATS_TEST_TMPDIR/pid")" 2>/dev/null || true; }

config() { echo "{\"config\": {\"id\": 1, \"whitelistedHardcodedSubs\": \"$1\", \"allowHardcodedSubs\": false}, \"puts\": 0}" > "$FAKE"; }
field() { python3 -c "import json; s=json.load(open('$FAKE')); print(s['config']['whitelistedHardcodedSubs'], s['puts'], s['config']['allowHardcodedSubs'])"; }

@test "radarr-setup: adds ESub to an empty whitelist" {
  config ""
  run python3 "$REPO/modules/downloads/radarr-setup.py"
  [ "$status" -eq 0 ]
  [ "$(field)" = "ESub 1 False" ]
}

@test "radarr-setup: keeps words already in the whitelist" {
  config "KORSUB,HC"
  python3 "$REPO/modules/downloads/radarr-setup.py"
  [ "$(field)" = "KORSUB,HC,ESub 1 False" ]
}

@test "radarr-setup: changes nothing when ESub is already there, in any case" {
  config "esub"
  run python3 "$REPO/modules/downloads/radarr-setup.py"
  [ "$output" = "" ]
  [ "$(field)" = "esub 0 False" ]
}

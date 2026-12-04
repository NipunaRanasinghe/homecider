"""Undo indexer back-off after an outage. Called by the alerts job (modules/core/alerts.sh) every 5 minutes.

When a search site fails (for example while the internet is down), Prowlarr, Radarr and Sonarr stop using it for a
growing time, up to many hours, and do not try again on their own when the internet comes back. For each app that
reports paused indexers, this script re-tests them: every run (5 minutes) during the first hour of a pause, then
once an hour. A passing test clears the pause. When Radarr or Sonarr goes from paused to working, it starts a search for missing movies or episodes, once,
so requests made during the outage are picked up.

Environment: PROWLARR_API_KEY, RADARR_API_KEY, SONARR_API_KEY (an app without a key is skipped), STATE_DIR (where
the pause flags and test times are kept), and for tests PROWLARR_URL, RADARR_URL, SONARR_URL.
Prints one line: "ok", or "recovered: <apps>" and/or "paused: <app> (<indexers>)", separated by "; ". An app is
listed as paused only after an hour, so a short outage gives no alert.
"""
import json
import os
import time
import urllib.error
import urllib.request

APPS = [  # Prowlarr first: Radarr and Sonarr reach the sites through it.
    ("prowlarr", "http://localhost:9696/api/v1", None),
    ("radarr", "http://localhost:7878/api/v3", "MissingMoviesSearch"),
    ("sonarr", "http://localhost:8989/api/v3", "MissingEpisodeSearch"),
]
# Health checks Radarr and Sonarr use for indexers that are paused after failures.
PAUSE_CHECKS = {"IndexerStatusCheck", "IndexerLongTermStatusCheck", "IndexerRssCheck", "IndexerSearchCheck"}
ALERT_AFTER = 3600        # seconds paused before the app is reported (and tested only hourly)


def call(base, key, path, body=None):
    req = urllib.request.Request(base + path, json.dumps(body).encode() if body is not None else None,
                                 {"X-Api-Key": key, "Content-Type": "application/json"},
                                 method="POST" if body is not None else "GET")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        if e.code == 400:  # testall answers 400 when some indexers fail, with the results in the body
            return json.loads(e.read() or b"null")
        raise


def paused(name, base, key):
    """Names of paused indexers, or [] when none are paused."""
    if name == "prowlarr":
        now = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime())
        status = [s for s in call(base, key, "/indexerstatus") if (s.get("disabledTill") or "") > now]
        if not status:
            return []
        names = {i["id"]: i["name"] for i in call(base, key, "/indexer")}
        return [names.get(s["indexerId"], str(s["indexerId"])) for s in status]
    msgs = [h.get("message", "") for h in call(base, key, "/health") if h.get("source") in PAUSE_CHECKS]
    return [m.split(": ", 1)[1] if ": " in m else "all" for m in msgs]


def main():
    state = os.environ["STATE_DIR"]
    os.makedirs(state, exist_ok=True)
    recovered, still = [], []
    for name, default_url, search in APPS:
        key = os.environ.get(name.upper() + "_API_KEY", "")
        if not key:
            continue
        base = os.environ.get(name.upper() + "_URL", default_url)
        flag = os.path.join(state, ".indexers-paused-" + name)
        stamp = os.path.join(state, ".indexers-tested-" + name)
        try:
            now_paused = paused(name, base, key)
            if now_paused and not os.path.exists(flag):
                open(flag, "w").close()  # its age is how long the pause has lasted
            age = time.time() - os.path.getmtime(flag) if os.path.exists(flag) else 0
            last_test = os.path.getmtime(stamp) if os.path.exists(stamp) else 0
            if now_paused and time.time() - last_test >= (300 - 30 if age < ALERT_AFTER else ALERT_AFTER):
                open(stamp, "w").close()
                call(base, key, "/indexer/testall", {})
                now_paused = paused(name, base, key)
            if now_paused:
                if age >= ALERT_AFTER:
                    still.append("%s (%s)" % (name, ", ".join(sorted(set(now_paused)))))
            elif os.path.exists(flag):
                os.remove(flag)
                if search:
                    call(base, key, "/command", {"name": search})
                recovered.append(name)
        except (OSError, ValueError):  # app not running or not answering: the alerts container check reports that
            continue
    parts = (["recovered: " + " ".join(recovered)] if recovered else []) + (["paused: " + "; ".join(still)] if still else [])
    print("; ".join(parts) or "ok")


if __name__ == "__main__":
    main()

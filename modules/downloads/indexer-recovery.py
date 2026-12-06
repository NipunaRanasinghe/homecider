"""Undo indexer back-off after an outage. Called by the alerts job (modules/core/alerts.sh) every 5 minutes.

When a search site fails (for example while the internet is down), Prowlarr, Radarr and Sonarr stop using it for a
growing time, up to many hours, and do not try again on their own when the internet comes back.

- Outage (every search site of an app paused): re-test every run (5 minutes). When the app has working sites again,
  report it as recovered and, for Radarr and Sonarr, start a search for missing movies or episodes, at most once
  every 6 hours per app, so requests made during the outage are picked up.
- Some sites paused (a flaky or gone site): re-test once an hour, quietly. Not reported as recovered and no search,
  so a site that fails and recovers on its own does not cause messages or searches.
- A pause that lasts over an hour is reported (alert in the alerts job); a short outage is not.

Environment: PROWLARR_API_KEY, RADARR_API_KEY, SONARR_API_KEY (an app without a key is skipped), STATE_DIR (where
the flags and times are kept), and for tests PROWLARR_URL, RADARR_URL, SONARR_URL.
Prints one line: "ok", or "recovered: <apps>" and/or "paused: <app> (<indexers>)", separated by "; ".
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
# Health checks Radarr and Sonarr use for indexers that are paused after failures. Their messages start with "All"
# when no site is usable ("All indexers are unavailable ...", "All search-capable indexers are ...").
PAUSE_CHECKS = {"IndexerStatusCheck", "IndexerLongTermStatusCheck", "IndexerRssCheck", "IndexerSearchCheck"}
ALERT_AFTER = 3600         # seconds a pause lasts before it is reported
OUTAGE_RETEST = 300 - 30   # every alerts run (5 minutes, with some slack)
SITE_RETEST = 3600         # some sites paused: hourly
SEARCH_COOLDOWN = 6 * 3600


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
    """(names of paused indexers, True when every site is paused)."""
    if name == "prowlarr":
        now = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime())
        down = {s["indexerId"] for s in call(base, key, "/indexerstatus") if (s.get("disabledTill") or "") > now}
        if not down:
            return [], False
        indexers = [i for i in call(base, key, "/indexer") if i.get("enable", True)]
        names = [i["name"] for i in indexers if i["id"] in down]
        return names, all(i["id"] in down for i in indexers)
    msgs = [h.get("message", "") for h in call(base, key, "/health") if h.get("source") in PAUSE_CHECKS]
    names = [m.split(": ", 1)[1] if ": " in m else "all" for m in msgs]
    return names, any(m.startswith("All ") for m in msgs)


def age(path):
    return time.time() - os.path.getmtime(path) if os.path.exists(path) else None


def main():
    state = os.environ["STATE_DIR"]
    os.makedirs(state, exist_ok=True)
    recovered, still = [], []
    for name, default_url, search in APPS:
        key = os.environ.get(name.upper() + "_API_KEY", "")
        if not key:
            continue
        base = os.environ.get(name.upper() + "_URL", default_url)
        f = lambda kind: os.path.join(state, ".indexers-%s-%s" % (kind, name))
        try:
            names, all_down = paused(name, base, key)
            for kind, on in (("paused", names), ("outage", all_down)):  # the flag's age is how long it has lasted
                if on and not os.path.exists(f(kind)):
                    open(f(kind), "w").close()
            last_test = age(f("tested"))
            if names and (last_test is None or last_test >= (OUTAGE_RETEST if all_down else SITE_RETEST)):
                open(f("tested"), "w").close()
                call(base, key, "/indexer/testall", {})
                names, all_down = paused(name, base, key)
            if names:
                if (age(f("paused")) or 0) >= ALERT_AFTER:
                    still.append("%s (%s)" % (name, ", ".join(sorted(set(names)))))
            elif os.path.exists(f("paused")):
                os.remove(f("paused"))
            if not all_down and os.path.exists(f("outage")):
                os.remove(f("outage"))
                recovered.append(name)
                last_search = age(f("searched"))
                if search and (last_search is None or last_search >= SEARCH_COOLDOWN):
                    open(f("searched"), "w").close()
                    call(base, key, "/command", {"name": search})
        except (OSError, ValueError):  # app not running or not answering: the alerts container check reports that
            continue
    parts = (["recovered: " + " ".join(recovered)] if recovered else []) + (["paused: " + "; ".join(still)] if still else [])
    print("; ".join(parts) or "ok")


if __name__ == "__main__":
    main()

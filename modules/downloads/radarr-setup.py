#!/usr/bin/env python3
"""Radarr settings that apply sets through its API (localhost:7878). Run by user.sh after Radarr starts.

- Whitelisted hardcoded subs: adds "ESub". Indian release names end in ESub when an English subtitle track is
  included (soft subtitles); Radarr would otherwise reject them as hardcoded subtitles. Words already in the list
  are kept.

Environment: RADARR_API_KEY, and RADARR_URL for tests. Waits up to 60 s for Radarr to answer.
"""
import json
import os
import time
import urllib.request

URL = os.environ.get("RADARR_URL", "http://localhost:7878") + "/api/v3"
KEY = os.environ["RADARR_API_KEY"]
WHITELIST = ["ESub"]


def call(path, data=None, method=None):
    req = urllib.request.Request(URL + path, json.dumps(data).encode() if data is not None else None,
                                 {"X-Api-Key": KEY, "Content-Type": "application/json"}, method=method)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read() or b"null")


for attempt in range(30):
    try:
        config = call("/config/indexer")
        break
    except OSError:
        if attempt == 29:
            raise
        time.sleep(2)

words = [w.strip() for w in (config.get("whitelistedHardcodedSubs") or "").split(",") if w.strip()]
missing = [w for w in WHITELIST if w.lower() not in (x.lower() for x in words)]
if missing:
    config["whitelistedHardcodedSubs"] = ",".join(words + missing)
    call("/config/indexer/%d" % config["id"], config, "PUT")
    print("radarr: whitelisted hardcoded subs:", config["whitelistedHardcodedSubs"])

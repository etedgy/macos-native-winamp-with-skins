#!/usr/bin/env python3
"""Download classic Winamp skins (.wsz) into Resources/skins/.

Skins come from the Internet Archive "winampskins" collection, ranked by
download count. They are third-party artwork created by the community — this
script only downloads them locally for personal use; they are NOT bundled with
this repository.

Usage:
    python3 scripts/fetch_skins.py [count]      # default 100
"""
import json, os, re, sys, urllib.request, urllib.parse
from concurrent.futures import ThreadPoolExecutor

DEST = os.path.join(os.path.dirname(__file__), "..", "Resources", "skins")
WANT = int(sys.argv[1]) if len(sys.argv) > 1 else 100


def get(url):
    req = urllib.request.Request(url, headers={"User-Agent": "macos-winamp/1.0"})
    return urllib.request.urlopen(req, timeout=30).read()


def sanitize(name):
    base = re.sub(r"[^A-Za-z0-9._-]", "_", name)
    return base if base.lower().endswith(".wsz") else base + ".wsz"


def main():
    os.makedirs(DEST, exist_ok=True)
    params = urllib.parse.urlencode([
        ("q", "collection:winampskins"),
        ("fl[]", "identifier"), ("sort[]", "downloads desc"),
        ("rows", str(WANT * 2)), ("output", "json"),
    ], doseq=True)
    ids = [d["identifier"] for d in
           json.loads(get("https://archive.org/advancedsearch.php?" + params))["response"]["docs"]]
    print(f"got {len(ids)} candidates; want {WANT}")

    existing = {f.lower() for f in os.listdir(DEST) if f.lower().endswith(".wsz")}

    def fetch_one(identifier):
        try:
            meta = json.loads(get(f"https://archive.org/metadata/{identifier}"))
            wsz = [f["name"] for f in meta.get("files", []) if f["name"].lower().endswith(".wsz")]
            if not wsz:
                return None
            out = sanitize(wsz[0])
            if out.lower() in existing:
                return None
            data = get(f"https://archive.org/download/{identifier}/{urllib.parse.quote(wsz[0])}")
            if data[:2] != b"PK":
                return None
            with open(os.path.join(DEST, out), "wb") as fh:
                fh.write(data)
            return out
        except Exception:
            return None

    saved = 0
    with ThreadPoolExecutor(max_workers=16) as ex:
        for res in ex.map(fetch_one, ids):
            if res:
                saved += 1
                if saved >= WANT:
                    break
    total = len([f for f in os.listdir(DEST) if f.lower().endswith(".wsz")])
    print(f"saved {saved} new; total skins in {DEST}: {total}")


if __name__ == "__main__":
    main()

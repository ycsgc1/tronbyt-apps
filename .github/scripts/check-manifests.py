#!/usr/bin/env python3
"""Check every apps/<name>/manifest.yaml the way tronbyt/apps will.

- The category must be one of tronbyt/apps' categories.yaml (fetched live, so
  the list stays current), lowercase.
- id, fileName and packageName must match the directory, and fileName must
  exist, so the app can be copied upstream as-is.
"""
import glob
import os
import sys
import urllib.request

import yaml

CATEGORIES_URL = "https://raw.githubusercontent.com/tronbyt/apps/main/categories.yaml"
REQUIRED = ["id", "name", "summary", "desc", "author", "fileName", "packageName", "category"]


def categories():
    with urllib.request.urlopen(CATEGORIES_URL, timeout=20) as r:
        data = yaml.safe_load(r.read())
    if isinstance(data, dict):
        data = data.get("categories", data)
    return {c if isinstance(c, str) else c.get("id", c.get("name")) for c in data}


def main():
    allowed = categories()
    failures = []
    manifests = sorted(glob.glob("apps/*/manifest.yaml"))
    for path in manifests:
        name = os.path.basename(os.path.dirname(path))
        with open(path) as f:
            m = yaml.safe_load(f) or {}
        for key in REQUIRED:
            if not m.get(key):
                failures.append("%s: missing %s" % (path, key))
        cat = m.get("category")
        if cat and (cat != str(cat).lower() or cat not in allowed):
            failures.append("%s: category %r is not one of %s" % (path, cat, sorted(allowed)))
        for key, want in (("id", name), ("packageName", name), ("fileName", name + ".star")):
            if m.get(key) and m[key] != want:
                failures.append("%s: %s is %r, expected %r" % (path, key, m[key], want))
        if m.get("fileName") and not os.path.exists(os.path.join(os.path.dirname(path), m["fileName"])):
            failures.append("%s: fileName %s not found" % (path, m["fileName"]))
    for f in failures:
        print("::error::" + f)
    print("%d manifest(s) checked, %d problem(s)" % (len(manifests), len(failures)))
    sys.exit(1 if failures or not manifests else 0)


if __name__ == "__main__":
    main()

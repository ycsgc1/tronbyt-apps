#!/usr/bin/env python3
"""Log live train positions and station boards until a stop time, for replays.

    python3 -I log_trains.py OUTDIR HH:MM RAILROAD STATION [STATION ...]
    python3 -I log_trains.py logs/today 14:40 MNR 1SC 1HA

Polls RAILROAD's running trains every 10 s and the stations' boards once a
minute. Writes OUTDIR/loc.jsonl (one line per train per poll) and
OUTDIR/arr.jsonl, for test_holidaytrain.py --replay. Uses curl: Python's
own HTTP client has been seen to get cut off on /locations.
"""
import json
import subprocess
import sys
import time

BASE = "https://backend-unified.mylirr.org"
HEADERS = {
    "accept": "application/json",
    "accept-version": "3.0",
    "accept-encoding": "gzip",
    "user-agent": "holiday-train-tests/1.0",
}


def get(path):
    # Python's client gets its connection dropped on /locations; curl doesn't.
    out = subprocess.run(
        ["curl", "-s", "--compressed", "-m", "20", "-A", HEADERS["user-agent"],
         "-H", "accept: application/json", "-H", "accept-version: 3.0", BASE + path],
        capture_output=True, check=True,
    ).stdout
    return json.loads(out)


def main():
    if len(sys.argv) < 5:
        sys.exit(__doc__)
    outdir, stop_at, railroad, stations = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
    hh, mm = (int(x) for x in stop_at.split(":"))
    lt = time.localtime()
    end = time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday, hh, mm, 0, 0, 0, -1))
    last_arr = 0
    with open(f"{outdir}/loc.jsonl", "a") as loc, open(f"{outdir}/arr.jsonl", "a") as arr:
        while time.time() < end:
            t0 = time.time()
            try:
                trains = get("/locations?geometry=NONE&railroad=" + railroad)
                for t in trains:
                    loc.write(json.dumps({"poll": t0, "train": t}) + "\n")
                loc.flush()
            except Exception as e:  # keep logging through blips
                print("loc error", e, flush=True)
            if t0 - last_arr >= 60:
                last_arr = t0
                for st in stations:
                    try:
                        arr.write(json.dumps({"poll": t0, "station": st, "data": get(f"/arrivals/{st}")}) + "\n")
                    except Exception as e:
                        print("arr error", st, e, flush=True)
                arr.flush()
            time.sleep(max(1, 10 - (time.time() - t0)))
    print("done", flush=True)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Logic tests for holidaytrain.star, run under Python with stub pixlet modules.

    python3 test_holidaytrain.py                       # unit tests + live TrainTime data
    python3 test_holidaytrain.py --offline             # unit tests only (CI)
    python3 test_holidaytrain.py --replay LOGDIR NUM   # also replay a logged train

Starlark is (nearly) a Python subset, so this runs the app's own code against
real trains. It can't prove Starlark-only rules (no while, no recursion, no
** operator...); the Tronbyt server render is the final check.

A LOGDIR comes from log_trains.py: loc.jsonl (positions per poll) and
arr.jsonl (station boards once a minute). Replays use the test spot, so log
the stations around it (or edit HOME).
"""
import datetime as dt
import json
import math
import os
import subprocess
import sys
import time as pytime
import zoneinfo

HERE = os.path.dirname(os.path.abspath(__file__))
STAR = os.path.join(HERE, "..", "..", "apps", "holidaytrain", "holidaytrain.star")


# ---- pixlet stubs ------------------------------------------------------------
class Node:
    def __init__(self, kind, **kw):
        self.kind, self.kw = kind, kw


class Module:
    def __init__(self, prefix):
        self.prefix = prefix

    def __getattr__(self, name):
        if self.prefix == "render" and name == "Text":
            return lambda content=None, **kw: Node("render.Text", content=content, **kw)
        return lambda **kw: Node("%s.%s" % (self.prefix, name), **kw)


FAKE_NOW = None
HTTP_CALLS = []
POSTS = []
LIVE = {}  # url -> parsed JSON, live fetches cached for the run
REPLAY = None  # callable(url) -> parsed JSON, when replaying a log


def now_ts():
    return FAKE_NOW if FAKE_NOW is not None else pytime.time()


class Time:
    def __init__(self, d):
        self.d = d

    def in_location(self, tz):
        return Time(self.d.astimezone(zoneinfo.ZoneInfo(tz)))

    unix = property(lambda self: int(self.d.timestamp()))
    month = property(lambda self: self.d.month)
    day = property(lambda self: self.d.day)

    def format(self, layout):
        out = layout.replace("3", self.d.strftime("%I").lstrip("0"), 1).replace("04", self.d.strftime("%M"))
        return out.replace("PM", self.d.strftime("%p"))


class TimeModule:
    @staticmethod
    def now():
        return Time(dt.datetime.fromtimestamp(now_ts(), dt.timezone.utc))

    @staticmethod
    def from_timestamp(ts):
        return Time(dt.datetime.fromtimestamp(ts, dt.timezone.utc))


class Response:
    def __init__(self, data, status=200):
        self.status_code, self.data = status, data

    def json(self):
        return self.data


def curl_json(url, headers):
    # Python's urllib gets its connection dropped on /locations here; curl is fine.
    cmd = ["curl", "-s", "--compressed", "-m", "20", "-A", "holiday-train-tests/1.0"]
    for k, v in (headers or {}).items():
        cmd += ["-H", "%s: %s" % (k, v)]
    out = subprocess.run(cmd + [url], capture_output=True, check=True).stdout
    return json.loads(out)


class HttpModule:
    @staticmethod
    def get(url, headers=None, ttl_seconds=None):
        HTTP_CALLS.append(url)
        if REPLAY is not None:
            return Response(REPLAY(url))
        key = url.split("&t=")[0]
        if key not in LIVE:
            LIVE[key] = curl_json(key, headers)
        return Response(LIVE[key])

    @staticmethod
    def post(url, headers=None, json_body=None, **kw):
        POSTS.append((url, json_body))
        return Response({}, 200)


class CacheModule:
    store = {}

    @classmethod
    def get(cls, key):
        return cls.store.get(key)

    @classmethod
    def set(cls, key, value, ttl_seconds=None):
        cls.store[key] = value


class JsonModule:
    decode = staticmethod(json.loads)
    encode = staticmethod(json.dumps)


class Config:
    def __init__(self, **kw):
        self.kw = kw

    def get(self, key, default=None):
        return self.kw.get(key, default)

    def str(self, key, default=None):
        return self.kw.get(key, default)

    def bool(self, key, default=False):
        return self.kw.get(key, default) in (True, "true")


def star_type(x):
    return {list: "list", dict: "dict", str: "string", int: "int", float: "float", tuple: "tuple"}.get(type(x), "?")


G = {
    "http": HttpModule, "render": Module("render"), "schema": Module("schema"), "time": TimeModule,
    "cache": CacheModule, "json": JsonModule, "math": math, "type": star_type,
}
src = "\n".join(l for l in open(STAR).read().splitlines() if not l.startswith("load("))
exec(compile(src, STAR, "exec"), G)
main = G["main"]

# A test spot on the Harlem Line: 30% of the way from Scarsdale to Hartsdale.
_A, _B = G["STATIONS"]["1SC"], G["STATIONS"]["1HA"]
HOME = {
    "lat": "%.6f" % (_A[2] + 0.3 * (_B[2] - _A[2])),
    "lng": "%.6f" % (_A[3] + 0.3 * (_B[3] - _A[3])),
    "description": "Harlem Line between Scarsdale and Hartsdale",
}


def cfg(**kw):
    kw.setdefault("location", json.dumps(HOME))
    return Config(**kw)


# ---- helpers -----------------------------------------------------------------
FONT_W = {"tom-thumb": 4, "6x13": 6, "5x8": 5}


def frame_texts(root):
    """Distinct per-frame text lines, checking each fits the 64 px panel."""
    def walk(node, out):
        if isinstance(node, Node):
            if node.kind == "render.Text":
                content, font = node.kw["content"], node.kw["font"]
                assert len(content) * FONT_W[font] <= 65, (content, font)
                out.append(content)
            for v in node.kw.values():
                walk(v, out)
        elif isinstance(node, (list, tuple)):
            for v in node:
                walk(v, out)
        return out

    frames = root.kw["child"].kw["children"]
    seen = []
    for f in frames:
        t = walk(f, [])
        if t not in seen:
            seen.append(t)
    return seen


def spots_at(lat, lng):
    return G["home_spots"](float(lat), float(lng))


def passing(lat, lng):
    """(seconds until pass, how, train) for trains passing the spot, from live data."""
    spots = spots_at(lat, lng)
    railroad = G["STATIONS"][spots[0]["line"][0][0]][1]
    now = int(now_ts())
    out = []
    for train in G["fetch_trains"](railroad, None):
        for spot in spots:
            t, how = G["pass_estimate"](train, spot, now)
            if t is not None:
                out.append((t - now, how, train))
                break
    return sorted(out, key=lambda x: x[0])


def show(title, rows, limit=8):
    print("   %s" % title)
    for secs, how, t in rows[:limit]:
        d = t["details"]
        print("     %+6.1f min  %-9s #%-5s %-15s %s" % (secs / 60, how, t["train_num"], d.get("branch"), d.get("headsign")))


def ok(name):
    print("PASS  %s" % name)


# ---- unit tests ----------------------------------------------------------------
def test_watch_parsing():
    pw = G["parse_watch"]
    assert pw("") == [] and pw(" ; ") == []
    e = pw("Holiday Train=9230,9231,#9535@1122-0106; July 4th Train=250@0629-0706")
    assert [x["label"] for x in e] == ["Holiday Train", "July 4th Train"], e
    assert e[0]["window"] == (1122, 106) and "9231" in e[0]["cars"] and "#9535" in e[0]["cars"]
    iw = G["in_window"]
    assert iw(1225, (1122, 106)) and iw(105, (1122, 106)) and not iw(107, (1122, 106)) and iw(5, None)
    assert pw("4118;; bad=x@99")[0]["label"] == "Special Train"
    assert pw("bad=x@99") == []
    ok("watch-list parsing: cars, #train numbers, date windows")


def test_labels():
    sl, al = G["special_label"], G["attribute_label"]
    assert sl({"attributes": ["HOLIDAY_LIGHTS"]}, []) == "Holiday Train"
    assert al("PRIDE_LIGHTS") == "Pride Train" and al("INDEPENDENCE_LIGHTS") == "Independence Train"
    assert al("LIGHTS") == "Holiday Train"
    assert sl({"attributes": ["QUIET_CAR"]}, []) is None and sl({}, []) is None
    e = G["parse_watch"]("Test=#9333,4206")
    assert sl({"train_num": "9333"}, e) == "Test"
    assert sl({"train_num": "1", "consist": {"cars": [{"number": 4206}]}}, e) == "Test"
    assert sl({"train_num": "1", "consist": {"cars": [{"number": 4207}]}}, e) is None
    th = G["theme_for"]
    assert th("Holiday Train") is G["THEMES"]["holiday"] and th("Independence Train") is G["THEMES"]["usa"]
    ok("labels: TrainTime attributes, watch list, themes")


def test_home_spots():
    spots = spots_at(HOME["lat"], HOME["lng"])
    names = sorted({G["STATIONS"][s["line"][-1][0]][0] for s in spots})
    assert len(spots) == 1, names  # Harlem only
    s = spots[0]
    sc, ha = s["miles"]["1SC"], s["miles"]["1HA"]
    frac = (s["home"] - sc) / (ha - sc)
    print("     test spot: Harlem milepost %.2f, %.0f%% of the way from Scarsdale to Hartsdale" % (s["home"], frac * 100))
    assert 0.25 < frac < 0.35, frac
    assert G["nearby_stations"](spots) == ["1SC", "1HA"]
    # Bronx trunk: Harlem and New Haven trains both pass.
    bg = G["STATIONS"]["1WG"]
    assert len(spots_at(bg[2] + 0.0005, bg[3])) >= 2
    # Far from every line: nothing.
    assert spots_at(40.0, -75.5) == []
    # No location set: Harlem-125 St.
    lat, lng = G["watch_point"](Config())
    assert (lat, lng) == (G["DEFAULT_LAT"], G["DEFAULT_LNG"])
    ok("home spots from an address: right line, between the right stations")


def test_accel_and_countdown():
    at = G["accel_time"]
    assert abs(at(100, 10) - 100 / 10) < 3 and at(0, 0) == 0
    assert 30 < at(500, 0) < 45  # standing start, 500 m
    assert abs(at(2700, 27) - 100) < 1e-6
    cd = G["countdown"]
    assert [cd(s) for s in (5, 20, 21, 44, 89, 90, 149, 151)] == ["NOW!", "NOW!", "25s", "45s", "90s", "2 MIN", "2 MIN", "3 MIN"]
    ok("acceleration model and countdown text")


def test_interpolation():
    miles = {"0NY": 0.0, "0HL": 4.2, "1TK": 13.1, "1CW": 14.3, "1SC": 19.0, "0YK": 14.4}
    express = {"status": {"otp": -120}, "details": {"stops": [
        {"code": "0NY", "act_time": 1000, "sched_time": 1000},
        {"code": "0HL", "act_time": 1700, "sched_time": 1600},
        {"code": "1SC", "sched_time": 2800},
    ]}}
    # 0HL actual 1700; 1SC 2800 + 120 late = 2920; 0.682 of the way -> 2532
    assert abs(G["timetable_pass"](express, miles, 14.3) - 2532) <= 1
    hudson = {"status": {}, "details": {"stops": [{"code": "0NY", "sched_time": 1}, {"code": "0HL", "sched_time": 2}]}}
    assert G["timetable_pass"](hudson, miles, 14.3) is None
    ok("timetable interpolation with delay; no far-side stop -> not passing")


def test_notify_once_per_stage():
    global FAKE_NOW
    CacheModule.store.clear()
    POSTS.clear()
    train = {"train_num": "9535", "details": {"headsign": "North White Plains"}, "location": {"nearby": "1WG"}}
    best = {"train": train, "label": "Holiday Train", "secs": 540, "time": 2000000000, "how": "gps", "id": "MNR_X_9535"}
    mn = G["maybe_notify"]
    assert mn("http://ha/api/webhook/x", best, 600, 75, False) == 200
    assert mn("http://ha/api/webhook/x", best, 600, 75, False) == "sent"
    best["secs"] = 40
    assert mn("http://ha/api/webhook/x", best, 600, 75, False) == 200
    assert mn("http://ha/api/webhook/x", best, 600, 75, False) == "sent"
    best["secs"] = 1200
    assert mn("http://ha/api/webhook/x", best, 600, 75, False) is None
    assert [p[1]["stage"] for p in POSTS] == ["soon", "now"], POSTS
    for _, body in POSTS:
        print("     %s: %s / %s" % (body["stage"], body["title"], body["message"]))
    ok("phone alerts: one POST per train per stage")


def test_schema():
    fields = G["get_schema"]().kw["fields"]
    ids = [f.kw["id"] for f in fields]
    assert ids == ["location", "mode", "headsup_min", "alert_sec", "notify_url", "notify_min", "watch", "test_mode"], ids
    assert fields[0].kind == "schema.Location"
    ok("schema")


# ---- live tests ------------------------------------------------------------------
def test_live_spot():
    rows = passing(HOME["lat"], HOME["lng"])
    show("Trains passing the test spot (Harlem):", rows)
    assert rows and all(t["details"].get("branch") == "Harlem" for _, _, t in rows)
    # Elsewhere: a Pelham spot sees New Haven-line trains only.
    pe = G["STATIONS"]["2PH"]
    rows = passing(pe[2], pe[3])
    assert all(t["details"].get("branch") != "Harlem" for _, _, t in rows)
    ok("live: the right trains pass the spot")


def test_live_holiday_boards():
    marked = []
    for code in ("1SC", "1HA"):
        for item in G["fetch_arrivals"](code):
            if G["special_label"](item, []):
                marked.append((code, item["train_num"], item["direction"], item["attributes"]))
    print("     holiday trips on the Scarsdale / Hartsdale boards: %s" % (marked or "none right now"))
    ok("live: station boards read")


def test_live_test_mode_render():
    rows = [r for r in passing(HOME["lat"], HOME["lng"]) if 60 < r[0] <= 45 * 60]
    if not rows:
        print("SKIP  test mode: no train within 45 min right now")
        return
    out = main(cfg(test_mode=True))
    assert out != []
    for t in frame_texts(out):
        print("     heads-up frame: %s" % t)
    assert all(t[1] == "COMING YOUR WAY" for t in frame_texts(out))
    ok("test mode renders a heads-up card that fits 64 px")


# ---- replay --------------------------------------------------------------------------
def load_log(logdir):
    polls = {}
    for line in open(os.path.join(logdir, "loc.jsonl")):
        r = json.loads(line)
        polls.setdefault(r["poll"], []).append(r["train"])
    boards = []
    for line in open(os.path.join(logdir, "arr.jsonl")):
        r = json.loads(line)
        boards.append((r["poll"], r["station"], r["data"]))
    return polls, boards


def replay(logdir, train_num, observed=None):
    """Run both installs at every logged poll and report when each would show, and the phone alerts."""
    global REPLAY, FAKE_NOW
    polls, boards = load_log(logdir)
    times = sorted(polls)

    def at(url):
        t = FAKE_NOW
        if "/locations" in url:
            prior = [p for p in times if p <= t]
            return polls[prior[-1]] if prior else []
        code = url.rsplit("/", 1)[1]
        prior = [d for p, s, d in boards if s == code and p <= t]
        return prior[-1] if prior else {"arrivals": []}

    REPLAY = at
    CacheModule.store.clear()
    POSTS.clear()
    watch = "Test=#%s" % train_num
    headsup = cfg(watch=watch)
    alert = cfg(watch=watch, mode="alert", notify_url="http://ha/api/webhook/test")
    first = {}
    try:
        t = times[0]
        while t <= times[-1]:
            FAKE_NOW = t
            sent = len(POSTS)
            out = main(alert)
            if out:
                big = frame_texts(out)[0][1]
                first.setdefault("pinned", t)
                if big == "NOW!":
                    first.setdefault("NOW!", t)
                if t % 10 < 5:
                    print("     %s alert shows %s" % (fmt(t), big))
            for _, body in POSTS[sent:]:
                print("     %s phone '%s' sent, estimate %s (%s)" % (fmt(t), body["stage"], fmt(body["pass_time"]), body["estimate"]))
            if main(headsup):
                first.setdefault("headsup", t)
            t += 5
    finally:
        REPLAY = None
        FAKE_NOW = None
    print("     #%s: heads-up from %s, alert pinned from %s, NOW! from %s" % (
        train_num, fmt(first.get("headsup")), fmt(first.get("pinned")), fmt(first.get("NOW!"))))
    for _, body in POSTS:
        print("     phone %-4s at pass-%3ss: %s | %s" % (body["stage"], body["seconds"], body["title"], body["message"]))
    if observed:
        print("     observed passing ~%s" % observed)
    return first


def fmt(t):
    return pytime.strftime("%H:%M:%S", pytime.localtime(t)) if t else "-"


if __name__ == "__main__":
    args = sys.argv[1:]
    offline = "--offline" in args
    args = [a for a in args if a != "--offline"]
    for name, fn in list(globals().items()):
        if name.startswith("test_") and not (offline and name.startswith("test_live")):
            fn()
    if args[:1] == ["--replay"]:
        for num in args[2:]:
            print("REPLAY #%s from %s" % (num, args[1]))
            replay(args[1], num)

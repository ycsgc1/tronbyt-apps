"""
Applet: Holiday Train
Summary: Holiday lights train alert
Description: Tells you when a Metro-North or LIRR holiday lights train (or any train or car you list) is about to pass where you live. Trains are the ones MTA TrainTime marks with holiday lights; the pass time comes from live train positions near you and from the timetable before that. Install it twice: a heads-up card in rotation, and a takeover alert (Autopin, device interstitial) that can also send phone alerts through a Home Assistant webhook. Renders nothing when no such train is near.
Author: ycsgc1
"""

load("cache.star", "cache")
load("encoding/json.star", "json")
load("http.star", "http")
load("math.star", "math")
load("render.star", "render")
load("schema.star", "schema")
load("time.star", "time")

BASE_URL = "https://backend-unified.mylirr.org"
HEADERS = {
    "accept": "application/json",
    "accept-version": "3.0",
}
TIMEZONE = "America/New_York"

# Fetching. Arrivals and train positions are cached for a minute. While a
# watched train is within CLOSE_SEC of you, positions are refetched every
# CLOSE_POLL_SEC: the URL carries a time bucket, so the server's HTTP cache
# can't hand back an older copy.
CACHE_TTL = 60
CLOSE_SEC = 300
CLOSE_POLL_SEC = 10

# TrainTime marks decorated trips with trip attributes (HOLIDAY_LIGHTS in
# 2026). Any attribute containing one of these words counts.
ATTRIBUTE_WORDS = ["LIGHTS", "HOLIDAY"]

# Where you watch from, when the Location setting is empty: Harlem-125 St,
# where Hudson, Harlem and New Haven line trains all pass.
DEFAULT_LAT = 40.80516
DEFAULT_LNG = -73.93915

# Your spot counts on every line within this distance of it, plus any line
# within SPOT_EXTRA_M of the nearest one (shared track, junctions).
SPOT_MAX_M = 3000.0
SPOT_EXTRA_M = 150.0

# Local flat projection, metres per degree at about 41 N. Good to a few metres
# over the few kilometres that matter here.
LAT_M = 110574.0
LNG_M = 84047.0
M_PER_MI = 1609.344
MPH_MS = 0.44704

# Position timing. A GPS fix counts if it's GPS_MAX_AGE fresh, a signal fix
# (block entry, no speed) if SIGNAL_MAX_AGE; either must be within
# FIX_MAX_OFF_M of the line. Fixes are used within FIX_RANGE_M of your spot
# (further out the timetable is as good). Signal trains are assumed to run at
# SIGNAL_SPEED_MS (the 2026 holiday set averaged 24-36 m/s between signals).
# Below MOVING_MS a GPS train is standing; it's assumed to leave after
# STANDING_SEC and accelerate at ACCEL_MS2 up to LINE_SPEED_MS.
GPS_MAX_AGE = 60
SIGNAL_MAX_AGE = 900
FIX_MAX_OFF_M = 300.0
FIX_RANGE_M = 4000.0
SIGNAL_SPEED_MS = 25.0
MOVING_MS = 2.0
STANDING_SEC = 20
ACCEL_MS2 = 0.8
LINE_SPEED_MS = 27.0
SLOW_MS = 11.0
STATION_ZONE_M = 600.0

# Keep the alert up this long after the estimated pass time.
AFTER_SEC = 60

# Below this many seconds the alert says NOW!
NOW_SEC = 20

DEFAULT_MODE = "headsup"
DEFAULT_HEADSUP_MIN = "45"
DEFAULT_ALERT_SEC = "60"
DEFAULT_NOTIFY_MIN = "10"

# The server checks the interstitial after each rotation app, so allow one
# app's display time for that.
CHECK_LAG_SEC = 15

THEMES = {
    "holiday": {
        "bulbs": ["#ff1a1a", "#1fd11f", "#ffbf00", "#1a75ff", "#ff66cc"],
        "label": "#ffbf00",
    },
    "usa": {
        "bulbs": ["#ff1a1a", "#ffffff", "#1a4dff"],
        "label": "#ff3333",
    },
    "other": {
        "bulbs": ["#ff1a1a", "#ff9900", "#ffee00", "#1fd11f", "#1a75ff", "#9933ff"],
        "label": "#ffffff",
    },
}

# Alert: 24 frames x 125 ms = a 3 s loop, destination for the first half, train
# number and pass time for the second. Heads-up: each footer line for 1.5 s.
FRAMES = 24
FRAME_MS = 125
HEADSUP_FOOTER_FRAMES = 12
WIDTH_CHARS = 16  # tom-thumb is 4 px per character on a 64 px panel

def main(config):
    now = time.now().in_location(TIMEZONE)
    test_mode = config.bool("test_mode", False)
    today = now.month * 100 + now.day
    entries = [e for e in parse_watch(config.str("watch", "")) if in_window(today, e["window"])]

    lat, lng = watch_point(config)
    spots = home_spots(lat, lng)
    if not spots:
        return []
    railroad = STATIONS[spots[0]["line"][0][0]][1]

    mode = config.str("mode", DEFAULT_MODE)
    alert_lead = int(config.str("alert_sec", DEFAULT_ALERT_SEC))
    if mode == "alert":
        lead = alert_lead + CHECK_LAG_SEC
    else:
        lead = int(config.str("headsup_min", DEFAULT_HEADSUP_MIN)) * 60
    notify_url = config.str("notify_url", "").strip()
    notify_soon = int(config.str("notify_min", DEFAULT_NOTIFY_MIN)) * 60
    horizon = max(lead, notify_soon if notify_url else 0)

    best = find_best(now.unix, spots, railroad, entries, test_mode, horizon, None)
    if best != None and best["secs"] < CLOSE_SEC:
        # Close: look again with fresh positions.
        bucket = now.unix // CLOSE_POLL_SEC
        best = find_best(now.unix, spots, railroad, entries, test_mode, horizon, bucket) or best

    if best == None:
        return []

    status = None
    if notify_url.startswith("http"):
        status = maybe_notify(notify_url, best, notify_soon, alert_lead + CHECK_LAG_SEC, test_mode)

    if best["secs"] > lead:
        return []
    if mode == "alert":
        return render_alert(best, test_mode, status)
    return render_headsup(best, test_mode, status)

def find_best(now, spots, railroad, entries, test_mode, horizon, bucket):
    """The watched train passing your spot soonest (from AFTER_SEC ago to horizon ahead)."""

    # Trips marked in the arrivals boards of the stations around you, by train
    # ID. These cover trains that haven't left their terminal yet.
    marked = {}
    upcoming = {}
    for code in nearby_stations(spots):
        for item in fetch_arrivals(code):
            label = special_label(item, entries)
            if label == None and test_mode:
                label = "Holiday Train"
            if label == None:
                continue
            tid = item.get("train_id")
            marked[tid] = label
            if item.get("time"):
                upcoming.setdefault(tid, {"item": item, "label": label, "times": {}})
                upcoming[tid]["times"][code] = int(item["time"])

    best = None
    seen = {}
    for train in fetch_trains(railroad, bucket):
        tid = train.get("train_id")
        seen[tid] = True
        if (train.get("status") or {}).get("canceled"):
            continue
        label = special_label(train, entries) or marked.get(tid)
        if label == None and test_mode:
            label = "Holiday Train"
        if label == None:
            continue
        for spot in spots:
            t, how = pass_estimate(train, spot, now)
            if t == None:
                continue
            best = better(best, {"train": train, "label": label, "secs": t - now, "time": t, "how": how, "id": tid}, horizon)
            break

    # Marked trips that aren't running yet: use their times at your stations.
    for tid, info in upcoming.items():
        if tid in seen:
            continue
        t = arrival_estimate(info["times"], spots)
        if t == None:
            continue
        item = info["item"]
        train = {
            "train_id": tid,
            "train_num": item.get("train_num"),
            "details": {"headsign": STATIONS.get((item.get("stops") or [""])[-1], [""])[0], "direction": item.get("direction")},
        }
        best = better(best, {"train": train, "label": info["label"], "secs": t - now, "time": t, "how": "board", "id": tid}, horizon)
    return best

def better(best, cand, horizon):
    if cand["secs"] < -AFTER_SEC or cand["secs"] > horizon:
        return best
    if best == None or cand["secs"] < best["secs"]:
        return cand
    return best

# ---- where you are ----------------------------------------------------------

def watch_point(config):
    raw = config.get("location")
    if raw:
        loc = json.decode(raw)
        if type(loc) == "dict" and loc.get("lat") and loc.get("lng"):
            return float(loc["lat"]), float(loc["lng"])
    return DEFAULT_LAT, DEFAULT_LNG

def home_spots(lat, lng):
    """Your milepost on every line that runs past you.

    Each entry: the line (ordered stations), miles by station code, and your
    milepost on it. Lines that share track near you each get an entry.
    """
    found = []
    nearest = None
    for line in LINES:
        along, off2 = project_on_line(line, lat, lng)
        if along == None:
            continue
        found.append((off2, line, along))
        if nearest == None or off2 < nearest:
            nearest = off2
    if nearest == None or nearest > SPOT_MAX_M * SPOT_MAX_M:
        return []
    limit = math.sqrt(nearest) + SPOT_EXTRA_M
    spots = []
    for off2, line, along in found:
        if off2 <= limit * limit:
            spots.append({"line": line, "miles": {code: m for code, m in line}, "home": along})
    return spots

def project_on_line(line, lat, lng):
    """(milepost of the closest point, squared distance in m^2) on the line's station-to-station chords."""
    px, py = lng * LNG_M, lat * LAT_M
    best_off2 = None
    best_along = None
    for i in range(len(line) - 1):
        a = STATIONS.get(line[i][0])
        b = STATIONS.get(line[i + 1][0])
        if a == None or b == None:
            continue
        ax, ay = a[3] * LNG_M, a[2] * LAT_M
        dx, dy = b[3] * LNG_M - ax, b[2] * LAT_M - ay
        seg2 = dx * dx + dy * dy
        t = 0.0
        if seg2 > 0:
            t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / seg2))
        ex, ey = ax + t * dx - px, ay + t * dy - py
        off2 = ex * ex + ey * ey
        if best_off2 == None or off2 < best_off2:
            best_off2 = off2
            best_along = line[i][1] + t * (line[i + 1][1] - line[i][1])
    return best_along, best_off2

def nearby_stations(spots):
    """The station on each side of you on the first line: their boards list trains stopping near you."""
    line = spots[0]["line"]
    home = spots[0]["home"]
    before = None
    after = None
    for code, m in line:
        if m <= home:
            before = code
        elif after == None:
            after = code
    return [c for c in [before, after] if c != None]

# ---- data -------------------------------------------------------------------

def fetch_json(url):
    resp = http.get(url, headers = HEADERS, ttl_seconds = CACHE_TTL)
    if resp.status_code != 200:
        print("TrainTime returned %d for %s" % (resp.status_code, url))
        return None
    return resp.json()

def fetch_trains(railroad, bucket):
    url = BASE_URL + "/locations?geometry=NONE&railroad=" + railroad
    if bucket != None:
        url += "&t=%d" % bucket
    data = fetch_json(url)
    if type(data) != "list":
        return []
    return data

def fetch_arrivals(code):
    data = fetch_json(BASE_URL + "/arrivals/" + code)
    if type(data) != "dict":
        return []
    return data.get("arrivals") or []

# ---- which trains -----------------------------------------------------------

def special_label(item, entries):
    """A label if this train (a position record or a board entry) is one to watch, else None."""
    for attr in item.get("attributes") or []:
        upper = str(attr).upper()
        for word in ATTRIBUTE_WORDS:
            if word in upper:
                return attribute_label(upper)
    if not entries:
        return None
    keys = ["#" + str(item.get("train_num", ""))]
    for car in (item.get("consist") or {}).get("cars") or []:
        if car.get("number") != None:
            keys.append(str(int(car["number"])))
    for entry in entries:
        for key in keys:
            if key in entry["cars"]:
                return entry["label"]
    return None

def attribute_label(attr):
    """HOLIDAY_LIGHTS -> Holiday Train; PRIDE_LIGHTS -> Pride Train."""
    words = [w for w in attr.split("_") if w and w != "LIGHTS"]
    if not words:
        return "Holiday Train"
    return " ".join([w.capitalize() for w in words]) + " Train"

def parse_watch(text):
    """Label=car,car,#train@MMDD-MMDD entries separated by ';' (dates optional)."""
    entries = []
    for chunk in text.split(";"):
        if not chunk.strip():
            continue
        label, eq, rest = chunk.partition("=")
        if not eq:
            label, rest = "Special Train", chunk
        cars_text, at, window_text = rest.partition("@")
        window = None
        if at:
            start, dash, end = window_text.partition("-")
            start, end = parse_mmdd(start), parse_mmdd(end)
            if dash and start != None and end != None:
                window = (start, end)
        cars = {}
        for car in cars_text.split(","):
            car = car.strip()
            if car.startswith("#") and car[1:].isdigit():
                cars["#" + car[1:]] = True
            elif car.isdigit():
                cars[str(int(car))] = True
        if cars:
            entries.append({"label": label.strip() or "Special Train", "cars": cars, "window": window})
    return entries

def parse_mmdd(text):
    text = text.strip()
    if len(text) != 4 or not text.isdigit():
        return None
    return int(text.lstrip("0") or "0")

def in_window(today, window):
    if window == None:
        return True
    start, end = window
    if start <= end:
        return start <= today and today <= end
    return today >= start or today <= end

# ---- when it passes ---------------------------------------------------------

def pass_estimate(train, spot, now):
    """(unix time the train passes your spot, "gps" or "timetable"), or (None, None) if it doesn't pass."""
    t = timetable_pass(train, spot["miles"], spot["home"])
    if t == None:
        return None, None
    g, how = fix_pass(train, spot, now)
    if g != None:
        return g, how
    return t, "timetable"

def stop_time(stop, delay, prefer_departure):
    """Best-known time at a stop: actual or predicted, else schedule plus the train's delay."""
    keys = ["act_depart_time", "act_time", "act_arrive_time"] if prefer_departure else ["act_arrive_time", "act_time", "act_depart_time"]
    for key in keys:
        if stop.get(key):
            return int(stop[key])
    if stop.get("sched_time"):
        return int(stop["sched_time"]) + delay
    return None

def bracket(stops, miles, home):
    """Indexes of the train's stops on this line nearest your spot on each side, or None."""
    before = None
    after = None
    for i, stop in enumerate(stops):
        m = miles.get(stop.get("code"))
        if m == None:
            continue
        if m <= home and (before == None or m > before[0]):
            before = (m, i)
        if m > home and (after == None or m < after[0]):
            after = (m, i)
    if before == None or after == None:
        return None
    return before, after

def timetable_pass(train, miles, home):
    """Time the train passes milepost home, interpolated by mileage between its stops; None if it doesn't pass.

    It needs a stop on this line on each side of the spot, with every stop in
    between on this line too; otherwise the train takes another route between
    the two (LIRR Babylon trains via Valley Stream vs the Main Line).
    """
    details = train.get("details") or {}
    otp = (train.get("status") or {}).get("otp")

    # Negative otp means the train is running that many seconds late.
    delay = -int(otp) if otp != None and otp < 0 else 0

    stops = details.get("stops") or []
    sides = bracket(stops, miles, home)
    if sides == None:
        return None
    before, after = sides
    first, second = (before, after) if before[1] < after[1] else (after, before)
    for stop in stops[first[1] + 1:second[1]]:
        if stop.get("code") not in miles:
            return None

    t_first = stop_time(stops[first[1]], delay, True)
    t_second = stop_time(stops[second[1]], delay, False)
    if t_first == None or t_second == None:
        return None
    frac = (home - first[0]) / (second[0] - first[0])
    return int(t_first + frac * (t_second - t_first))

def fix_pass(train, spot, now):
    """(pass time, how) from the train's latest position fix, or (None, None) when there isn't a usable one.

    TrainTime positions come from onboard GPS (with speed, every ~10 s) or,
    for trains without it (the M8 holiday set, most of the LIRR), from track
    signals: when the train's head entered a signal block, without speed.

    how: "gps" or "signal" for a firm estimate; "dwell" while a station stop
    before you is still to come; "standing" while the train stands short of
    you and its leaving time is unknown.
    """
    loc = train.get("location") or {}
    source = loc.get("source")
    if source not in ("GPS", "SIGNAL") or loc.get("latitude") == None or loc.get("longitude") == None or not loc.get("timestamp"):
        return None, None
    gps = source == "GPS"
    ts = int(loc["timestamp"])
    if now - ts > (GPS_MAX_AGE if gps else SIGNAL_MAX_AGE):
        return None, None
    along, off2 = project_on_line(spot["line"], float(loc["latitude"]), float(loc["longitude"]))
    if along == None or off2 > FIX_MAX_OFF_M * FIX_MAX_OFF_M:
        return None, None

    details = train.get("details") or {}
    sign = 1 if details.get("direction") == "E" else -1
    to_go = (spot["home"] - along) * sign * M_PER_MI
    if to_go > FIX_RANGE_M:
        return None, None
    speed = (loc.get("speed") or 0) * MPH_MS if gps else SIGNAL_SPEED_MS
    block = (loc.get("nearby") or "").rstrip("*")

    if to_go <= 0:
        # Already past: when it crossed.
        return int(ts + to_go / max(speed, SLOW_MS)), source.lower()

    # A station the train calls at before reaching you. Trains stand a few
    # hundred metres from the station's map point, and TrainTime's "departed"
    # flag can come before a GPS train has even stopped, so the app remembers
    # seeing the train stand there and trusts that instead. For signal trains
    # the flag and the position come from the same track circuits.
    for stop in details.get("stops") or []:
        code = stop.get("code")
        m = spot["miles"].get(code)
        if m == None:
            continue
        ahead = (m - along) * sign * M_PER_MI
        if ahead <= -STATION_ZONE_M or ahead >= to_go:
            continue
        status = stop.get("stop_status")
        key = "stood/%s/%s" % (train.get("train_id"), code)
        if gps:
            standing = speed < MOVING_MS and ahead < STATION_ZONE_M
        else:
            standing = block == code and status == "BERTHED"
        if standing:
            cache.set(key, str(ts), ttl_seconds = 3600)
            if gps:
                return int(max(now, ts + STANDING_SEC) + accel_time(to_go, 0.0)), "standing"
            return int(now + accel_time(to_go, 0.0)), "standing"
        left = cache.get(key) != None or (status == "DEPARTED" and ahead < 0 and (not gps or speed >= SLOW_MS))
        if left:
            if not gps and block == code:
                # Pulled out of the station's block area just now.
                dep = stop.get("act_depart_time")
                t0 = max(ts, int(dep)) if dep else now
                return int(max(t0 + accel_time(to_go, 0.0), now + min(to_go, 400.0) / SIGNAL_SPEED_MS)), "signal"
            continue

        # Still to stop there: no earlier than the timetable, and only after
        # getting there, standing, and starting again.
        leave = max(now, ts + max(ahead, 0) / max(speed, SLOW_MS)) + STANDING_SEC
        t = timetable_pass(train, spot["miles"], spot["home"])
        return int(max(t or 0, leave + accel_time(to_go - max(ahead, 0), 0.0))), "dwell"

    if not gps:
        # Between stations: the head entered this block at ts.
        eta = ts + to_go / SIGNAL_SPEED_MS
        if eta < now:
            # Overdue: slower than assumed, so it's close.
            eta = now + min(to_go, 400.0) / SIGNAL_SPEED_MS
        return int(eta), "signal"
    if speed < MOVING_MS:
        # Standing at a signal short of you.
        return int(max(now, ts + STANDING_SEC) + accel_time(to_go, 0.0)), "standing"
    if speed < SLOW_MS:
        # Slow: most likely pulling away, so allow for it speeding up.
        return int(ts + accel_time(to_go, speed)), "gps"
    return int(ts + to_go / speed), "gps"

def accel_time(dist, speed):
    """Seconds to cover dist metres from speed, accelerating up to line speed."""
    if speed >= LINE_SPEED_MS:
        return dist / speed
    ramp = (LINE_SPEED_MS * LINE_SPEED_MS - speed * speed) / (2 * ACCEL_MS2)
    if dist <= ramp:
        return (math.sqrt(speed * speed + 2 * ACCEL_MS2 * dist) - speed) / ACCEL_MS2
    return (LINE_SPEED_MS - speed) / ACCEL_MS2 + (dist - ramp) / LINE_SPEED_MS

def arrival_estimate(times, spots):
    """Pass time for a trip only seen on station boards: interpolate between the two stations around you."""
    line = spots[0]["line"]
    home = spots[0]["home"]
    miles = spots[0]["miles"]
    known = [(miles[c], t) for c, t in times.items() if c in miles]
    if not known:
        return None
    if len(known) == 1:
        return known[0][1]
    (m1, t1), (m2, t2) = known[0], known[1]
    if m1 == m2:
        return t1
    frac = max(0.0, min(1.0, (home - m1) / (m2 - m1)))
    return int(t1 + frac * (t2 - t1))

# ---- phone alerts -----------------------------------------------------------

def maybe_notify(url, best, soon_sec, now_sec, test_mode):
    """POST to a webhook once per train per stage: "soon" from soon_sec out, "now" from now_sec out.

    Returns the HTTP status (or "sent" if already sent) for the test-mode
    display, or None when no stage applies.
    """
    secs = best["secs"]
    stage = None
    if secs <= now_sec and secs >= -AFTER_SEC // 2:
        stage = "now"
    elif soon_sec > 0 and secs <= soon_sec and secs > now_sec:
        stage = "soon"
    if stage == None:
        return None
    key = "notified/%s/%s" % (best["id"], stage)
    if cache.get(key) != None:
        return "sent"

    train = best["train"]
    details = train.get("details") or {}
    clock = time.from_timestamp(best["time"]).in_location(TIMEZONE).format("3:04 PM")
    dest = details.get("headsign") or "?"
    near = near_station(train)
    if stage == "soon":
        title = "%s in %d min" % (best["label"], max(1, (secs + 30) // 60))
        message = "#%s to %s passes you about %s." % (train.get("train_num", "?"), dest, clock)
        if near:
            message += " Now near %s." % near
    else:
        title = "%s: look now!" % best["label"]
        if best["how"] in ("dwell", "standing") and near:
            message = "#%s to %s is stopping at %s and passes you when it leaves, about %s." % (train.get("train_num", "?"), dest, near, clock)
        elif secs > 0:
            message = "#%s to %s passes you in about %d seconds." % (train.get("train_num", "?"), dest, max(5, (secs + 2) // 5 * 5))
        else:
            message = "#%s to %s is passing you now." % (train.get("train_num", "?"), dest)
    if test_mode:
        title = "TEST: " + title

    # Mark it sent before posting. pixlet gives every request 5 s and a
    # timeout fails the whole render, which would take the alert down with
    # it; marked first, only this one render can fail, and the next one (about
    # 15 s later) skips the post and shows the alert. The cost is that one
    # phone alert.
    cache.set(key, "1", ttl_seconds = 6 * 3600)
    resp = http.post(url, headers = {"Content-Type": "application/json"}, json_body = {
        "stage": stage,
        "title": title,
        "message": message,
        "label": best["label"],
        "train": train.get("train_num"),
        "train_id": best["id"],
        "destination": dest,
        "pass_time": best["time"],
        "pass_clock": clock,
        "seconds": secs,
        "near": near,
        "estimate": best["how"],
        "test": test_mode,
    })
    if resp.status_code >= 300:
        print("Webhook returned %d" % resp.status_code)
    return resp.status_code

# ---- display ----------------------------------------------------------------

def theme_for(label):
    label = label.lower()
    for word in ["july", "independ", "america", "usa", "250"]:
        if word in label:
            return THEMES["usa"]
    for word in ["holiday", "christmas", "xmas", "hanukkah", "lights", "festive"]:
        if word in label:
            return THEMES["holiday"]
    return THEMES["other"]

def fit(text):
    return text if len(text) <= WIDTH_CHARS else text[:WIDTH_CHARS]

# Applied in order, only until the text fits.
ABBREVIATIONS = [
    ("HARLEM VALLEY-WINGDALE", "WINGDALE"),
    ("NORTH WHITE PLAINS", "N WHT PLAINS"),
    ("GRAND CENTRAL", "GRAND CTRL"),
    ("STATION", "STA"),
    ("BRIDGE", "BR"),
    ("AVENUE", "AV"),
    ("STREET", "ST"),
    ("HEIGHTS", "HTS"),
    ("MOUNT ", "MT "),
    ("NORTH ", "N "),
    ("SOUTH ", "S "),
    ("EAST ", "E "),
    ("WEST ", "W "),
    (" WEST", " W"),
    (" EAST", " E"),
]

def abbreviate(text):
    text = text.upper()
    for long, short in ABBREVIATIONS:
        if len(text) <= WIDTH_CHARS:
            break
        text = text.replace(long, short)
    return fit(text)

def near_station(train):
    """Name of the station the train is at or near, if TrainTime says."""
    code = ((train.get("location") or {}).get("nearby") or "").rstrip("*")
    for candidate in [code, code[:3], code[:2]]:
        if candidate in STATIONS:
            return STATIONS[candidate][0]
    return None

def where(train):
    """AT WOODLAWN when TrainTime places the train in a station's block, else NEAR WOODLAWN."""
    near = near_station(train)
    if near == None:
        return None
    code = ((train.get("location") or {}).get("nearby") or "").rstrip("*")
    return abbreviate(("AT " if code in STATIONS else "NEAR ") + near)

def countdown(secs):
    if secs <= NOW_SEC:
        return "NOW!"
    if secs < 90:
        return "%ds" % ((secs + 4) // 5 * 5)
    return "%d MIN" % ((secs + 30) // 60)

def render_alert(alert, test_mode, status):
    theme = theme_for(alert["label"])
    train = alert["train"]
    details = train.get("details") or {}
    clock = time.from_timestamp(alert["time"]).in_location(TIMEZONE)
    if test_mode:
        info = "T #%s %s" % (train.get("train_num", "?"), status if status != None else alert["how"][:3].upper())
    else:
        info = "#%s %s" % (train.get("train_num", "?"), clock.format("3:04PM"))

    big = countdown(alert["secs"])
    if alert["how"] == "standing":
        # Standing short of you: when it leaves is anyone's guess.
        big = "SOON"
        info = where(train) or info

    lines = {
        "label": fit(alert["label"].upper()),
        "dest": abbreviate("TO " + (details.get("headsign") or "Train")),
        "info": fit(info),
        "big": big,
    }
    return render.Root(
        delay = FRAME_MS,
        child = render.Animation(
            children = [render_frame(theme, lines, i) for i in range(FRAMES)],
        ),
    )

def render_frame(theme, lines, i):
    blink_on = (i // 3) % 2 == 0
    if lines["big"] == "NOW!":
        # Passing now: blink hard.
        big = place(9, 13, render.Text("NOW!", font = "6x13", color = "#ffffff") if blink_on else render.Box(width = 1, height = 1))
    else:
        color = "#ffffff" if blink_on else theme["bulbs"][0]
        big = place(9, 13, render.Text(lines["big"], font = "6x13", color = color))

    return render.Stack(
        children = [
            lights(theme["bulbs"], i // 2),
            place(3, 6, render.Text(lines["label"], font = "tom-thumb", color = theme["label"])),
            big,
            place(23, 6, render.Text(lines["dest"] if i < FRAMES // 2 else lines["info"], font = "tom-thumb", color = "#bbbbbb")),
        ],
    )

def render_headsup(alert, test_mode, status):
    """A calm rotation card: the train is on its way and roughly when it passes."""
    theme = theme_for(alert["label"])
    train = alert["train"]
    details = train.get("details") or {}
    secs = alert["secs"]
    clock = time.from_timestamp(alert["time"]).in_location(TIMEZONE)

    footers = [abbreviate("TO " + (details.get("headsign") or "Train"))]
    if secs > 60:
        footers.append("IN %d MIN" % ((secs + 30) // 60))
    near = near_station(train)
    if near:
        footers.append(abbreviate("NEAR " + near))
    if test_mode:
        footers.append(fit("TEST #%s %s" % (train.get("train_num", "?"), status if status != None else alert["how"][:3].upper())))

    label = fit(alert["label"].upper())
    when = "PASSING NOW" if secs <= 60 else clock.format("3:04 PM")
    frames = []
    for i in range(HEADSUP_FOOTER_FRAMES * len(footers)):
        frames.append(render.Stack(
            children = [
                lights(theme["bulbs"], i // 4),
                place(3, 6, render.Text(label, font = "tom-thumb", color = theme["label"])),
                place(9, 6, render.Text("COMING YOUR WAY", font = "tom-thumb", color = "#ffffff")),
                place(15, 8, render.Text(when, font = "5x8", color = "#ffffff")),
                place(24, 6, render.Text(footers[i // HEADSUP_FOOTER_FRAMES], font = "tom-thumb", color = "#bbbbbb")),
            ],
        ))
    return render.Root(delay = FRAME_MS, child = render.Animation(children = frames))

def lights(palette, shift):
    """Strings of 2x2 lights along the top and bottom edges, chasing opposite ways."""
    return render.Column(
        children = [
            bulb_row(palette, shift),
            render.Box(width = 64, height = 28),
            bulb_row(palette, -shift),
        ],
    )

def bulb_row(palette, shift):
    bulbs = []
    for k in range(16):
        bulbs.append(render.Box(width = 2, height = 2, color = palette[(k + shift) % len(palette)]))
        bulbs.append(render.Box(width = 2, height = 2))
    return render.Row(children = bulbs)

def place(y, height, child):
    return render.Padding(
        pad = (0, y, 0, 0),
        child = render.Box(width = 64, height = height, child = child),
    )

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Location(
                id = "location",
                name = "Where you watch from",
                desc = "Your address. The app finds the nearest Metro-North or LIRR track.",
                icon = "locationDot",
            ),
            schema.Dropdown(
                id = "mode",
                name = "Mode",
                desc = "Heads-up: a rotation card while the train is on its way (Autopin off). Alert: takes over just before it passes (Autopin on, set as the device's interstitial app).",
                icon = "bell",
                default = DEFAULT_MODE,
                options = [
                    schema.Option(display = "Heads-up card", value = "headsup"),
                    schema.Option(display = "Takeover alert", value = "alert"),
                ],
            ),
            schema.Dropdown(
                id = "headsup_min",
                name = "Heads-up from",
                desc = "Heads-up mode: show the card from this long before the train passes you.",
                icon = "clock",
                default = DEFAULT_HEADSUP_MIN,
                options = [schema.Option(display = "%s minutes" % m, value = m) for m in ["15", "30", "45", "60", "90"]],
            ),
            schema.Dropdown(
                id = "alert_sec",
                name = "Alert at",
                desc = "Alert mode: take over (and send the phone's look-now alert) this long before the train passes you.",
                icon = "stopwatch",
                default = DEFAULT_ALERT_SEC,
                options = [schema.Option(display = d, value = v) for d, v in [("30 seconds", "30"), ("45 seconds", "45"), ("1 minute", "60"), ("90 seconds", "90"), ("2 minutes", "120"), ("3 minutes", "180")]],
            ),
            schema.Text(
                id = "notify_url",
                name = "Phone alerts: webhook",
                desc = "Optional. A Home Assistant webhook URL to POST alerts to. Set it on the alert install only.",
                icon = "mobileScreen",
                default = "",
            ),
            schema.Dropdown(
                id = "notify_min",
                name = "Phone early warning",
                desc = "Send an early phone alert this long before the train passes you.",
                icon = "hourglassHalf",
                default = DEFAULT_NOTIFY_MIN,
                options = [schema.Option(display = "Off", value = "0")] + [schema.Option(display = "%s minutes" % m, value = m) for m in ["5", "10", "15", "20", "30"]],
            ),
            schema.Text(
                id = "watch",
                name = "Also watch",
                desc = "Optional, for other special trains: Label=car,car,#train@MMDD-MMDD; ... (dates optional, #1234 is a train number).",
                icon = "gift",
                default = "",
            ),
            schema.Toggle(
                id = "test_mode",
                name = "Test mode",
                desc = "Treat every train passing you as a holiday train, to check the display and phone alerts.",
                icon = "vial",
                default = False,
            ),
        ],
    )

# BEGIN GENERATED by build_lines.py from MTA GTFS; don't edit by hand.

# One list per route shape: (station code, miles along the track).
LINES = [
    # MNR Harlem: Grand Central - Wassaic
    [("0NY", 0.0), ("0HL", 4.11), ("1ML", 6.04), ("1TR", 7.77), ("1FO", 8.85), ("1BG", 9.38), ("1WG", 10.45), ("1WN", 11.69), ("1WF", 12.51), ("1MW", 13.0), ("1FW", 14.2), ("1BX", 15.12), ("1TK", 15.86), ("1CW", 16.69), ("1SC", 18.87), ("1HA", 20.47), ("1WP", 22.41), ("1NW", 23.61), ("1VA", 25.27), ("1MP", 27.25), ("1HN", 28.14), ("1PV", 30.43), ("1CQ", 32.29), ("1MK", 36.5), ("1BH", 39.09), ("1KA", 41.1), ("1GO", 43.58), ("1PY", 46.06), ("1CF", 47.63), ("1BW", 51.82), ("1BR", 53.14), ("1PA", 60.08), ("1PW", 63.72), ("1AT", 65.81), ("1WI", 69.05), ("1DO", 76.49), ("1TM", 79.43), ("1WA", 82.01)],
    # MNR New Haven: Grand Central - New Haven-State St
    [("0NY", 0.0), ("0HL", 4.11), ("1ML", 6.04), ("1TR", 7.77), ("1FO", 8.85), ("1BG", 9.38), ("1WG", 10.45), ("1WN", 11.69), ("1WF", 12.55), ("2ME", 13.85), ("2PH", 15.02), ("2NR", 16.56), ("2LA", 18.54), ("2MA", 20.42), ("2HS", 22.06), ("2RY", 24.04), ("2PC", 25.48), ("2GN", 28.12), ("2CC", 29.63), ("2RS", 30.17), ("2OG", 31.35), ("2SM", 32.9), ("2NO", 36.09), ("2DA", 37.56), ("2RO", 39.0), ("2SN", 41.0), ("2EN", 42.02), ("2WP", 44.04), ("2GF", 47.04), ("2SP", 48.69), ("2FF", 50.47), ("2FM", 52.22), ("2BP", 55.4), ("2SR", 58.87), ("2MI", 63.26), ("2WH", 69.38), ("2NH", 71.94), ("2SS", 72.63)],
    # MNR Danbury: Grand Central - Danbury
    [("0NY", 0.0), ("0HL", 4.11), ("1ML", 6.04), ("1TR", 7.77), ("1FO", 8.85), ("1BG", 9.38), ("1WG", 10.45), ("1WN", 11.69), ("1WF", 12.55), ("2ME", 13.85), ("2PH", 15.02), ("2NR", 16.56), ("2LA", 18.54), ("2MA", 20.42), ("2HS", 22.06), ("2RY", 24.04), ("2PC", 25.48), ("2GN", 28.12), ("2CC", 29.63), ("2RS", 30.17), ("2OG", 31.35), ("2SM", 32.9), ("2NO", 36.09), ("2DA", 37.56), ("2RO", 39.0), ("2SN", 41.0), ("4M7", 44.87), ("4WI", 48.55), ("4CA", 50.07), ("4BV", 53.97), ("4RD", 58.43), ("4BE", 62.24), ("4DN", 64.52)],
    # MNR Hudson: Grand Central - Poughkeepsie
    [("0NY", 0.0), ("0HL", 4.11), ("0YS", 5.83), ("0HI", 6.61), ("0MH", 8.03), ("0UH", 8.69), ("0MB", 9.64), ("0DV", 10.28), ("0RV", 12.15), ("0LU", 13.69), ("0YK", 14.45), ("0GD", 15.5), ("0GY", 17.14), ("0HS", 18.64), ("0DF", 19.95), ("0AR", 20.91), ("0IV", 21.89), ("0TT", 24.45), ("0PM", 25.77), ("0SB", 28.61), ("0OS", 30.14), ("0HM", 32.48), ("0CT", 37.52), ("0PE", 40.59), ("0MN", 45.35), ("0GA", 49.07), ("0CS", 51.64), ("0BK", 54.37), ("0BC", 58.14), ("0NM", 64.42), ("0PO", 72.74)],
    # MNR New Canaan: Grand Central - New Canaan
    [("0NY", 0.0), ("0HL", 4.11), ("1ML", 6.04), ("1TR", 7.77), ("1FO", 8.85), ("1BG", 9.38), ("1WG", 10.45), ("1WN", 11.69), ("1WF", 12.55), ("2ME", 13.85), ("2PH", 15.02), ("2NR", 16.56), ("2LA", 18.54), ("2MA", 20.42), ("2HS", 22.06), ("2RY", 24.04), ("2PC", 25.48), ("2GN", 28.12), ("2CC", 29.63), ("2RS", 30.17), ("2OG", 31.35), ("2SM", 32.9), ("3GB", 35.13), ("3SP", 35.94), ("3SD", 36.41), ("3TH", 38.67), ("3NC", 40.8)],
    # MNR Waterbury: Stamford - Waterbury
    [("2SM", 0.0), ("2FM", 17.89), ("2BP", 20.64), ("2SR", 23.72), ("5DB", 32.74), ("5AN", 34.44), ("5SY", 37.98), ("5BF", 41.24), ("5NG", 44.91), ("5WB", 48.96)],
    # LIRR Montauk Branch: Hunterspoint Avenue - Montauk
    [("HPA", 0.0), ("WDD", 2.51), ("FHL", 6.1), ("KGN", 7.11), ("JAM", 8.63), ("SAB", 11.47), ("LTN", 13.19), ("ROS", 14.04), ("VSM", 15.71), ("LYN", 17.26), ("RVC", 18.83), ("BWN", 20.9), ("FPT", 22.2), ("MRK", 23.91), ("BMR", 25.1), ("WGH", 26.19), ("SFD", 27.37), ("MQA", 28.3), ("MPK", 29.05), ("AVL", 30.86), ("CPG", 32.01), ("LHT", 33.62), ("BTA", 36.14), ("BSR", 40.16), ("ISP", 42.65), ("GRV", 44.73), ("ODL", 46.88), ("SVL", 49.31), ("PGE", 53.38), ("BPT", 57.23), ("MSY", 61.84), ("SPK", 70.84), ("WHN", 73.85), ("HBY", 81.41), ("SHN", 88.71), ("BHN", 93.96), ("EHN", 100.4), ("AGT", 103.77), ("MTK", 115.16)],
    # LIRR Montauk Branch: Penn Station - Montauk
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("HIL", 12.98), ("HOL", 13.54), ("QVG", 15.2), ("EMT", 15.8), ("BRS", 16.29), ("FPK", 16.85), ("NHP", 18.25), ("MAV", 19.26), ("MIN", 20.45), ("CPL", 22.49), ("WBY", 23.46), ("HVL", 26.61), ("BPG", 29.62), ("BTA", 38.79), ("BSR", 42.81), ("ISP", 45.3), ("GRV", 47.38), ("ODL", 49.53), ("SVL", 51.96), ("PGE", 56.03), ("BPT", 59.89), ("MSY", 64.49), ("SPK", 73.49), ("WHN", 76.5), ("HBY", 84.07), ("SHN", 91.36), ("BHN", 96.61), ("EHN", 103.05), ("AGT", 106.43), ("MTK", 117.81)],
    # LIRR Montauk Branch: Penn Station - Speonk
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("LMR", 14.24), ("LTN", 15.08), ("ROS", 15.96), ("VSM", 17.62), ("LYN", 19.18), ("RVC", 20.74), ("BWN", 22.81), ("FPT", 24.11), ("MRK", 25.83), ("BMR", 27.02), ("WGH", 28.1), ("SFD", 29.29), ("MQA", 30.21), ("MPK", 30.96), ("AVL", 32.77), ("CPG", 33.92), ("LHT", 35.53), ("BTA", 38.05), ("BSR", 42.07), ("ISP", 44.56), ("GRV", 46.64), ("ODL", 48.79), ("SVL", 51.22), ("PGE", 55.29), ("BPT", 59.15), ("MSY", 63.75), ("SPK", 72.75)],
    # LIRR Port Jefferson Branch: Penn Station - Port Jefferson
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("HIL", 12.98), ("HOL", 13.54), ("QVG", 15.2), ("EMT", 15.8), ("BRS", 16.29), ("FPK", 16.85), ("NHP", 18.25), ("MAV", 19.26), ("MIN", 20.45), ("CPL", 22.49), ("WBY", 23.46), ("HVL", 26.61), ("SYT", 31.09), ("CSH", 33.9), ("HUN", 36.67), ("GWN", 39.34), ("NPT", 41.39), ("KPK", 45.17), ("STN", 49.02), ("SJM", 51.72), ("BK", 54.97), ("PJN", 59.37)],
    # LIRR Ronkonkoma Branch: Penn Station - Ronkonkoma
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("HIL", 12.98), ("HOL", 13.54), ("QVG", 15.2), ("EMT", 15.8), ("BRS", 16.29), ("FPK", 16.85), ("NHP", 18.25), ("MAV", 19.26), ("MIN", 20.45), ("CPL", 22.49), ("WBY", 23.46), ("HVL", 26.61), ("BPG", 29.62), ("FMD", 32.15), ("PLN", 34.42), ("WYD", 36.69), ("DPK", 40.22), ("BWD", 42.95), ("CI", 45.61), ("RON", 50.38)],
    # LIRR Oyster Bay Branch: Penn Station - Oyster Bay
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("HIL", 12.98), ("HOL", 13.54), ("QVG", 15.2), ("EMT", 15.8), ("BRS", 16.29), ("FPK", 16.85), ("NHP", 18.25), ("MAV", 19.26), ("MIN", 20.45), ("EWN", 21.69), ("ABT", 22.81), ("RSN", 24.08), ("GVL", 26.16), ("GHD", 27.3), ("SCF", 28.71), ("GST", 29.19), ("GCV", 29.82), ("LVL", 30.94), ("OBY", 34.8)],
    # LIRR Babylon Branch: Penn Station - Babylon
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("SAB", 14.07), ("LTN", 15.79), ("ROS", 16.65), ("VSM", 18.31), ("LYN", 19.87), ("RVC", 21.43), ("BWN", 23.5), ("FPT", 24.8), ("MRK", 26.52), ("BMR", 27.71), ("WGH", 28.79), ("SFD", 29.98), ("MQA", 30.9), ("MPK", 31.65), ("AVL", 33.46), ("CPG", 34.61), ("LHT", 36.22), ("BTA", 38.7)],
    # LIRR Ronkonkoma Branch: Grand Central - Ronkonkoma
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("HIL", 12.56), ("HOL", 13.12), ("QVG", 14.78), ("EMT", 15.38), ("BRS", 15.87), ("FPK", 16.43), ("NHP", 17.83), ("MAV", 18.84), ("MIN", 20.03), ("CPL", 22.07), ("WBY", 23.04), ("HVL", 26.19), ("BPG", 29.2), ("FMD", 31.73), ("PLN", 34.0), ("WYD", 36.27), ("DPK", 39.8), ("BWD", 42.53), ("CI", 45.19), ("RON", 49.96)],
    # LIRR Ronkonkoma Branch: Atlantic Terminal - Ronkonkoma
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.09), ("HIL", 10.84), ("HOL", 11.4), ("QVG", 13.07), ("EMT", 13.67), ("BRS", 14.15), ("FPK", 14.72), ("NHP", 16.11), ("MAV", 17.13), ("MIN", 18.31), ("CPL", 20.36), ("WBY", 21.33), ("HVL", 24.48), ("BPG", 27.49), ("FMD", 30.02), ("PLN", 32.29), ("WYD", 34.56), ("DPK", 38.09), ("BWD", 40.81), ("CI", 43.48), ("RON", 48.25)],
    # LIRR Babylon Branch: Grand Central - Babylon
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("SAB", 13.65), ("LTN", 15.37), ("ROS", 16.23), ("VSM", 17.89), ("LYN", 19.44), ("RVC", 21.01), ("BWN", 23.08), ("FPT", 24.38), ("MRK", 26.1), ("BMR", 27.29), ("WGH", 28.37), ("SFD", 29.56), ("MQA", 30.48), ("MPK", 31.23), ("AVL", 33.04), ("CPG", 34.19), ("LHT", 35.8), ("BTA", 38.28)],
    # LIRR Babylon Branch: Atlantic Terminal - Babylon
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.1), ("SAB", 11.94), ("LTN", 13.66), ("ROS", 14.51), ("VSM", 16.18), ("LYN", 17.73), ("RVC", 19.3), ("BWN", 21.36), ("FPT", 22.67), ("MRK", 24.38), ("BMR", 25.57), ("WGH", 26.66), ("SFD", 27.84), ("MQA", 28.76), ("MPK", 29.52), ("AVL", 31.33), ("CPG", 32.48), ("LHT", 34.09), ("BTA", 36.57)],
    # LIRR Port Jefferson Branch: Grand Central - Huntington
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("HIL", 12.56), ("HOL", 13.12), ("QVG", 14.78), ("EMT", 15.38), ("BRS", 15.87), ("FPK", 16.43), ("NHP", 17.83), ("MAV", 18.84), ("MIN", 20.03), ("CPL", 22.07), ("WBY", 23.04), ("HVL", 26.19), ("SYT", 30.67), ("CSH", 33.48), ("HUN", 36.21)],
    # LIRR Port Jefferson Branch: Atlantic Terminal - Huntington
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.09), ("HIL", 10.84), ("HOL", 11.4), ("QVG", 13.07), ("EMT", 13.67), ("BRS", 14.15), ("FPK", 14.72), ("NHP", 16.11), ("MAV", 17.13), ("MIN", 18.31), ("CPL", 20.36), ("WBY", 21.33), ("HVL", 24.48), ("SYT", 28.96), ("CSH", 31.77), ("HUN", 34.49)],
    # LIRR Hempstead Branch: Penn Station - Hempstead
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("HIL", 12.98), ("HOL", 13.54), ("QVG", 15.2), ("EMT", 15.8), ("BRS", 16.29), ("FPK", 16.85), ("SMR", 18.2), ("NBD", 19.15), ("GCY", 20.32), ("CLP", 21.01), ("HEM", 21.62)],
    # LIRR Far Rockaway Branch: Penn Station - Far Rockaway
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("LMR", 14.24), ("LTN", 15.08), ("ROS", 15.96), ("VSM", 17.62), ("GBN", 18.56), ("HWT", 19.49), ("WMR", 20.08), ("CHT", 20.99), ("LCE", 21.66), ("IWD", 22.16), ("FRY", 22.55)],
    # LIRR Long Beach Branch: Penn Station - Long Beach
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("LMR", 14.24), ("LTN", 15.08), ("ROS", 15.96), ("VSM", 17.62), ("LYN", 19.18), ("CAV", 20.05), ("ERY", 20.57), ("ODE", 21.13), ("IPK", 23.57), ("LBH", 24.52)],
    # LIRR Long Beach Branch: Penn Station - Long Beach
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("SAB", 14.07), ("LTN", 15.79), ("ROS", 16.65), ("VSM", 18.31), ("LYN", 19.87), ("CAV", 20.74), ("ERY", 21.26), ("ODE", 21.82), ("IPK", 24.25), ("LBH", 25.21)],
    # LIRR Port Washington Branch: Penn Station - Port Washington
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("SSM", 8.65), ("FLS", 9.4), ("MHL", 10.35), ("BDY", 11.02), ("ADL", 11.64), ("BSD", 12.63), ("DGL", 13.85), ("LNK", 14.52), ("GNK", 15.68), ("MHT", 17.21), ("PDM", 18.29), ("PWS", 19.78)],
    # LIRR Hempstead Branch: Grand Central - Hempstead
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("HIL", 12.56), ("HOL", 13.12), ("QVG", 14.78), ("EMT", 15.38), ("BRS", 15.87), ("FPK", 16.43), ("SMR", 17.78), ("NBD", 18.73), ("GCY", 19.9), ("CLP", 20.59), ("HEM", 21.2)],
    # LIRR Babylon Branch: Grand Central - Wantagh
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("LMR", 13.82), ("LTN", 14.66), ("ROS", 15.54), ("VSM", 17.2), ("LYN", 18.76), ("RVC", 20.32), ("BWN", 22.39), ("FPT", 23.69), ("MRK", 25.41), ("BMR", 26.6), ("WGH", 27.63)],
    # LIRR West Hempstead Branch: Penn Station - West Hempstead
    [("NYK", 0.0), ("LIC", 1.99), ("HPA", 2.57), ("WDD", 5.11), ("FHL", 8.7), ("KGN", 9.71), ("JAM", 11.23), ("SAB", 14.07), ("LTN", 15.79), ("ROS", 16.65), ("VSM", 18.31), ("WWD", 19.76), ("MVN", 20.57), ("LVW", 21.71), ("HGN", 22.41), ("WHD", 22.94)],
    # LIRR Far Rockaway Branch: Grand Central - Far Rockaway
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("LMR", 13.82), ("LTN", 14.66), ("ROS", 15.54), ("VSM", 17.2), ("GBN", 18.14), ("HWT", 19.07), ("WMR", 19.66), ("CHT", 20.57), ("LCE", 21.24), ("IWD", 21.74), ("FRY", 22.13)],
    # LIRR Far Rockaway Branch: Grand Central - Far Rockaway
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("SAB", 13.65), ("LTN", 15.37), ("ROS", 16.23), ("VSM", 17.89), ("GBN", 18.83), ("HWT", 19.76), ("WMR", 20.34), ("CHT", 21.25), ("LCE", 21.93), ("IWD", 22.43), ("FRY", 22.82)],
    # LIRR Hempstead Branch: Atlantic Terminal - Hempstead
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.09), ("HIL", 10.84), ("HOL", 11.4), ("QVG", 13.07), ("EMT", 13.67), ("BRS", 14.15), ("FPK", 14.72), ("SMR", 16.06), ("NBD", 17.02), ("GCY", 18.19), ("CLP", 18.88), ("HEM", 19.49)],
    # LIRR Long Beach Branch: Grand Central - Long Beach
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("LMR", 13.82), ("LTN", 14.66), ("ROS", 15.54), ("VSM", 17.2), ("LYN", 18.76), ("CAV", 19.63), ("ERY", 20.15), ("ODE", 20.71), ("IPK", 23.15), ("LBH", 24.1)],
    # LIRR Far Rockaway Branch: Atlantic Terminal - Far Rockaway
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.1), ("LMR", 12.1), ("LTN", 12.94), ("ROS", 13.83), ("VSM", 15.49), ("GBN", 16.42), ("HWT", 17.36), ("WMR", 17.94), ("CHT", 18.85), ("LCE", 19.53), ("IWD", 20.02), ("FRY", 20.42)],
    # LIRR Far Rockaway Branch: Atlantic Terminal - Far Rockaway
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.1), ("SAB", 11.94), ("LTN", 13.66), ("ROS", 14.51), ("VSM", 16.18), ("GBN", 17.12), ("HWT", 18.05), ("WMR", 18.63), ("CHT", 19.54), ("LCE", 20.22), ("IWD", 20.71), ("FRY", 21.11)],
    # LIRR Long Beach Branch: Atlantic Terminal - Long Beach
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.1), ("LMR", 12.1), ("LTN", 12.94), ("ROS", 13.83), ("VSM", 15.49), ("LYN", 17.04), ("CAV", 17.92), ("ERY", 18.44), ("ODE", 19.0), ("IPK", 21.43), ("LBH", 22.38)],
    # LIRR West Hempstead Branch: Grand Central - West Hempstead
    [("GCT", 0.0), ("WDD", 4.54), ("FHL", 8.28), ("KGN", 9.29), ("JAM", 10.81), ("SAB", 13.65), ("LTN", 15.37), ("ROS", 16.23), ("VSM", 17.89), ("WWD", 19.34), ("MVN", 20.15), ("LVW", 21.29), ("HGN", 21.99), ("WHD", 22.52)],
    # LIRR Port Washington Branch: Grand Central - Port Washington
    [("GCT", 0.0), ("WDD", 4.54), ("SSM", 8.16), ("FLS", 8.91), ("MHL", 9.86), ("BDY", 10.53), ("ADL", 11.16), ("BSD", 12.14), ("DGL", 13.37), ("LNK", 14.04), ("GNK", 15.19), ("MHT", 16.72), ("PDM", 17.81), ("PWS", 19.29)],
    # LIRR West Hempstead Branch: Atlantic Terminal - West Hempstead
    [("ATL", 0.0), ("NAV", 1.48), ("ENY", 3.87), ("JAM", 9.1), ("SAB", 11.94), ("LTN", 13.66), ("ROS", 14.51), ("VSM", 16.18), ("WWD", 17.63), ("MVN", 18.44), ("LVW", 19.58), ("HGN", 20.28), ("WHD", 20.81)],
    # LIRR Greenport Service: Ronkonkoma - Greenport
    [("RON", 0.0), ("MFD", 5.62), ("YPK", 13.17), ("RHD", 24.86), ("MAK", 33.87), ("SHD", 41.55), ("GPT", 45.71)],
]

# Station code: (name, railroad, latitude, longitude).
STATIONS = {
    "ABT": ("Albertson", "LIRR", 40.77206, -73.64169),
    "AGT": ("Amagansett", "LIRR", 40.98004, -72.13233),
    "AVL": ("Amityville", "LIRR", 40.68025, -73.42031),
    "ATL": ("Atlantic Terminal", "LIRR", 40.68360, -73.97567),
    "ADL": ("Auburndale", "LIRR", 40.76144, -73.78996),
    "BTA": ("Babylon", "LIRR", 40.70069, -73.32406),
    "BWN": ("Baldwin", "LIRR", 40.65673, -73.60716),
    "BSR": ("Bay Shore", "LIRR", 40.72443, -73.25408),
    "BSD": ("Bayside", "LIRR", 40.76315, -73.77125),
    "BRS": ("Bellerose", "LIRR", 40.72220, -73.71665),
    "BMR": ("Bellmore", "LIRR", 40.66880, -73.52886),
    "BPT": ("Bellport", "LIRR", 40.77374, -72.94397),
    "BRT": ("Belmont Park", "LIRR", 40.71369, -73.72830),
    "BPG": ("Bethpage", "LIRR", 40.74304, -73.48344),
    "BWD": ("Brentwood", "LIRR", 40.78083, -73.24361),
    "BHN": ("Bridgehampton", "LIRR", 40.93898, -72.31005),
    "BDY": ("Broadway", "LIRR", 40.76165, -73.80177),
    "CPL": ("Carle Place", "LIRR", 40.74921, -73.60365),
    "CHT": ("Cedarhurst", "LIRR", 40.62217, -73.72618),
    "CI": ("Central Islip", "LIRR", 40.79185, -73.19486),
    "CAV": ("Centre Avenue", "LIRR", 40.64832, -73.66397),
    "CSH": ("Cold Spring Harbor", "LIRR", 40.83564, -73.45109),
    "CPG": ("Copiague", "LIRR", 40.68102, -73.39834),
    "CLP": ("Country Life Press", "LIRR", 40.72146, -73.62967),
    "DPK": ("Deer Park", "LIRR", 40.76948, -73.29356),
    "DGL": ("Douglaston", "LIRR", 40.76807, -73.74941),
    "EHN": ("East Hampton", "LIRR", 40.96509, -72.19324),
    "ENY": ("East New York", "LIRR", 40.67581, -73.90281),
    "ERY": ("East Rockaway", "LIRR", 40.64221, -73.65822),
    "EWN": ("East Williston", "LIRR", 40.75602, -73.63941),
    "EMT": ("Elmont-UBS Arena", "LIRR", 40.72007, -73.72555),
    "FRY": ("Far Rockaway", "LIRR", 40.60914, -73.75054),
    "FMD": ("Farmingdale", "LIRR", 40.73592, -73.44124),
    "FPK": ("Floral Park", "LIRR", 40.72464, -73.70640),
    "FLS": ("Flushing Main Street", "LIRR", 40.75789, -73.83135),
    "FHL": ("Forest Hills", "LIRR", 40.71958, -73.84481),
    "FPT": ("Freeport", "LIRR", 40.65746, -73.58232),
    "GCY": ("Garden City", "LIRR", 40.72310, -73.64036),
    "GBN": ("Gibson", "LIRR", 40.64925, -73.70183),
    "GCV": ("Glen Cove", "LIRR", 40.86583, -73.61617),
    "GHD": ("Glen Head", "LIRR", 40.83223, -73.62612),
    "GST": ("Glen Street", "LIRR", 40.85798, -73.62122),
    "GCT": ("Grand Central", "LIRR", 40.75516, -73.97545),
    "GNK": ("Great Neck", "LIRR", 40.78722, -73.72610),
    "GRV": ("Great River", "LIRR", 40.74044, -73.17020),
    "GWN": ("Greenlawn", "LIRR", 40.86867, -73.36285),
    "GPT": ("Greenport", "LIRR", 41.09971, -72.36310),
    "GVL": ("Greenvale", "LIRR", 40.81572, -73.62687),
    "HBY": ("Hampton Bays", "LIRR", 40.87661, -72.52395),
    "HEM": ("Hempstead", "LIRR", 40.71330, -73.62503),
    "HGN": ("Hempstead Gardens", "LIRR", 40.69491, -73.64621),
    "HWT": ("Hewlett", "LIRR", 40.63676, -73.70514),
    "HVL": ("Hicksville", "LIRR", 40.76717, -73.52853),
    "HIL": ("Hillside Facility", "LIRR", 40.70774, -73.77696),
    "HOL": ("Hollis", "LIRR", 40.71018, -73.76675),
    "HPA": ("Hunterspoint Avenue", "LIRR", 40.74239, -73.94679),
    "HUN": ("Huntington", "LIRR", 40.85301, -73.40953),
    "IWD": ("Inwood", "LIRR", 40.61229, -73.74418),
    "IPK": ("Island Park", "LIRR", 40.60130, -73.65474),
    "ISP": ("Islip", "LIRR", 40.73583, -73.20932),
    "JAM": ("Jamaica", "LIRR", 40.69961, -73.80853),
    "KGN": ("Kew Gardens", "LIRR", 40.70965, -73.83089),
    "KPK": ("Kings Park", "LIRR", 40.88367, -73.25625),
    "LVW": ("Lakeview", "LIRR", 40.68586, -73.65214),
    "LTN": ("Laurelton", "LIRR", 40.66848, -73.75175),
    "LCE": ("Lawrence", "LIRR", 40.61573, -73.73590),
    "LHT": ("Lindenhurst", "LIRR", 40.68827, -73.36921),
    "LNK": ("Little Neck", "LIRR", 40.77504, -73.74065),
    "LMR": ("Locust Manor", "LIRR", 40.67514, -73.76504),
    "LVL": ("Locust Valley", "LIRR", 40.87447, -73.59830),
    "LBH": ("Long Beach", "LIRR", 40.59018, -73.66482),
    "LIC": ("Long Island City", "LIRR", 40.74134, -73.95764),
    "LYN": ("Lynbrook", "LIRR", 40.65606, -73.67607),
    "MVN": ("Malverne", "LIRR", 40.67548, -73.66886),
    "MHT": ("Manhasset", "LIRR", 40.79672, -73.69990),
    "MQA": ("Massapequa", "LIRR", 40.67693, -73.46906),
    "MPK": ("Massapequa Park", "LIRR", 40.67786, -73.45474),
    "MSY": ("Mastic-Shirley", "LIRR", 40.79899, -72.86442),
    "MAK": ("Mattituck", "LIRR", 40.99179, -72.53606),
    "MFD": ("Medford", "LIRR", 40.81740, -72.99891),
    "MAV": ("Merillon Avenue", "LIRR", 40.73517, -73.66252),
    "MRK": ("Merrick", "LIRR", 40.66380, -73.55062),
    "SSM": ("Mets-Willets Point", "LIRR", 40.75240, -73.84370),
    "MIN": ("Mineola", "LIRR", 40.74035, -73.64086),
    "MTK": ("Montauk", "LIRR", 41.04711, -71.95388),
    "MHL": ("Murray Hill", "LIRR", 40.76271, -73.81454),
    "NBD": ("Nassau Boulevard", "LIRR", 40.72296, -73.66270),
    "NHP": ("New Hyde Park", "LIRR", 40.73076, -73.68096),
    "NPT": ("Northport", "LIRR", 40.88065, -73.32849),
    "NAV": ("Nostrand Avenue", "LIRR", 40.67839, -73.94822),
    "ODL": ("Oakdale", "LIRR", 40.74343, -73.13244),
    "ODE": ("Oceanside", "LIRR", 40.63472, -73.65467),
    "OBY": ("Oyster Bay", "LIRR", 40.87534, -73.53403),
    "PGE": ("Patchogue", "LIRR", 40.76188, -73.01574),
    "NYK": ("Penn Station", "LIRR", 40.75059, -73.99358),
    "PLN": ("Pinelawn", "LIRR", 40.74536, -73.39960),
    "PDM": ("Plandome", "LIRR", 40.81070, -73.69521),
    "PJN": ("Port Jefferson", "LIRR", 40.93455, -73.05250),
    "PWS": ("Port Washington", "LIRR", 40.82904, -73.68740),
    "QVG": ("Queens Village", "LIRR", 40.71746, -73.73646),
    "RHD": ("Riverhead", "LIRR", 40.91984, -72.66691),
    "RVC": ("Rockville Centre", "LIRR", 40.65832, -73.64655),
    "RON": ("Ronkonkoma", "LIRR", 40.80809, -73.10594),
    "ROS": ("Rosedale", "LIRR", 40.66595, -73.73555),
    "RSN": ("Roslyn", "LIRR", 40.79048, -73.64326),
    "SVL": ("Sayville", "LIRR", 40.74035, -73.08646),
    "SCF": ("Sea Cliff", "LIRR", 40.85237, -73.62542),
    "SFD": ("Seaford", "LIRR", 40.67572, -73.48657),
    "STN": ("Smithtown", "LIRR", 40.85655, -73.19803),
    "SHN": ("Southampton", "LIRR", 40.89472, -72.39012),
    "SHD": ("Southold", "LIRR", 41.06632, -72.42788),
    "SPK": ("Speonk", "LIRR", 40.82132, -72.70526),
    "SAB": ("St. Albans", "LIRR", 40.69118, -73.76551),
    "SJM": ("St. James", "LIRR", 40.88217, -73.15951),
    "SMR": ("Stewart Manor", "LIRR", 40.72303, -73.68102),
    "BK": ("Stony Brook", "LIRR", 40.92032, -73.12855),
    "SYT": ("Syosset", "LIRR", 40.82486, -73.50045),
    "VSM": ("Valley Stream", "LIRR", 40.66152, -73.70476),
    "WGH": ("Wantagh", "LIRR", 40.67299, -73.50896),
    "WHD": ("West Hempstead", "LIRR", 40.70196, -73.64164),
    "WBY": ("Westbury", "LIRR", 40.75345, -73.58587),
    "WHN": ("Westhampton", "LIRR", 40.83031, -72.65032),
    "WWD": ("Westwood", "LIRR", 40.66837, -73.68121),
    "WMR": ("Woodmere", "LIRR", 40.63134, -73.71372),
    "WDD": ("Woodside", "LIRR", 40.74585, -73.90298),
    "WYD": ("Wyandanch", "LIRR", 40.75480, -73.35807),
    "YPK": ("Yaphank-BNL", "LIRR", 40.84927, -72.86447),
    "5AN": ("Ansonia", "MNR", 41.34416, -73.07989),
    "1AT": ("Appalachian Trail", "MNR", 41.59287, -73.58803),
    "0AR": ("Ardsley-on-Hudson", "MNR", 41.02620, -73.87654),
    "0BC": ("Beacon", "MNR", 41.50401, -73.98453),
    "5BF": ("Beacon Falls", "MNR", 41.44175, -73.06359),
    "1BH": ("Bedford Hills", "MNR", 41.23732, -73.69994),
    "4BE": ("Bethel", "MNR", 41.37622, -73.41817),
    "1BG": ("Botanical Garden", "MNR", 40.86655, -73.88311),
    "4BV": ("Branchville", "MNR", 41.26763, -73.44142),
    "0BK": ("Breakneck Ridge", "MNR", 41.45018, -73.98245),
    "1BW": ("Brewster", "MNR", 41.39447, -73.61980),
    "2BP": ("Bridgeport", "MNR", 41.17868, -73.18708),
    "1BX": ("Bronxville", "MNR", 40.93978, -73.83521),
    "4CA": ("Cannondale", "MNR", 41.21662, -73.42670),
    "1CQ": ("Chappaqua", "MNR", 41.15801, -73.77488),
    "0CS": ("Cold Spring", "MNR", 41.41528, -73.95809),
    "0CT": ("Cortlandt", "MNR", 41.24626, -73.92188),
    "2CC": ("Cos Cob", "MNR", 41.03017, -73.59831),
    "1CW": ("Crestwood", "MNR", 40.95900, -73.82056),
    "1CF": ("Croton Falls", "MNR", 41.34772, -73.66227),
    "0HM": ("Croton-Harmon", "MNR", 41.18990, -73.88239),
    "4DN": ("Danbury", "MNR", 41.39615, -73.44879),
    "2DA": ("Darien", "MNR", 41.07691, -73.47297),
    "5DB": ("Derby-Shelton", "MNR", 41.31972, -73.08355),
    "0DF": ("Dobbs Ferry", "MNR", 41.01246, -73.87949),
    "1DO": ("Dover Plains", "MNR", 41.74040, -73.57650),
    "2EN": ("East Norwalk", "MNR", 41.10400, -73.40459),
    "2FF": ("Fairfield", "MNR", 41.14308, -73.25774),
    "2FM": ("Fairfield-Black Rock", "MNR", 41.16100, -73.23434),
    "1FW": ("Fleetwood", "MNR", 40.92699, -73.83948),
    "1FO": ("Fordham", "MNR", 40.86150, -73.89058),
    "0GA": ("Garrison", "MNR", 41.38178, -73.94720),
    "3GB": ("Glenbrook", "MNR", 41.07055, -73.52002),
    "0GD": ("Glenwood", "MNR", 40.95050, -73.89906),
    "1GO": ("Goldens Bridge", "MNR", 41.29434, -73.67766),
    "0NY": ("Grand Central", "MNR", 40.75300, -73.97706),
    "2GF": ("Green's Farms", "MNR", 41.12226, -73.31541),
    "2GN": ("Greenwich", "MNR", 41.02128, -73.62462),
    "0GY": ("Greystone", "MNR", 40.97270, -73.88907),
    "1WI": ("Harlem Valley-Wingdale", "MNR", 41.63752, -73.57145),
    "0HL": ("Harlem-125 St", "MNR", 40.80516, -73.93915),
    "2HS": ("Harrison", "MNR", 40.96943, -73.71296),
    "1HA": ("Hartsdale", "MNR", 41.01033, -73.79641),
    "0HS": ("Hastings-on-Hudson", "MNR", 40.99411, -73.88451),
    "1HN": ("Hawthorne", "MNR", 41.10858, -73.79625),
    "0HI": ("Highbridge Yard", "MNR", 40.83590, -73.93150),
    "0IV": ("Irvington", "MNR", 41.03999, -73.87308),
    "1KA": ("Katonah", "MNR", 41.25955, -73.68416),
    "2LA": ("Larchmont", "MNR", 40.93339, -73.75979),
    "0LU": ("Ludlow", "MNR", 40.92497, -73.90461),
    "2MA": ("Mamaroneck", "MNR", 40.95406, -73.73613),
    "0MN": ("Manitou", "MNR", 41.33260, -73.97043),
    "0MB": ("Marble Hill", "MNR", 40.87433, -73.91094),
    "1ML": ("Melrose", "MNR", 40.82576, -73.91523),
    "4M7": ("Merritt 7", "MNR", 41.14662, -73.42786),
    "2MI": ("Milford", "MNR", 41.22323, -73.05765),
    "0MH": ("Morris Heights", "MNR", 40.85425, -73.91958),
    "1MK": ("Mt Kisco", "MNR", 41.20824, -73.72978),
    "1MP": ("Mt Pleasant", "MNR", 41.09588, -73.79382),
    "2ME": ("Mt Vernon East ", "MNR", 40.91216, -73.83218),
    "1MW": ("Mt Vernon West", "MNR", 40.91214, -73.85113),
    "5NG": ("Naugatuck", "MNR", 41.49420, -73.05266),
    "3NC": ("New Canaan", "MNR", 41.14630, -73.49563),
    "0NM": ("New Hamburg", "MNR", 41.58745, -73.94723),
    "2NH": ("New Haven", "MNR", 41.29650, -72.92829),
    "2SS": ("New Haven-State St", "MNR", 41.30498, -72.92175),
    "2NR": ("New Rochelle", "MNR", 40.91161, -73.78381),
    "2NO": ("Noroton Heights", "MNR", 41.06904, -73.49788),
    "1NW": ("North White Plains", "MNR", 41.04981, -73.77314),
    "2OG": ("Old Greenwich", "MNR", 41.03382, -73.56586),
    "0OS": ("Ossining", "MNR", 41.15766, -73.86928),
    "1PA": ("Patterson", "MNR", 41.51183, -73.60458),
    "1PW": ("Pawling", "MNR", 41.56421, -73.60052),
    "0PE": ("Peekskill", "MNR", 41.28596, -73.93042),
    "2PH": ("Pelham", "MNR", 40.91032, -73.81024),
    "0PM": ("Philipse Manor", "MNR", 41.09492, -73.86975),
    "1PV": ("Pleasantville", "MNR", 41.13522, -73.79266),
    "2PC": ("Port Chester", "MNR", 41.00073, -73.66470),
    "0PO": ("Poughkeepsie", "MNR", 41.70584, -73.93795),
    "1PY": ("Purdy's", "MNR", 41.32578, -73.65906),
    "4RD": ("Redding", "MNR", 41.32568, -73.43380),
    "0RV": ("Riverdale", "MNR", 40.90398, -73.91413),
    "2RS": ("Riverside", "MNR", 41.03168, -73.58817),
    "2RO": ("Rowayton", "MNR", 41.07746, -73.44553),
    "2RY": ("Rye", "MNR", 40.98592, -73.68255),
    "0SB": ("Scarborough", "MNR", 41.13576, -73.86616),
    "1SC": ("Scarsdale", "MNR", 40.98917, -73.80863),
    "5SY": ("Seymour", "MNR", 41.39514, -73.07250),
    "2SN": ("South Norwalk", "MNR", 41.09673, -73.42113),
    "1BR": ("Southeast", "MNR", 41.41320, -73.62379),
    "2SP": ("Southport", "MNR", 41.13484, -73.28897),
    "3SD": ("Springdale", "MNR", 41.08876, -73.51783),
    "3SP": ("Springdale MW Facility", "MNR", 41.08215, -73.51968),
    "0DV": ("Spuyten Duyvil", "MNR", 40.87824, -73.92145),
    "2SM": ("Stamford", "MNR", 41.04661, -73.54285),
    "2SR": ("Stratford", "MNR", 41.19425, -73.13153),
    "3TH": ("Talmadge Hill", "MNR", 41.11601, -73.49815),
    "0TT": ("Tarrytown", "MNR", 41.07647, -73.86456),
    "1TM": ("Tenmile River", "MNR", 41.77994, -73.55820),
    "1TR": ("Tremont", "MNR", 40.84730, -73.89955),
    "1TK": ("Tuckahoe", "MNR", 40.94939, -73.83017),
    "0UH": ("University Heights", "MNR", 40.86225, -73.91312),
    "1VA": ("Valhalla", "MNR", 41.07282, -73.77260),
    "1WF": ("Wakefield", "MNR", 40.90594, -73.85568),
    "1WA": ("Wassaic", "MNR", 41.81472, -73.56220),
    "5WB": ("Waterbury", "MNR", 41.55273, -73.04613),
    "2WH": ("West Haven", "MNR", 41.27142, -72.96349),
    "2WP": ("Westport", "MNR", 41.11893, -73.37141),
    "1WP": ("White Plains", "MNR", 41.03259, -73.77521),
    "1WG": ("Williams Bridge", "MNR", 40.87857, -73.87106),
    "4WI": ("Wilton", "MNR", 41.19620, -73.43243),
    "1WN": ("Woodlawn", "MNR", 40.89536, -73.86292),
    "0YS": ("Yankees-E 153 St", "MNR", 40.82530, -73.92990),
    "0YK": ("Yonkers", "MNR", 40.93579, -73.90267),
}

# END GENERATED

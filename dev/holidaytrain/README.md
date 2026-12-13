# Holiday Train: development

| File | What it is |
|---|---|
| `test_holidaytrain.py` | Runs `apps/holidaytrain/holidaytrain.star` as Python with stub pixlet modules: unit tests, live tests against TrainTime, and log replays. |
| `log_trains.py` | Logs live positions and station boards, for replays. |
| `build_lines.py` | Regenerates the station tables (codes, names, coordinates, track miles) at the bottom of the app from MTA GTFS. |

Starlark is nearly a Python subset, so the tests exercise the app's real
logic. They can't prove Starlark-only rules (no `while`, no recursion, no
`**`, no `try`); CI's `pixlet check` and the Tronbyt server's render are the
final word.

## Tests

```bash
python3 test_holidaytrain.py             # unit + live
python3 test_holidaytrain.py --offline   # unit only (what CI runs)
```

The live tests fetch with curl. Python's own HTTP client has been seen to get
cut off on the large `/locations` response behind some proxies.

## Replays

Log a stretch of real trains, then run both installs (heads-up and alert)
over it at 5-second steps, with phone posts recorded instead of sent:

```bash
python3 log_trains.py logs/today 14:40 MNR 1SC 1HA     # until 14:40
python3 test_holidaytrain.py --offline --replay logs/today 9535
```

Replays use the test spot in `test_holidaytrain.py` (`HOME`); log the
stations on either side of it, or change `HOME`. The output shows when the
heads-up card starts, when the alert pins and what it shows each 10 s, and
each phone post with the estimate behind it.

## Regenerating the station tables

When the MTA adds or moves stations:

```bash
mkdir -p gtfs/mnr gtfs/lirr
curl -sLo gtfs/mnr.zip https://rrgtfsfeeds.s3.amazonaws.com/gtfsmnr.zip && unzip -oq gtfs/mnr.zip -d gtfs/mnr
curl -sLo gtfs/lirr.zip https://rrgtfsfeeds.s3.amazonaws.com/gtfslirr.zip && unzip -oq gtfs/lirr.zip -d gtfs/lirr
python3 -I build_lines.py ../../apps/holidaytrain/holidaytrain.star MNR gtfs/mnr LIRR gtfs/lirr
python3 test_holidaytrain.py
```

## Notes from testing against real trains

- TrainTime marks holiday trips with `attributes: ["HOLIDAY_LIGHTS"]` on
  station boards (`/arrivals/<code>`) and on running trains (`/locations`).
- GPS trains report a fix about every 10 s, 3–10 s old when fetched, with
  speed in mph. The Metro-North holiday M8 set reports no GPS, only signal
  blocks (`source: SIGNAL`, the block's coordinates and entry time).
- Station-to-station chords are within ~10 m of the real track on the
  Harlem Line, so the app doesn't embed track shapes.
- Trains can stand a few hundred metres from a station's map point, and the
  "departed" flag can precede a GPS train's actual stop: hence the app's own
  memory of seeing a train stand.
- A holiday train may dwell much longer than scheduled (two minutes, once),
  so the alert shows `SOON` instead of counting down while it stands.

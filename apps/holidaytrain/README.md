# Holiday Train

Tells you a Metro-North or LIRR holiday lights train is about to pass your
home: a heads-up card while it's on its way, a takeover alert just before it
passes, and (optionally) phone alerts through Home Assistant.

- **Which trains:** the ones MTA TrainTime marks with holiday lights. TrainTime's
  trip data carries `"attributes": ["HOLIDAY_LIGHTS"]` for them; that's what
  the TrainTime app's twinkling lights come from. Nothing to update each
  season. A watch list can add other special trains.
- **Where you are:** an address (the Location setting). The app finds the
  nearest track and your spot on it.
- **When it passes:** from live train positions in the last few kilometres
  (onboard GPS, or track signals for trains without GPS), and from TrainTime's
  predicted stop times before that.

It works on every Metro-North line east of the Hudson and every LIRR branch.

## What you see

| Install | What you see | When |
|---|---|---|
| **Heads-up card**: in rotation, Autopin off | `HOLIDAY TRAIN / COMING YOUR WAY / 2:19 PM`, then `TO N WHT PLAINS`, `IN 23 MIN`, `NEAR WOODLAWN` | Its turn in rotation, from 45 min before it passes you |
| **Takeover alert**: Autopin on, device interstitial | Chasing lights, `60s` → `35s` → `NOW!`; `SOON` while it stands at the station before you | From about a minute before it passes you until a minute after |

| Phone (optional) | When |
|---|---|
| "Holiday Train in 10 min: #1234 to North White Plains passes you about 2:19 PM. Now near Woodlawn." | 10 min before (setting) |
| "Holiday Train: look now! #1234 … passes you in about 40 seconds." | With the takeover alert |

The rest of the time both installs render nothing, so your rotation looks the
same as without the app.

## Install

1. **Heads-up install:** add the app. Keep it enabled, Autopin off, render
   interval 1 min. Settings: *Where you watch from* = your address; *Mode* =
   Heads-up card.
2. **Alert install:** add the app a second time. Settings: same address;
   *Mode* = Takeover alert; optionally *Phone alerts: webhook*. Turn Autopin
   **on**, render interval **0**, and **disable** it in the rotation.
3. **Device settings:** turn on **Interstitial** and pick the alert install.

**Why the interstitial:** the server renders a rotation app only when the
rotation reaches it, every few minutes on a busy device: too slow for a
one-minute window. The interstitial is checked after every rotation app,
about every 15 s. When it renders nothing the server skips it at once, so it
doesn't show between apps; when it has something, Autopin pins it until it's
empty again.

## Settings

| Setting | Default | |
|---|---|---|
| Where you watch from | Harlem–125 St | Your address. Every line within ~150 m of the nearest one counts, so shared track works. |
| Mode | Heads-up card | Heads-up card or Takeover alert. |
| Heads-up from | 45 min | Heads-up mode: show the card from this long before it passes you. |
| Alert at | 1 min | Alert mode: take over (and send the phone's look-now) this long before. |
| Phone alerts: webhook | — | A URL to POST alerts to (set it on the alert install only). |
| Phone early warning | 10 min | When to send the early phone alert. |
| Also watch | — | Other trains: `Label=car,car,#train@MMDD-MMDD; ...` (car or locomotive numbers, `#1234` = train number, date window optional). |
| Test mode | off | Treat every train passing you as a holiday train. On the alert install it pins (and alerts your phone) for every train, so turn it off afterwards. |

## Phone alerts with Home Assistant

The alert install POSTs JSON to the webhook once per train per stage:
`stage` (`soon` or `now`), `title`, `message`, `train`, `train_id`,
`destination`, `pass_time` (unix), `pass_clock`, `seconds`, `near`,
`estimate`, `test`.

A matching automation (Android companion app; use your own notify service):

```yaml
alias: Holiday train → phone
mode: queued
triggers:
  - trigger: webhook
    webhook_id: holiday_train_CHANGE_ME_TO_SOMETHING_RANDOM
    allowed_methods: [POST]
    local_only: false   # true if the Tronbyt server can reach HA on your LAN
conditions:
  - condition: template
    value_template: "{{ trigger.json is defined and trigger.json.stage in ['soon', 'now'] }}"
actions:
  - if:
      - condition: template
        value_template: "{{ trigger.json.stage == 'now' }}"
    then:
      - action: notify.mobile_app_your_phone
        data:
          message: clear_notification
          data:
            tag: "holiday-train-{{ trigger.json.train_id }}-soon"
  - action: notify.mobile_app_your_phone
    data:
      title: "{{ trigger.json.title }}"
      message: "{{ trigger.json.message }}"
      data:
        tag: "holiday-train-{{ trigger.json.train_id }}-{{ trigger.json.stage }}"
        alert_once: true
        channel: Holiday train
        importance: high
        priority: high
        ttl: 0
```

The webhook URL is `https://<your HA>/api/webhook/<webhook_id>`. The ID is the
only secret: anyone with it can send your phone a notification, so make it
long and random.

Each post has 5 seconds (pixlet's HTTP timeout), and a timeout fails the
render. So the app marks an alert sent *before* posting: a slow or
unreachable webhook costs that one phone alert, not the takeover.

## How it works

### Which trains

- **Station boards:** `/arrivals/<station>` for the stations on either side
  of you. Holiday trips carry the attribute there, including trips that
  haven't left their terminal yet.
- **Running trains:** `/locations?railroad=MNR` (or `LIRR`): every running
  train with position, stops, predicted times, consist and the same
  attributes, so a holiday express that doesn't stop near you is found too.
- Any attribute containing `LIGHTS` or `HOLIDAY` counts, and the label comes
  from it (`HOLIDAY_LIGHTS` → "Holiday Train").

### Where you are

The address is projected onto every line's station-to-station chords. Each
line within 150 m of the nearest one counts, so on shared track (the Bronx
trunk, Jamaica) every line that passes you does.

### When it passes

- **Timetable (far away):** interpolated by track miles between the train's
  stops on either side of you, using TrainTime's actual and predicted times.
  This also decides whether a train passes you at all: it needs a stop on
  each side, with every stop in between on the same line.
- **Positions (within 4 km):**
  - *GPS* (with speed, a fix about every 10 s): distance ÷ speed; slow trains
    are assumed to be pulling away (0.8 m/s² up to 60 mph).
  - *Track signals* (trains without GPS, e.g. the Metro-North holiday M8 set
    and most of the LIRR): the time the train's head entered a signal block,
    without speed; 25 m/s is assumed.
  - *A station stop before you:* no earlier than the timetable, and only
    after arriving, standing and starting again. TrainTime's "departed" flag
    can come before a GPS train has stopped, and trains stand a few hundred
    metres from a station's map point, so the app remembers (pixlet cache)
    seeing a train stand and trusts that instead.
  - *Standing short of you* (at that station or a signal): the leaving time
    is unknown, so the alert shows `SOON` and `AT <STATION>` instead of a
    countdown, and the phone's look-now says it passes you when it leaves.
- **Freshness:** boards and positions are cached 60 s; while a watched train
  is within 5 minutes, positions are refetched every 10 s (the URL carries a
  time bucket so the HTTP cache can't serve an older copy).

## Caveats

- **Unofficial data:** this is TrainTime's own backend
  (`backend-unified.mylirr.org`), as used by the `mtatraintime` app, not a
  published API. If it changes, the app quietly shows nothing. The official
  GTFS-RT feeds have neither the holiday attribute nor car numbers.
- **Boards list stopping trains only** (the next 16 at a station); a holiday
  express that skips both stations around you is found once it's running.
- **Alerts lean early:** the look-now alert can come a minute or two early
  when the train still has a stop to make before you.
- **Interstitial checks** are skipped after rotation apps that are disabled
  or outside their schedule, so the gap between checks can reach ~30 s.

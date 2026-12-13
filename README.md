# tronbyt-apps

Apps for [Tronbyt](https://github.com/tronbyt/server) (and Tidbyt-style 64×32
displays), laid out like the community repo
[`tronbyt/apps`](https://github.com/tronbyt/apps) so a Tronbyt server can use
this repo directly and apps can be submitted upstream as-is.

| App | What it does |
|---|---|
| [Holiday Train](apps/holidaytrain/) | Tells you when a Metro-North or LIRR holiday lights train is about to pass your home, with optional phone alerts through Home Assistant. |

## Use it on your Tronbyt server

1. In the Tronbyt web UI, open your user settings and set **App repo URL** to
   `https://github.com/ycsgc1/tronbyt-apps.git`.
2. The apps appear under *Add app* as Git Repository apps. Add the ones you
   want; each app's README explains its settings.
3. Updates arrive when the server refreshes the repo (it does so on its own,
   or use the refresh button next to the repo URL).

Or download a single `.star` file and upload it as a custom app.

## Layout

```
apps/<name>/          what a Tronbyt server (and tronbyt/apps) sees:
  <name>.star           the app
  manifest.yaml         name, summary, category, ...
  README.md             how to use it
dev/<name>/           tests and tools, never shipped
.github/workflows/    CI: pixlet check, formatting, manifests, tests, previews
```

## Development

- Apps are [Pixlet](https://github.com/tronbyt/pixlet) Starlark. CI uses the
  pixlet version in `PIXLET_VERSION`, the same as `tronbyt/apps`.
- CI runs on every push: `pixlet format` (fails with the diff as an
  artifact), `pixlet check` for every app, the manifest/category rules of
  `tronbyt/apps`, each app's offline tests, and test-mode preview renders
  (artifact).
- Holiday Train's tests run the app's own code as Python against live
  TrainTime data: see [dev/holidaytrain](dev/holidaytrain/).

## License

Apache 2.0, like `tronbyt/apps`.

# tronbyt-apps

Public repo `ycsgc1/tronbyt-apps`: Tronbyt/Pixlet apps, laid out like
`tronbyt/apps` (`apps/<name>/<name>.star` + `manifest.yaml`), with tests and
tools in `dev/<name>/`. A Tronbyt server pulls this repo (user settings →
App repo URL), so a push plus a refresh updates every install.

## This repo is public

Never commit anything personal or about the owner's setup: home address or
coordinates, LAN/Tailscale IPs and hostnames, Tronbyt device or install IDs,
webhook IDs or URLs, API keys, paths to local secret files, replay logs, phone or
account names, email addresses. Tests use public spots (stations).
Deployment notes for the owner's own device live outside this repo, in
`../homelab/tronbyt-apps/` (not part of the repo). Grep the diff for those
before every push.

Commits use the GitHub no-reply identity configured in this repo's
`.git/config`; don't change it to a real email.

## Working on apps

- Test: `python3 dev/<name>/test_<name>.py` (live) or `--offline`.
- CI (`.github/workflows/check.yml`) runs `pixlet format`, `pixlet check`,
  the `tronbyt/apps` manifest rules, offline tests, and preview renders.
  Pixlet isn't installed locally; read CI results with
  `gh run list` / `gh run view --log-failed` (gh needs the sandbox off here).
- Starlark is not Python: no `while`, recursion, `try`, `**`, sets,
  f-strings, chained comparisons or `is`. `%d` needs an int.
- Every pixlet HTTP request has a 5 s timeout and a timeout fails the whole
  render; keep side effects (webhooks) from blocking the display.
- An app's directory name is its ID on the server: renaming one makes a new
  app, and existing installs keep the old one.
- To test-render on a Tronbyt server, use `push_app` with an existing
  `installationID` and `"background": true`. With `app_id` it creates a
  pushed copy in the rotation.

## Publishing upstream

Fork `tronbyt/apps`, copy `apps/<name>/` (plus a `<name>.webp` screenshot from
CI's previews artifact), open a PR. Upstream CI runs `pixlet check` on
changed `.star` files and checks the manifest category.

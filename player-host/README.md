# Streamy Player (castLabs ECS host)

A Chromium playback host for Streamy's Widevine sources. When a page enters HTML fullscreen,
Chromium handles it itself, and the host presents it across the display's whole physical frame,
including the area beside the camera housing.

Architecture, prerequisites, phases, evidence, and acceptance: [`../docs/playback-engine-plan.md`](../docs/playback-engine-plan.md).
User-facing behaviour inside Streamy: the "JioHotstar in Streamy Player" section of [`../VIEWING.md`](../VIEWING.md).

## Inside Streamy (normal use)

Streamy embeds this host at `Streamy.app/Contents/Helpers/Streamy Player.app` and is its only
controller (`Sources/Streamy/Web/PlayerHost.swift`). It launches the host on demand with
`--streamy-control=stdio --streamy-sources=jiohotstar …` and drives it over stdin/stdout (protocol 2,
`src/control.ts`). In control mode the host:

- shows only the sources Streamy assigned to it, and hands links to other sources back (`route`);
- hides (and pauses) instead of quitting when its window is closed, and quits when stdin closes;
- reports `busy` and exits if another copy already holds the profile;
- takes Zoom to Fill and Around Notch from Streamy, and reports changes made in its own menu back.

Build the whole app from the repository root with `scripts/build-app.sh`; it runs this folder's
build first and embeds the result without re-signing it.

```sh
npm ci                     # installs ECS v44.9.3+wvcus; postinstall downloads the checksum-pinned binary
npm run typecheck
scripts/build-app.sh       # → build/app/Streamy Player.app (ad-hoc, development VMP). Never installs.
STREAMY_EVS_SIGN=1 scripts/build-app.sh   # production VMP; requires the owner's castLabs EVS account
STREAMY_VMP_PYTHON=/path/to/python3 scripts/build-app.sh   # python with cryptography+macholib for the VMP check
npm start                  # development run (standalone)
```

For a production-signed full app, run from the repository root after EVS signup/login:

```sh
STREAMY_EVS_SIGN=1 \
STREAMY_VMP_PYTHON="$PWD/player-host/build/evs-venv/bin/python" \
STREAMY_SIGNING_IDENTITY='<personal Apple certificate SHA-1>' \
bash scripts/build-app.sh
```

The selected Python must have `castlabs-evs`, `cryptography`, and `macholib` installed.
Apple code signing and EVS production VMP signing are separate; Apple signing alone does not
enable production Widevine licenses. Builds without `STREAMY_EVS_SIGN=1` retain development VMP.

## Standalone

`build/app/Streamy Player.app` still runs on its own. Launch options: `--source=<id>`,
`--url=<https url owned by that source>`. Standalone and embedded copies share the bundle id
(`com.aditya.streamy.player`) and the data folder (`~/Library/Application Support/Streamy Player`),
so they share sign-ins, but only one can run at a time; Streamy then shows a "busy" message and
never quits the other copy.

Launched from a shell that sets `ELECTRON_RUN_AS_NODE` (some agent and IDE terminals do), Electron
runs as plain Node and rejects the arguments; Streamy removes `ELECTRON_*` and `NODE_OPTIONS` from
the player's environment for this reason.

The host never reads or changes the Swift app's data or WebKit sign-ins.

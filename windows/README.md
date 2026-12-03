# Streamy for Windows

Streamy opens the hosted web app at <https://streamy.adityakinjawadekar.com>. It uses separate persistent Electron profiles for Streamy and the streaming player, so web and provider sign-ins survive a restart. The NSIS installer registers `streamy://` during installation. The portable app registers its own executable path on first launch. `streamy://party/<code>` opens the room in the running app or starts Streamy if it is closed.

Netflix, Prime Video, JioHotstar, SonyLIV, Zee5, FanCode, and YouTube links open in the Streamy Player when the web app opens them as links. In a Watch Party, use the room’s player-opening button. For rooms that use the web extension bridge, Streamy implements the same message protocol directly and relays play, pause, seek, buffering state, and fractional playback-rate changes to the provider’s HTML5 video. The room still renders media types it can play itself, including supported YouTube embeds. The player reuses Streamy’s AdGuard rules and Netflix seek helper.

Firebase sign-in popups run in the same web profile as Streamy. `streamy://auth/callback` routes back to the hosted callback page. Firebase completes the session through its existing popup or web redirect flow. If Google refuses the embedded browser, system-browser sign-in would require a separate Firebase session handoff into the web app.

## Build the Windows executables

Use an x64 Windows machine with Node.js 24. From the repository root, run the following commands.

```powershell
cd windows
npm ci
npm run typecheck
npm run package:win
```

Both outputs are in `windows/release/`. The version comes from `windows/package.json`.

- `Streamy-Setup-0.1.0.exe` installs Streamy using NSIS.
- `Streamy-0.1.0-portable.exe` runs without installation. Its profile uses the Windows user data directory.

In GitHub Actions, run **Build Streamy for Windows** manually or push a `v*` or `windows-v*` tag. Download the `Streamy-windows-x64` artifact from the run. The workflow uses `windows-latest` and uploads both `.exe` files.

On macOS, `npm install`, `npm run typecheck`, and `npm run build` check the dependency install and compile the app. The Windows packaging command uses the installed Windows x64 ECS distribution. Cross-packaging would require that distribution and Windows tooling such as Wine for installer steps. Use the Windows runner for the release artifacts.

## Widevine and EVS signing

This app pins the same castLabs ECS version as `player-host`. ECS installs the Widevine CDM when the player first opens, so the first run needs internet access. Default builds use development VMP signatures. Provider license servers that require production VMP will need the production signature, and provider account, region, device, and playback restrictions still apply. [castLabs ECS](https://github.com/castlabs/electron-releases)

For production VMP, install the EVS client on the Windows build machine and authenticate with a castLabs account. Then enable the build hook.

```powershell
python -m pip install castlabs-evs
python -m castlabs_evs.account reauth
$env:STREAMY_EVS_SIGN = '1'
npm run package:win
```

For CI, set the `EVS_ACCOUNT_NAME` and `EVS_PASSWD` repository secrets. The build hook signs and verifies the packaged Windows runtime after electron-builder finishes editing or Authenticode-signing it and before NSIS embeds it in the final executables. Authenticode is configured separately through electron-builder. [castLabs EVS signing guide](https://github.com/castlabs/electron-releases/wiki/EVS)

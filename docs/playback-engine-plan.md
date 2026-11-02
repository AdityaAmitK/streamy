# Playback engine plan: Chromium (castLabs ECS) host with engine-owned fullscreen across the notch

Status (1 Nov 2026, later the same day): **Phase 2 integration implemented for JioHotstar and installed.**
Streamy embeds the host and routes JioHotstar to it by default; every other source stays on WebKit.
See §16 for what was integrated, its boundaries, and the evidence. §1–§15 below are the original
Phase 1 plan; their "not run" statements describe that point in time and are kept as written.
Branch: `feat/ecs-player-host` (local, uncommitted).

## 1. Decision

- **Engine per source, not a wholesale swap.** I'm adding a Chromium playback host built on castLabs
  Electron for Content Security (ECS) `v44.9.3+wvcus` (Electron 44.9.3, Chromium 152.0.7977.167).
  It hosts Widevine sources where WebKit fullscreen is unreliable, starting with JioHotstar. WKWebView
  stays the engine for sources where it is the better engine. Netflix documents Safari at UHD and
  Chrome at 1080p on Mac (see §4.6), so moving Netflix to Chromium would be a quality regression
  unless measurements show otherwise.
- **Fullscreen is Chromium's own HTML fullscreen.** Every source view sets
  `disableHtmlFullscreenWindowResize: true`. A page's `requestFullscreen()` then puts Chromium into
  real tab fullscreen: `document.fullscreenElement` is set, `:fullscreen` styles and
  `fullscreenchange` apply, and Escape is handled by Chromium's ExclusiveAccessManager. No window is
  touched. The host only moves that persistent `WebContentsView` into a borderless window sized to
  the display's physical frame (`display.bounds` = `NSScreen.frame`), which includes the strip
  beside the camera housing. There's no page-world fullscreen wrapping, no async native
  round-trip, and no DOM or CSS reconstruction of the player.
- **What this does not prove.** Swapping engines proves nothing about playback. Production
  Widevine playback needs an EVS production VMP signature (§6). Provider acceptance, resolution
  and notch coverage all need the runtime acceptance in §11. None of that has run yet.

## 2. Goal and non‑negotiables

1. Reliable playback at the highest quality each provider offers on this Mac, and reliable fullscreen
   on JioHotstar in particular.
2. Fullscreen video covers the **entire physical display**, including the strip beside the notch,
   when "Full Screen Video Around Notch" is on. The safe-area fullscreen (macOS Space) is only the
   explicit opt-out mode, never a silent fallback.
3. No regression of the current notch behaviour while the replacement is developed. The Swift app
   keeps working unchanged until a source passes acceptance on the new engine.
4. No copying of cookies or tokens between engines, and no changes to login state.

## 3. Current state (source-grounded)

### 3.1 Architecture

- SwiftUI app, Swift 6, macOS 15, SPM executable (`Package.swift`). It is built by
  `scripts/build-app.sh`, ad-hoc signed, with bundle id `com.aditya.streamy`, installed at
  `/Applications/Streamy.app`.
- `Web/WebViewStore.swift` holds one `ServiceWebController` per source, plus selection,
  watchalong, mini-player, media keys and Now Playing (`MPRemoteCommandCenter`,
  `MPNowPlayingInfoCenter`), routing, and idle unloading.
- `Web/ServiceWebController.swift` owns one long-lived `WKWebView` per source. All sources share
  `websiteDataStore = .default()`. It uses a Safari 26 user agent and
  `isElementFullscreenEnabled = true`. It handles video state intake, resume, recovery, and Sony LIV
  IMA blocking (`WKContentRuleList` plus the AdGuard `google-ima3` stub).
- `Web/VideoScript.swift` has two scripts:
  - `source` (client world, document end) finds the primary video, reports `VideoState`, applies
    Zoom to Fill, and applies isolation CSS for the mini-player and display fullscreen.
  - `fullscreenRouteSource` (page world, document start) wraps `requestFullscreen`,
    `webkitRequestFullscreen`, `webkitRequestFullScreen` and `webkitEnterFullscreen`. When user
    activation is present, it posts `'toggle'` to Swift and awaits the reply. On `'handled'` it
    returns `undefined` without entering fullscreen; otherwise it calls the original after the await.
- `ServiceWebController.toggleDisplayFullscreen()` (line 528) applies on displays with
  `safeAreaInsets.top > 0`. It moves the `WKWebView` into `EdgeToEdgeVideoWindow` (`Web/VideoFit.swift`):
  borderless, `NSScreen.frame`, level `statusBar + 1`, `.fullScreenAuxiliary`/`.moveToActiveSpace`,
  pinned to a display ID, Escape and ⌥⌘F to exit, and a step down to normal level when the frontmost
  app has a window on that display. The page is then "isolated" by CSS: the player-box heuristic
  `findPlayer()`, ancestor transform and overflow neutralization, and `object-fit: cover`.
- `Views/WebViewContainer.swift` hosts the persistent view, refuses cross-window theft, and handles
  return after display fullscreen (`webViewReturned`).

### 3.2 Why JioHotstar fullscreen can fail intermittently (hypotheses, not reproduced)

These are design weaknesses visible in the source. None of them has been confirmed against
JioHotstar at runtime.

1. **The page never enters fullscreen when Streamy handles the request.** The wrapper resolves
   `undefined`, but `document.fullscreenElement` stays `null` and no `fullscreenchange` fires
   (`VideoScript.swift:35-37`). A player that awaits `requestFullscreen()` and then checks
   `document.fullscreenElement`, or keeps its own fullscreen state, sees a failed or ignored request.
   The next click can send it into the wrong branch, for example calling `exitFullscreen`, which
   Streamy turns into a toggle.
2. **User activation can be consumed or expire across the async native reply.** When Swift
   declines, `original.apply` runs after an IPC await.
3. **Isolation depends on provider markup.** `findPlayer()` and the ancestor overrides are
   heuristics. `VIEWING.md` documents that when no close-fitting ancestor exists, only the video is
   shown and the provider's controls are hidden.
4. **WebKit's own fullscreen is confined to the safe area.** In WebKit
   `Source/WebKit/UIProcess/mac/WKFullScreenWindowController.mm:376` (WebKit main, last changed
   8 Sep 2026), entry uses `WebCore::safeScreenFrame(screen)`. `VIEWING.md` records that resizing
   after entry did not help.

### 3.3 Feature inventory and contracts the replacement must keep

| Area | Current owner | Contract |
|---|---|---|
| Built-in sources (7) and custom sources | `StreamingService`, `SourceDefinition` (`UserDefaults customSources`) | Stable string ids; host-suffix ownership; visible/ordered lists |
| Routing | `NavigationPolicy`, `ServiceWebDelegate` | Owned → stay; another source's host → switch; other link clicks → default browser; popups load in place, never a second window |
| Sessions | `SessionStore` (`session-v1.json`) | Restore the last page per source; `canSave` excludes auth and credential URLs |
| History and resume | `PlaybackHistory` (`playback.json`) | Requires a viewing page and finite duration; resume waits for matching URL and duration |
| Watchlist, recents, followed series, catalog, TMDB/JustWatch, subscriptions | `Favorites`, `CatalogStore`, `YouTubeSubscriptions`, `StreamingDestinations` | Engine-independent JSON in `~/Library/Application Support/Streamy/` |
| Credentials (TMDB etc.) | `LocalCredentials` (`.env`, mode 0600, same folder) | Not a Keychain; never passed to the player engine |
| Playback state | `VideoScript` to `VideoState` | Fields listed in `VideoFit.swift:5-35` |
| Media keys, Now Playing | `WebViewStore` | Main source only; watchalong excluded |
| Fullscreen around the notch | `toggleDisplayFullscreen`, `EdgeToEdgeVideoWindow` | Physical frame; display pinning; level behaviour; Escape, ⌥⌘F and ⌘W exit; focus restore |
| Zoom to Fill | per source `videoFill.<id>`, default on | `object-fit: cover` on the primary video |
| Mini-player, PiP, watchalong, music mode | `WebViewStore`, views | Same persistent web view reused across windows |
| Sony LIV ad filtering | `ServiceWebController.createWebView` | Block IMA `ima3.js` for Sony only; inject the AdGuard stub (GPL-3, `Resources/SonyLIV`) |
| Link handoff | `LinkHandoff` (`search-links.json`) | Published host list for a companion browser |
| Recovery | `ServiceWebController` | Navigation, media, process-termination and 12 s buffering issues offer Retry |

## 4. Research findings (primary sources, verified 1 Nov 2026)

### 4.1 castLabs ECS

- Releases: https://github.com/castlabs/electron-releases. The newest stable is `v44.9.3+wvcus`
  (22 Oct 2026, darwin-arm64 and x64 assets). Also current: `v43.8.3+wvcus` (23 Oct) and
  `v42.11.18+wvcus` (24 Oct). The pre-release is `v45.0.0-alpha.14+wvcus`.
- `v44.9.3+wvcus` release notes: "Persistent licenses are no longer supported by Chrome/Chromium or
  the Widevine browser CDM, not on any platform."
- README: installed from a GitHub URL tag, not the npm registry. "The provided builds are VMP-signed
  for development and can be used with Widevine UAT or other servers accepting development clients.
  For production use you can sign up for our EVS service". You must wait for
  `components.whenReady()` before opening windows. The CDM installs on first launch through the
  Component Updater, and updates are applied on the next launch.
- In v44 the package has **no postinstall**. The binary is fetched by its `install-electron` bin
  (`@electron/get` from the castLabs mirror, checked against the bundled `checksums.json`).
  `player-host/package.json` runs it as `postinstall`.
- Wiki VMP (https://github.com/castlabs/electron-releases/wiki/VMP):
  - VMP signing must happen **before** code signing on macOS.
  - `PLATFORM_SOFTWARE_VERIFIED` suffices for streaming.
  - `PLATFORM_UNVERIFIED` and `PLATFORM_TAMPERED` mean production services typically or likely fail.
  - `vmp-resign.py -Y` verifies signature integrity, not certificate validity.
- Wiki EVS (https://github.com/castlabs/electron-releases/wiki/EVS):
  - Install with `python3 -m pip install --upgrade castlabs-evs`, then
    `python3 -m castlabs_evs.account signup` (email verification) or `… reauth`.
  - Sign with `python3 -m castlabs_evs.vmp sign-pkg <dir containing the .app>` (streaming is the
    default and the right choice since persistent support was removed).
  - EVS is free. Tokens need refreshing about monthly. Don't create extra accounts or force
    re-signing.
  - **Custom Chromium/Electron builds need commercial VMP certification through the Widevine 3PL
    program, with an audit (3pl@castlabs.com).**
- Wiki FAQ (https://github.com/castlabs/electron-releases/wiki/FAQ): "Library validation must be
  disabled with an entitlement for the Widevine CDM to load". Bundling the CDM is not recommended.
  "The free version of EVS only VMP-signs binaries it recognizes". The FAQ says nothing about
  security levels, resolution or specific services, so **no HD/UHD or provider-acceptance claim can
  be made from castLabs docs.**

### 4.2 Electron fullscreen internals (electron/electron at `v44.9.3`, commit `0808123e`)

- `shell/browser/api/electron_api_web_contents.cc`:
  - `SetHtmlApiFullscreen()` calls `owner_window_->SetFullScreen(enter)` only when
    `!ShouldDisableHtmlFullscreenWindowResize()`.
  - `UpdateHtmlApiFullscreen()` then emits `enter-html-full-screen` / `leave-html-full-screen` on the
    WebContents.
  - `PreHandleKeyboardEvent()` passes keys to `exclusive_access_manager_.HandleUserKeyEvent`, which
    is Chromium's Escape handling.
- `shell/browser/api/electron_api_web_contents_view.cc` `OnViewAddedToWidget()` calls
  `SetOwnerWindow(native_window)`, so a `WebContentsView` added to another window gets that window
  as its owner.
- `shell/browser/ui/cocoa/electron_ns_window.mm` `constrainFrameRect:toScreen:` returns the requested
  frame when `enableLargerThanScreen` is set and the window has no frame.
  `shell/browser/native_window.cc:100` reads the option. It is present in v44 typings but not in the
  docs.
- `shell/browser/native_window_mac.mm` `SetSimpleFullScreen()` uses `[window.screen frame]` with app-wide
  `AutoHideDock | AutoHideMenuBar`. I don't use it: the presentation options are app-wide, while the
  Swift design deliberately changes no app-wide presentation and covers with a window level.
- `SetAlwaysOnTop(level, relativeLevel)` maps `'status'` to `NSStatusWindowLevel`, so `('status', 1)`
  equals the Swift `statusBar + 1`. `fullscreenable:false` sets
  `NSWindowCollectionBehaviorFullScreenAuxiliary`.

### 4.3 Apple

`NSScreen.safeAreaInsets`: "When you call your window's toggleFullScreen(_:) method to enter
full-screen mode, the system automatically positions the window's contents within the safe area."
A custom full-screen experience may use the full frame. This is why native and WebKit fullscreen
can't cover the notch strip, and why both the current app and the new host use a borderless
window at the physical frame.

### 4.4 Playback surfaces

- Chromium's tab fullscreen state lives with the `WebContents` (`FullscreenController`), not the
  window. Moving the view between windows changes its compositor host, but not its renderer, media
  element, or CDM session. Chrome relies on the same property when it drags a playing tab between
  windows.
- **Whether Electron keeps tab fullscreen intact through `WebContentsView` reparenting with
  protected video is not documented. It is acceptance item A3.**

### 4.5 WebKit custom build

- A patched WebKit would need to replace `safeScreenFrame` with the physical frame and avoid the
  AppKit fullscreen Space. WKWebView loads the system WebKit.framework.
- Shipping a self-built WebKit means bundling frameworks and overriding the dyld path under the
  hardened runtime. Apple documents no support for FairPlay Streaming in non-system WebKit builds.
- **Rejected:** it would trade a documented DRM path for an undocumented one and need re-patching on
  every WebKit update.

### 4.6 Provider quality data

- Netflix (https://help.netflix.com/en/node/30081, Mac):
  - Safari 14+: up to Ultra HD (2160p).
  - Chrome 117+: up to Full HD (1080p).
  - Edge 118+: up to HD (720p).
  - Embedded browsers are not mentioned.
- JioHotstar: I couldn't find an official current browser or DRM requirement. Search turned up only
  secondary blogs, and a 2019 report that Hotstar disabled Safari. **Unknown and to be measured.**
- Widevine resolution caps for software (L3) Chromium clients are set by each provider. castLabs
  makes no claim about them.

## 5. Alternatives considered

| Option | Fullscreen across the notch | DRM | Verdict |
|---|---|---|---|
| A. Keep WKWebView plus JS routing (current) | Yes, but by intercepting the request and reconstructing the player with CSS | FairPlay (system) | Keep as the WebKit engine for sources that pass. Retire the routing for sources moved to Chromium. |
| B. WKWebView element fullscreen, resized after entry | No: safe-area frame (§3.2.4); already tried and removed | FairPlay | Rejected |
| C. Custom WebKit build | Possible by patch | FairPlay in self-built WebKit undocumented (§4.5) | Rejected |
| D. Stock Electron | Yes (same design) | No Widevine CDM | Rejected |
| **E. castLabs ECS** | **Yes: engine-owned HTML fullscreen plus a physical-frame window (§4.2)** | Widevine via component updater; dev VMP, production via free EVS | **Selected** for Widevine sources |
| F. CEF or our own Chromium fork | Yes | Our own VMP: Widevine 3PL commercial certification and audit (§4.1) | Only if ECS proves insufficient. An engine patch (for example a native fullscreen presenter in the Electron fork) would trigger 3PL. |
| G. Whole app rewritten in Electron | Yes | Loses FairPlay/UHD for Netflix and WebKit for any source that is better there | Deferred. Decide at Phase 4 from measurements. |

No engine patch is needed for the selected design. Every fullscreen step uses public Electron 44
API. If acceptance A3 fails (reparenting during fullscreen), the next step is still not a patch.
Contingency C1: present in place, with the host window converted to the borderless display frame
and the source view filling it. That uses the same public API, in the same window, without
reparenting. A patched Electron (option F) is the last resort because of the 3PL requirement.

## 6. DRM and signing prerequisites (exact)

1. **ECS binary.** Pinned to `v44.9.3+wvcus`. The lockfile commit `2263925eabe847eed890701134e6168d71c3d0a1`
   equals the tag. `electron-v44.9.3+wvcus-darwin-arm64.zip` SHA-256 is `3f49f117…a791bbda8dc6b`,
   matching `checksums.json`.
2. **Widevine CDM.** Downloaded by the component updater on first launch (network required). The
   host awaits `components.whenReady([components.WIDEVINE_CDM_ID])` before creating source views,
   and shows a failure instead of continuing silently.
3. **Production VMP: blocked on the owner.** The free EVS account must be created by the owner. I
   must not create accounts.
   ```sh
   python3 -m pip install --upgrade castlabs-evs
   python3 -m castlabs_evs.account signup        # email verification; owner only
   cd player-host && STREAMY_EVS_SIGN=1 scripts/build-app.sh
   ```
   `build-app.sh` runs `castlabs_evs.vmp sign-pkg build/app` **before** codesign, as castLabs
   requires on macOS. Without it the build keeps castLabs' development signature. That signature is
   accepted only by servers that accept development clients, so **JioHotstar production playback is
   expected to fail until this step is done.**
4. **Verify VMP status.** Use the castLabs Widevine VMP Lab (see the VMP wiki page). Load content and
   look for `PLATFORM_SOFTWARE_VERIFIED` or better.
5. **Code signing.** The default is ad-hoc (same as the Swift app). For distribution beyond this Mac:
   `STREAMY_SIGNING_IDENTITY=<sha1> STREAMY_HARDENED_RUNTIME=1`, with `resources/entitlements.plist`
   (`disable-library-validation`, which castLabs requires, plus `allow-jit` and
   `allow-unsigned-executable-memory` for V8), then notarization. This Mac has only Apple Development
   identities; notarization needs a Developer ID Application certificate.
6. **No engine modifications.** Any patch to the ECS binaries invalidates the VMP signature and,
   for custom builds, requires Widevine 3PL certification (§4.1).

## 7. Target architecture

```
Streamy.app (Swift, com.aditya.streamy) — library, catalog, history, watchlist, settings, sources
 ├─ WebKit engine: ServiceWebController/WKWebView     (sources whose acceptance favours WebKit, e.g. Netflix)
 └─ Chromium engine client  ── stdio JSON lines ──►  Streamy Player.app (ECS, com.aditya.streamy.player)
                                                      ├─ one persistent WebContentsView per source
                                                      │    shared persistent session (persist:streamy-sources)
                                                      │    preload: observational VideoState telemetry only
                                                      ├─ DisplayPresenter: Chromium HTML fullscreen →
                                                      │    borderless BaseWindow at display.bounds,
                                                      │    level status+1, display-pinned, cover probe
                                                      └─ Widevine via components.whenReady()
```

- **Engine selection:** `engine.<sourceId>` per source (`webkit` | `chromium`) in the Swift app. The
  default stays `webkit` until a source passes §11. A source moves to `chromium` only by the user's
  choice or after acceptance.
- **Process model:** Swift launches `Streamy Player.app/Contents/MacOS/Electron --streamy-control=stdio`
  with `Process` and pipes. Only the parent holds the pipes: no socket, port or token. The host
  quits when stdin closes (`control.ts`).
- **Windows:** macOS can't embed another process's view. Chromium sources play in host-owned
  windows. Phase 2 places the host window over the Swift content area while a Chromium source is
  selected and keeps it in sync. If that window-following is too fragile, Phase 4 decides on
  consolidation (option G).
- **Media keys and Now Playing:** Chromium publishes MediaSession to macOS Now Playing
  (system media controls) on its own. While a Chromium source is active, the Swift app releases
  `MPRemoteCommandCenter` (`deactivateMediaControls`) so there's a single owner. Still to be
  verified (A9).

## 8. Fullscreen design (as implemented in `player-host/src/presentation.ts`)

1. Every source view has `disableHtmlFullscreenWindowResize: true` (`source-view.ts`).
2. A provider button, double-click, keyboard shortcut or the app's ⌥⌘F calls
   `element.requestFullscreen()`. Chromium asks the permission handler (`fullscreen` is allowed), enters
   tab fullscreen, and emits `enter-html-full-screen`.
3. With "Around Notch" on (the default, persisted), `DisplayPresenter.enter()`:
   - takes the host's display (`screen.getDisplayMatching`);
   - creates a borderless, non-movable, non-closable `BaseWindow` at `display.bounds`, with
     `enableLargerThanScreen` and `fullscreenable:false` (auxiliary);
   - sets `setAlwaysOnTop(true, 'status', 1)`;
   - moves the same `WebContentsView` into it and sizes the view to the display;
   - focuses it.
   The page's own fullscreen layout then fills the physical display.
4. Level: the native `streamy-display-cover` helper (`native/DisplayCoverProbe.swift`, a port of
   `EdgeToEdgeVideoWindow.updateLevel`) reports `cover` or `normal` from the frontmost app and
   `CGWindowList`. If the helper is missing, the window steps back whenever the app is inactive, and
   this is logged.
5. Display pinning: `display-metrics-changed` re-applies that display's bounds, and
   `display-removed` exits.
6. Exit paths:
   - Escape is handled by Chromium itself.
   - The provider's button calls `exitFullscreen` in the page.
   - ⌥⌘F, ⌘W, a source switch, turning Around Notch off, or display removal all go through
     `requestExit()`, which calls the standard `document.exitFullscreen()`. If Chromium doesn't
     report leaving within 1.5 s, the view is restored anyway (logged).
   - On `leave-html-full-screen` the view returns to the host window and focus is restored.
7. With "Around Notch" off, the host window enters its macOS fullscreen Space, which is the
   safe-area mode. A window that was already in a Space stays in it.
8. Zoom to Fill is a user-origin stylesheet: `html[data-streamy-fill] video[data-streamy-primary] { object-fit: cover !important }`.
   It is the same rule as the Swift app, without any isolation CSS.
9. The one remaining heuristic: the **app menu** ⌥⌘F command chooses which element to make
   fullscreen (the highest ancestor that closely wraps the video). Provider controls remain the
   preferred entry, and the result is still real engine fullscreen.

## 9. Replacements and preserved features

| Feature | Chromium host (Phase 1, implemented) | Plan |
|---|---|---|
| Persistent per-source page | `SourceView`, kept for the process lifetime | ✓ |
| Fullscreen around the notch | Engine-owned (§8); replaces `fullscreenRouteSource`, isolation CSS and `findPlayer` **for Chromium sources only** | Acceptance §11 |
| Zoom to Fill per source | ✓ (`player-state-v1.json`, default on) | Phase 2: driven from Swift `videoFill.<id>` |
| Video telemetry | ✓ preload reporting the `VideoState` fields | Phase 2: feeds Swift history, sessions and resume |
| App playback commands | ✓ toggle/seek/position/live/volume/mute/captions/pip/fullscreen | Phase 2: Swift menus |
| Routing and popups | ✓ ports `NavigationPolicy`. Difference: scripted navigations to unknown hosts stay in the page (no link-type signal in Electron), to protect sign-in flows | Review in acceptance |
| Session restore | ✓ last page per source using the ported `canSave` | Phase 2: Swift `SessionStore` stays authoritative |
| Sony LIV IMA filtering | ✓ `webRequest` block scoped to the Sony view plus the AdGuard stub at document start | Acceptance |
| Widevine readiness and status | ✓ `components.whenReady`, status dialog, `build-info.json` | — |
| Recovery | ✓ load failure and renderer crash produce a message with Retry | Phase 2: Swift banner |
| Custom sources | ✓ via the control command `configureSources` (validated) | Phase 2 |
| Media keys and Now Playing | Chromium default | Phase 2 ownership handoff (§7) |
| Mini-player, watchalong, music mode | — | Phase 3 (host windows) |
| History, watchlist, catalog, TMDB, subscriptions, link handoff | Stay in Swift | Unchanged |

## 10. Migration and data boundaries

- **Separate identity and data.** The host uses bundle id `com.aditya.streamy.player`, userData
  `~/Library/Application Support/Streamy Player/`, and Chromium partition `persist:streamy-sources`.
  It never reads Swift defaults, Swift JSON or WebKit data.
- **Sign-ins don't migrate.** Each provider is signed into once in the host by the user. Cookies
  and tokens are never copied between WebKit and Chromium.
- **One-way control.** Swift sends source definitions and URLs. The host sends page and video
  state. Swift remains the only writer of history, watchlist and sessions. Credentials (`.env`)
  never cross.
- **Persisted engine choice** (Phase 2): `engine.<id>` in Swift defaults, default `webkit`.

## 11. Phases and exit criteria

- **Phase 1: standalone host (this change).** Build: `cd player-host && npm ci && scripts/build-app.sh`.
  Exit criteria: acceptance A1–A8 pass for JioHotstar and YouTube, with A3 explicitly.
- **Phase 1b: production VMP.** The owner creates the EVS account; build with `STREAMY_EVS_SIGN=1`.
  VMP Lab shows `PLATFORM_SOFTWARE_VERIFIED`. JioHotstar plays a DRM title.
- **Phase 2: Swift integration.** Add a `PlaybackEngine` abstraction. `ServiceWebController`
  becomes the WebKit implementation and `ChromiumHostClient` speaks `control.ts` protocol v1. Add
  the per-source engine setting and window placement over the content area. Feed history, sessions
  and resume from host `video` events, and hand off media-key ownership. Exit criterion: switching
  JioHotstar to Chromium in Settings loses no Swift feature listed in §3.3 except those deferred to
  Phase 3.
- **Phase 3: parity.** Mini-player (host window resize), watchalong, PiP flows, music mode, and a
  diagnostics view showing the engine, VMP state and resolution.
- **Phase 4: measure and decide.** For each source, compare WebKit and Chromium on the same title,
  plan and display: resolution, dropped frames, startup, stalls, CPU, and fullscreen reliability
  over 20 attempts. Set defaults per source. Decide whether to consolidate the shell (option G).

## 12. Recovery and rollback

- The Swift app is untouched. Rollback is deleting `player-host/build` (and, if needed,
  `~/Library/Application Support/Streamy Player`).
- In Phase 2, the per-source engine setting falls back to `webkit` immediately. A host crash or
  missing CDM surfaces as a Swift recovery card offering "Use WebKit for this source".
- In the host, the presentation teardown is forced if Chromium doesn't confirm the exit. A renderer
  crash or load failure offers Retry. Unreadable state files are kept, not overwritten.

## 13. Release acceptance (manual, on this Mac; not run)

Run each item on the built-in notched display unless stated otherwise. Record the date, build
(`build-info.json`) and evidence (screen capture of the top pixel rows).

- **A1 Widevine.** First launch with network: the status dialog shows the Widevine CDM version. Relaunch offline: it is still available.
- **A2 VMP.** VMP Lab log shows `PLATFORM_SOFTWARE_VERIFIED` after EVS signing (development signature: expect dev-only acceptance).
- **A3 Fullscreen (JioHotstar, then YouTube).** Enter fullscreen 20 times by each method: provider button, double-click, the provider's key, and ⌥⌘F.
  - Each entry: video pixels in the top row beside the camera housing, the provider's controls usable, and `document.fullscreenElement` set.
  - Each exit, by Escape, the provider button, ⌥⌘F and ⌘W: the page returns inline with playback continuing and no reload.
  - Zero failures required.
- **A4 Zoom to Fill.** On covers the full display with 16:9 content. Off letterboxes. It persists across relaunch.
- **A5 Displays.** External non-notched display: borderless full-display presentation. Change resolution while presented: the window refits. Unplug while presented: it exits cleanly.
- **A6 Level.** While presented:
  - Activate another app with a window on the same display: the video steps back.
  - Activate an app on the other display only: it keeps covering.
  - Return to the host: it covers again.
- **A7 Lifecycle.** Switch sources during playback (the previous one pauses; PiP continues), then come back without a reload. Relaunch restores the last page. Kill a renderer: Retry works.
- **A8 Routing.** Cross-source links switch source. Popups load in place. Provider sign-in flows complete (done by the user).
- **A9 Media keys and Now Playing.** These follow the visible Chromium source.
- **A10 Quality.** Compare the same title in WebKit (Swift), the host and Safari. Record the reported resolution and dropped frames. Don't move Netflix unless Chromium matches or exceeds WebKit.

## 14. Implementation status

Implemented in `player-host/` (additive; no Swift sources changed):

| File | Behaviour |
|---|---|
| `package.json`, `package-lock.json`, `tsconfig.json` | ECS `v44.9.3+wvcus`, TypeScript 7.0.2, @types/node 24.19.2; `postinstall` fetches the pinned ECS binary |
| `src/main.ts` | Lifecycle, single instance, separate userData, Widevine gating, session (Chrome UA, permission allow-list, device deny, Sony IMA block), IPC, host window, source selection, routing, menus (Sources ⌘1–9, Navigate, Video incl. ⌥⌘F, Around Notch, Zoom to Fill ⌃⌘Z), status dialog, control-command handling |
| `src/presentation.ts` | `DisplayPresenter` (§8) |
| `src/source-view.ts` | Persistent `WebContentsView` per source, telemetry intake and active-frame choice, failure and crash reporting, page commands |
| `src/preload.ts` | Observational `VideoState` telemetry, Zoom to Fill attribute, Sony stub injection |
| `src/sources.ts`, `src/state.ts`, `src/control.ts` | Source catalog and policy port, host state, stdio protocol v1 |
| `native/DisplayCoverProbe.swift`, `scripts/build-native.sh` | Display-cover level helper |
| `scripts/build-app.sh`, `resources/entitlements.plist` | Bundle assembly (bundle id, plist, notch key), optional EVS signing before codesign, VMP integrity check, inside-out codesign and verify |

Static evidence (1 Nov 2026):

- `tsc` strict typecheck and build pass. A negative control confirmed the compiler reports errors.
- `node --check` passes on every emitted file.
- `swiftc -swift-version 6` builds the helper with no warnings.
- `scripts/build-app.sh` produced `player-host/build/app/Streamy Player.app`:
  `com.aditya.streamy.player`, ECS 44.9.3+wvcus, `NSPrefersDisplaySafeAreaCompatibilityMode=false`;
  `codesign --verify --deep --strict` reports valid.
- `vmp-resign.py -Y` reports "Verified package" (development certificate integrity only) on both
  the built bundle and the pristine ECS distribution.
- `/Applications/Streamy.app` is unchanged.

**Not done or not verified:**

- No launch of the host.
- No Widevine download.
- No provider playback.
- No fullscreen or notch run.
- No EVS signing.
- No Swift integration.

Every behaviour in §8 and §13 is unproven until the acceptance in §13 runs.

## 15. Risks and open questions

1. Development VMP is likely rejected by JioHotstar's licence server. Production needs owner EVS signup (Phase 1b).
2. JioHotstar may detect the client (Client Hints brands say Chromium, not Google Chrome, even with the Chrome UA string) or cap resolution for software Widevine. This is unknown until measured.
3. `WebContentsView` reparenting during tab fullscreen with protected video (A3). Contingency C1 is in §5.
4. Electron's `nodeIntegrationInSubFrames` preload in cross-origin frames is needed for iframe players; check the frame coverage per provider.
5. Window-following for Phase 2 integration may feel non-native; that input feeds the Phase 4 consolidation decision.
6. ECS updates are best-effort (castLabs disclaimer). Track the supported-version table on the castLabs wiki and re-pin regularly. Every bump needs a re-sign with EVS.

## 16. Phase 2 integration (implemented 1 Nov 2026)

The owner ran the standalone host on JioHotstar and approved its speed and display for Streamy
("yes it works and looks way fast good to add to streamy"). That approval covers JioHotstar only.

### 16.1 What was built

| Area | Implementation |
|---|---|
| Engine choice | `PlaybackEngine` (`Web/PlayerHost.swift`): `engine.<id>` in defaults. Offered only for `chromiumSources = [.jiohotstar]`, and only when the player is bundled. JioHotstar defaults to `chromium`. Settings → Playback → JioHotstar → Player switches it, and the change applies immediately in every window (`WebViewStore.engineChanged`). |
| Process owner | `PlayerHost.shared`, the single owner of one child process `Contents/Helpers/Streamy Player.app/Contents/MacOS/Electron`. It launches on demand, at the end of the current main-actor turn, so an `open` issued right after selection becomes the first page instead of a second load. It queues commands until `hello`, checks protocol 2, and applies Streamy's preferences before queued commands. Writes go through a serial queue, never the main thread, and `SIGPIPE` is ignored. A line reader handles partial NDJSON reads, events are decoded off the main thread and delivered in order on the main queue, and each launch gets a generation number so stale events are dropped. There is a 30 s `hello` timeout. stderr goes to `~/Library/Logs/Streamy/Streamy Player.log`. The child's environment drops `ELECTRON_*`, `NODE_OPTIONS`, and `__CFBundleIdentifier`. On quit, Streamy sends `quit` and closes stdin; the host also exits on stdin EOF if Streamy dies. |
| Standalone copy | Both copies use the same profile (`requestSingleInstanceLock` is per userData). Streamy checks for a running `com.aditya.streamy.player` before launching; the host also emits `busy` if it loses the lock. The pane then explains, and offers to show the other copy and try again. Streamy never terminates it. |
| Controller | `ServiceWebController` has a fixed `engine`. For `.chromium` it never creates a WKWebView (`webView` asserts). `load`, `command`, back/forward, retry, `pauseMedia`, fullscreen, and Zoom to Fill go to the host. Host `page`, `video`, `presentation`, `issue`, and `route` events feed the same `accept(_:)` path as WebKit: playback health, recovery snapshot, pending resume, history, sessions, and recents. Event delivery follows the window that last presented or opened the source; plain commands do not move it. |
| UI | `Views/PlayerHostPane.swift` replaces the web view for Chromium sources. It shows status (opening, preparing protected playback, window closed, busy, failed), title, artwork, position or live status, transport, PiP and Full Screen Video, navigation, Show Player Window, and the Widevine version with its VMP signature kind. The shared message capsule and recovery banner are reused. A newly launched player window is placed at Streamy's window frame (`--bounds`); there is no window-following. |
| Playback arbitration | `WebViewStore.handleVideoUpdate`: the most recent start wins. A title starting in the player pauses Streamy's sources (the visible page is paused, not suspended). A WebKit title starting pauses the player through `PlayerHost.pause`, which uses the player's own state, so it works across windows. PiP is exempt. Library pages no longer suspend a Chromium source, because the player window stays on screen. |
| Now Playing and media keys | For a Chromium source Streamy clears its `MPNowPlayingInfoCenter` entry, leaving Chromium's MediaSession integration as the single owner. Streamy's menu commands still reach the host. **Not runtime-verified (A9).** |
| Unsupported for Chromium sources | Mini-player, Music Mode, and Play in Background (they act on Streamy's window) are disabled with an explanation. JioHotstar is not offered as a watchalong pane, but it can be the main source beside a WebKit watchalong. Viewing mode does not auto-hide the sidebar. |
| Host protocol 2 | Additive changes to `control.ts`/`main.ts`/`source-view.ts`: `--streamy-sources`, `--bounds`; `navigate`, `hide`, source-targeted `command`; `busy`, `quitting`, `window`, `route`, and `preference` events; `page` with `canGoBack`/`canGoForward`/`loading`; an empty `video` on cross-document navigation and renderer loss; close-to-hide in control mode; `stdout` EPIPE treated as the parent leaving. Standalone behaviour is unchanged apart from the first page loading only once. |
| Packaging | `scripts/build-app.sh` runs `player-host/scripts/build-app.sh` (VMP before codesign, inside-out signing), then `ditto`s the player into `Contents/Helpers`. It signs Streamy **without `--deep`**, so the nested castLabs binaries are never re-signed, then runs `codesign --verify --deep --strict` and `vmp-resign.py -v -Y` on the embedded copy (`STREAMY_VMP_PYTHON`). `STREAMY_WITHOUT_PLAYER=1` builds without it. |

Not done, deliberately:
- No other source moved to Chromium; there is no measurement (§4.6, §11 Phase 4).
- No cookie or token migration.
- No cross-process view embedding.
- No production VMP: that needs the owner's EVS account (§6.3).

### 16.2 Evidence

- **Owner runtime (standalone host, before integration; reported by the orchestrating session, not re-run here):**
  - Widevine 4.10.3112.0 loaded.
  - A JioHotstar live watchalong rendered.
  - Two fullscreen round trips, with exit by Escape and by the provider's control.
  - Fullscreen video reached the top edge of the 3456×2234 display.
  - The owner approved speed and display.
- **Static (this change):**
  - `tsc` typecheck and build.
  - `swift build` debug and release with no errors or warnings in changed files.
  - `bash -n` on both build scripts.
  - `codesign --verify --deep --strict` on `build/Streamy.app` and on `/Applications/Streamy.app`.
  - `vmp-resign.py -v -Y` reports "Verified package" for the embedded player. This checks development-certificate integrity only, not production acceptance.
  - The installed tree is byte-identical to the build (`diff -rq`).
- **Integrated runtime, observed 1 Nov 2026, not driven by the agent:**
  - The owner opened JioHotstar in the installed integrated Streamy.
  - The player ran as a child of `/Applications/Streamy.app/Contents/MacOS/Streamy`, with `--streamy-sources=jiohotstar`, the session URL, and `--bounds` equal to Streamy's window.
  - Window-only captures showed the pane receiving the title, artwork, position (0:33 of 2:14:53, playing), and "Widevine 4.10.3112.0 · development signature".
  - A second, handshake-only launch of the embedded binary received `busy` and exited 0, leaving the running player untouched.
  - That capture showed one defect: the pane said the player window was closed while it was open, because BaseWindow did not deliver the first `show` event. The host now reports visibility explicitly. The fix is built and verified in `build/Streamy.app` but was not installed, because the owner was mid-playback; the copy in `/Applications` still has this mislabel.
- **Not established:**
  - Subscription DRM and premium titles.
  - Resolution and UHD (A10).
  - Long-run stability.
  - Now Playing and media-key ownership (A9).
  - PiP through the host.
  - Busy handling against a standalone copy launched from Finder.
  - Crash recovery and the relaunch path.
  - Exhaustive provider coverage.

### 16.3 Boundaries

- The player is a separate app window with its own Dock icon and menu bar. Streamy's window is the library and remote control.
- Window-following (the original Phase 2 idea) was not built. It is fragile and not needed for the approved flow.
- Rollback: Settings → Playback → JioHotstar → Player → Built-in (WebKit) quits the player and returns JioHotstar to WebKit with its WebKit sign-in. Alternatively, build with `STREAMY_WITHOUT_PLAYER=1`.

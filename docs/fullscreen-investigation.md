# Full screen, clicks and performance: findings (8 Nov 2026)

## How full screen works today (checked in the code)

- **WebKit sources.** `ServiceWebController.toggleDisplayFullscreen()` moves the same `WKWebView` into an
  `EdgeToEdgeVideoWindow` (`VideoFit.swift`). That window is borderless, uses `NSScreen.frame`, and sits at
  `statusBar + 1`. It does not use an AppKit full-screen Space. This path runs only when "use entire display"
  is on and `screen.safeAreaInsets.top > 0`. Otherwise native WebKit full screen is used, which stops at the
  safe area. On exit, the view goes back to its original `HostView`. If SwiftUI replaced that host, the view
  is handed over through `WebViewContainer.webViewReturned`. The page script isolates the provider's player
  (`data-streamy-isolate` / `data-streamy-player`) and restores the page's inline styles on exit.
- **Chromium sources (Streamy Player).** `player-host/src/presentation.ts` handles real HTML full screen by
  sizing its window to `display.bounds` (the same area as `NSScreen.frame`).
- The past guidance still holds: a borderless window with a persistent view is what covers the area beside
  the notch. Nothing in this pass changes either full-screen path.

## YouTube: left click stops pausing after the first full screen (not fixed, root cause not proven)

What the code shows:

- **Right-click is not evidence that the page gets mouse events.** It is handled by Streamy's AppKit monitor
  (`WebViewContainer.HostView.eventMonitor`), and the event never reaches WebKit. A plain left click is never
  intercepted by Streamy. It goes `NSWindow.sendEvent` → `WKWebView`. In the edge-to-edge window, the only
  filter drops pointer events located outside that display.
- **YouTube's own click rules**, read from the current player script `s/player/a5c2aafe/.../base.js`. The click
  handler (`Fla`) toggles playback only when all of these hold:
  1. `CQ.kE` is false. Hold-for-2× ("speedmaster") sets this flag after a 500 ms press, using drag tracking on
     the video container.
  2. The click target is inside the video container, the large play button, or an element with class
     `ytp-player-content`, `html5-endscreen` or `ytp-overlay`. Any other element inside the player is ignored.
  3. The player is not in "inline" (hover-preview) mode, and the click has no modifiers.

  A double-click calls `toggleFullscreen`. Streamy's page-world shim answers that call with `handled`, and no
  `fullscreenchange` event fires. The YouTube code reviewed keeps no pending-fullscreen state that would block
  later clicks, so the shim is not the likely cause.
- **Hypotheses, unverified because the app was not driven:**
  - (a) A mouse-up lost while the view moved between windows leaves YouTube's drag or speedmaster tracking
    "pressed". The flag in step 1 then stays set, or 2× engages.
  - (b) After isolation, the topmost element under the pointer is not one of the allowed targets in step 2.
  - (c) WebKit no longer receives the clicks at all after the move.

  Each one needs a different fix, so no speculative change was made.
- **Manual check to tell them apart.** The web view is inspectable. Attach Safari Web Inspector to the YouTube
  page and run:
  `['mousedown','mouseup','click'].forEach(t => document.addEventListener(t, e => console.log(t, e.button, e.target.className), true))`.
  Do this before full screen, inside the edge-to-edge window, and after exit.
  - No events logged after the move → (c).
  - Events logged, but the target class is not in step 2's list → (b).
  - Events logged with a valid target, and `mouseup` missing or 2× engaged → (a).

## Right-click watchlist item used the page, not the clicked video (fixed)

- **Root cause.** The menu builder took no input, so it always tested `controller.currentURL`. On a saved
  YouTube home page, right-clicking any video card therefore offered "Remove".
- **Fix.**
  - `WebViewContainer` now asks the page what link sits at the clicked point (`elementFromPoint`, crossing open
    shadow roots, then the nearest `a[href]`). Title and artwork come from any link on the page to the same
    target. That covers YouTube's thumbnail and title links, which are separate elements.
  - The menu then opens at that point with `NSMenu.popUp(positioning:at:in:)`.
  - The menu is dropped if a newer right-click arrives, the page URL changes, the view changes window or host,
    or the window is hidden while the lookup runs.
  - `ContentView.playbackMenu(_:)` uses the clicked link when it belongs to the current source, through
    `favorites.item(for:)`. Otherwise it falls back to the current page.
- **Limits.**
  - Links inside cross-origin iframes or closed shadow roots resolve to the page.
  - Links to other services or sites fall back to the page.
  - "Copy Link" still copies the page URL.

## Performance

- **Evidence.**
  - Playback reports reach Swift at most once a second during playback, and only when they change.
  - History and session writes to disk are limited to one every 10 s while playing.
  - DOM scans are debounced to 300 ms, and suspended pages skip them.
  - Decoding and rendering run in WebKit's or Chromium's own processes.
- **Not measured.** No Instruments trace was taken. Possible costs to profile first:
  - the full-document `MutationObserver` on very active pages (each scan forces layout through
    `getBoundingClientRect` and `getComputedStyle`);
  - SwiftUI re-renders from per-second `video` updates in views that read `controller.video`.
- **A language rewrite is not justified by this investigation.** Browser rendering and provider JavaScript
  would remain in either architecture, and no profile establishes Swift as the bottleneck. Measure with
  Instruments (Time Profiler plus SwiftUI) during YouTube playback before choosing a rewrite.
- **Alternatives preserving notch coverage.** Keep the borderless full-display window and persistent player.
  If profiling identifies scan costs, narrow the observed DOM subtree and avoid unchanged layout reads.
  If SwiftUI updates dominate, isolate playback-dependent views. For catalog latency, render the first page
  before fetching later pages. These are proposed follow-ups, not measured improvements in this pass.

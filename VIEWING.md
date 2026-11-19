# Streamy viewing experience

## What is included

1. Playback diagnostics: intrinsic resolution, seconds buffered, dropped/total frames when reported, and buffering-event count. Bitrate, HDR status, DRM limits, and network speed are explicitly unknown.
2. Saved quality targets per service, with provider-specific guidance and a Netflix playback-settings link. These are advisory targets; there is no supported universal API to force a provider's stream quality.
3. Remembered Streamy/Safari destinations per service, with a Safari comparison action and Netflix UHD compatibility guidance.
4. Local playback history, progress, completion, and resume. History requires a detected viewing page and finite video duration. Catalog previews are excluded by viewing-page heuristics. Ads are not reliably distinguishable from content, so resume waits for a matching URL and approximately matching duration. Live streams are not saved as resumable episodes.
5. A content-first Home, with Continue Watching, artwork, Watchlist, followed series, upcoming episode dates, and compact service shortcuts. Existing Watchlist data is preserved. Existing page visits do not become fabricated playback progress.
6. Native search across playback history and Watchlist, provider search actions, and optional TMDB movie/series discovery with regional JustWatch availability. TMDB's provided watch link supplies provider links; service search actions are labeled as searches, not direct playback or proof of availability.
7. App-level play/pause, ten-second seek, volume, mute, exposed captions, macOS Now Playing, and media-key handlers. Provider controls remain the fallback for unsupported operations.
8. Picture in Picture when exposed by the player, plus a floating mini-player using the existing window and web view. Mini-player restores the previous window frame on exit. Leave full screen before entering it.
9. Suspension of background media, prevention of unintended overlapping playback, fewer recents writes, and optional unloading after 30 idle minutes. Unloading is off by default and discards in-memory website state, while keeping cookies and the last URL. There are no measured performance claims yet.
10. Automatic viewing mode for detected viewing pages, with hidden app navigation, pointer-revealed controls, keyboard access, and an explicit navigation exit. VoiceOver and focused controls prevent automatic control hiding. Provider layouts, deeply nested frames, shadow-root players, and protected media can limit integration.

## Setup and shortcuts

Open Settings → Catalog discovery and enter a TMDB **API Read Access Token** from https://www.themoviedb.org/settings/api. It is saved in macOS Keychain, not in preferences or repository files. Select the country used for provider availability. Without a token, playback, local library search, and provider search remain usable.

Search terms and selected title IDs are sent to TMDB when catalog discovery is enabled. Posters load from TMDB or provider-supplied artwork URLs. Local viewing history is not uploaded to the catalog. Upcoming episode air dates are not guarantees of regional streaming release dates.

- ⌘K: Search titles.
- ⌘⌥P: Play/pause the selected service.
- ⌘⌥← / ⌘⌥→: Seek backward/forward ten seconds.
- ⇧⌘F: Enter/leave viewing mode.
- Video menu: PiP, Mini-player, Playback Quality, window fitting, and existing video preferences.
- Space: the website's normal playback behavior when its player has focus; app-wide controls are available from the Video menu and media keys.

Quality preferences do not bypass provider restrictions. Netflix's documented UHD requirements are at https://help.netflix.com/en/node/55764. A Safari user-agent string alone does not establish equivalent embedded-WebKit playback support.

## Validation and manual review

Only compile, JavaScript syntax, diff, packaging, and signing checks are performed during implementation. No test code or runtime self-check scaffolding is added. No signed-in provider playback is exercised.

Recommended manual checks before release:

- Play one real title per service; distinguish title playback from trailers and ads. Check diagnostics and compare the same title in Safari on the same display, plan, and quality setting. Record startup time, stalls, resolution, and CPU before claiming an improvement.
- Pause and resume through Home, service switching, window close/reopen, and app relaunch. Confirm the correct episode and position; verify ads do not receive the saved seek. Check completed titles and live playback separately.
- Exercise media keys and Now Playing while Streamy is active, while another app has focus, and while PiP continues during browsing. Confirm one audible service at a time.
- Exercise PiP, viewing mode, provider captions, full screen, mini-player entry/exit, resizing, and display changes. Confirm the provider's controls are recoverable when an app action is unavailable.
- Try each provider search action, including SonyLIV, ZEE5, and JioHotstar; their web routes may change independently of Streamy. Use the provider's own search if its query URL stops working.
- Enter/remove/replace a TMDB token, search rapidly, switch availability country, follow/unfollow a series, and disconnect the network. Check cancellation, empty/error states, subscription versus rental labels, and episode-date caveats.
- With idle unloading enabled, leave a background service suspended for 30 minutes, reopen it, and confirm cookies persist and Continue Watching can restore recorded progress.
- Check narrow windows, light/dark appearance, keyboard navigation, VoiceOver labels, focus while controls auto-hide, and larger system text.

## Credits

Catalog data and posters: TMDB. Regional availability: JustWatch through TMDB. This product uses the TMDB API but is not endorsed or certified by TMDB.

The bundled TMDB logo is the official blue short logo, downloaded from https://www.themoviedb.org/assets/2/v4/logos/v2/blue_short-8e7b30f73a4020692ccca9c88bafe5dcb6f8a62a4c6bc55cd9ba82bb2cd95f6c.svg and converted to PNG without changing its colors or aspect ratio. Attribution appears in Settings → Credits and catalog views.

## Sources and catalog handoff

Home now uses a prominent resume card and popular-film discovery, hides empty library shelves, and keeps source shortcuts compact. Discovery is catalog popularity, not a promise that a film is included in your subscriptions. Title details check availability for the selected country.

Use **Manage sources** in the sidebar (or **Settings → Sources**) to enable FanCode, hide/show sources, or add a custom HTTPS website. Custom sources support a name, a home URL, optional search URL containing `{query}`, additional sign-in domains, and alternate TMDB provider names. Edit preserves the source ID. Existing watchlist/history source strings are retained by the new source model. Each source keeps its existing web view during normal switching.

**Find** opens the named source inside Streamy and fills an exposed search field when possible. If no field is exposed, the app shows the title to search manually. This is a search action, not a fabricated title deep link.

**Choose provider** opens TMDB's supplied watch page in an app sheet. Actual provider navigations, including redirects and new-window links, are handed to the matching persistent Streamy source. Unsupported app-only schemes and network errors have an explicit fallback. Provider availability and deep-link data are documented at https://developer.themoviedb.org/reference/tv-series-watch-providers. A per-source Safari destination still takes precedence.

Additional manual review: add and edit a source, relaunch and confirm it persists, toggle FanCode, check sign-in/subdomains, and open a Loki provider link from the guide. Check both the direct-source search fallback and guide errors. Inspect Home at wide and narrow sizes, including discovery loading/failure and an empty library. These runtime checks have not been performed during implementation.

FanCode's bundled favicon comes from its official homepage: https://www.fancode.com/skillup-uploads/fc-web-logo/favicon.png.

## Movie of the Night destinations and request budget

Enter your **Movie of the Night developer-portal** API key in Settings → Exact streaming links. The key is saved in Streamy's private `.env` file in Application Support (owner-only permissions) and syncs to your other devices through your private iCloud database, along with the TMDB token. This integration uses `https://api.movieofthenight.com/v4` with the documented `X-API-Key` header, not RapidAPI. No key is accepted in chat, logs, or repository configuration.

TMDB remains the search/discovery source. Only explicit actions request paid availability: Check Streaming Links in a title's details, or saving a catalog title to the watchlist (Save in details, or Add to Watchlist from a poster's context menu). The lookup uses its existing `movie/<id>` or `tv/<id>` TMDB identity as an encoded path parameter and `series_granularity=show`; there is no paid title search, country/service discovery, Home prefetch, or episode lookup. The returned `link` is preserved, including its query parameters, and opened directly in a matching Streamy source or in the default browser for an unconfigured provider. An Open button opens the provider page; it does not purchase a rental or subscription. Saving a catalog title looks up its exact provider link (from the weekly cache when fresh, otherwise one counted request) and saves that provider page. Only when no exact link exists for the chosen source, or the lookup fails or no key is configured, does it save a search link, and the confirmation says so and why.

The on-disk `streaming-destinations-v1.json` stores minimal availability fields for up to 500 titles, including all returned countries. Results are reused for seven days across relaunches and country changes. A 404 is cached for one day. Expired offers are excluded. Failed requests do not overwrite successful cached data. Stale cached links remain usable if refresh fails, with their age/error visible. Refresh links is an explicit action labeled as one request.

Concurrent requests for the same title share one task. Closing the sheet does not cancel a paid lookup and cause another request on reopen. No automatic retries or redirects are followed. Per-title failures have a 60-second cooldown, invalid keys pause new calls until replaced, and a 429 pauses calls using Retry-After seconds or a conservative 24-hour default.

A local cap defaults to **900 attempts per UTC calendar month**, configurable up to 1,000. Every attempt, including failed requests/timeouts, is reserved to disk before sending. A storage failure blocks new requests. Replacing/removing the key does not reset usage. This is a local estimate: it excludes use by other apps/devices, can differ from the provider's billing period, and is not the authoritative provider quota. Cached links still work after the cap is reached. No billable requests were made during implementation.

Official contract: https://docs.movieofthenight.com/resource/shows and https://github.com/movieofthenight/streaming-availability-api/blob/main/openapi.yaml.

## Playback layout corrections

Zoom to Fill is now on by default for every source; an explicit per-source override remains available. Streamy never resizes the window to match a video; Fit Window to Video and Auto-Fit were removed so playback, ads, and previews cannot move or resize the app. Viewing mode keeps the same NavigationSplitView/detail host and persistent web view, changing only sidebar visibility. Forced fixed-position theater CSS was removed because it can conflict with provider clipping and player layout.

Browsing uses a single compact navigation row. Transport controls live in an adaptive bottom overlay, with secondary actions in the overflow menu. The web content respects the window safe area. TMDB and availability attribution appear only in Settings → Credits.

Recommended manual checks: add the key through Settings; search and scroll Home while confirming the local attempt count stays unchanged; click one title (one attempt); reopen it and change country (zero new attempts); relaunch and reopen it (cached); use explicit Refresh (one attempt); open and bookmark the exact returned provider URL. Check a missing title, offline stale-cache fallback, cooldown, key rejection, and quota limits when practical. For playback, verify FanCode live video, YouTube shorts, and JioHotstar remain visible when entering/leaving viewing mode; check bottom controls and narrow windows. No runtime/provider validation or test code was added.

## Sidebar during playback

Once video is detected, the split-view sidebar stays collapsed for that source visit. Show navigation, the top-bar sidebar button, and ⌘S open a temporary 240-point navigation drawer over the existing viewport. The drawer does not exit viewing mode, add a header, resize/reparent the web view, or send a playback command. A brief loss of video metadata does not change the viewport width. Close navigation with its close button, by clicking outside, or Escape when the drawer has focus. Selecting a source/library destination closes the drawer. Browsing the library retains the regular split-view sidebar.

Recommended manual check: play a JioHotstar live stream, open/close navigation repeatedly with its button and ⌘S, and confirm the web view's dimensions, playback position, and audio do not change. Check pause/resume, metadata transitions, narrow windows, choosing a source, and returning Home. Only compile/package/signature checks are performed for this change.

## Live playback, recovery, and saved sessions

Live telemetry preserves the distinction between an unknown duration and a browser-reported infinite/live duration. Live streams show their position relative to the player's exposed seekable edge. Go Live seeks inside the last available range and resumes playback; it is unavailable when the provider exposes no live range. The delay is not a claim about broadcast latency. Now Playing identifies live streams without an invented duration. Live streams do not enter the finite-duration Continue Watching list.

Navigation failures, media errors, web-content-process termination, and buffering lasting at least 12 seconds offer explicit recovery. There is no unconditional reload loop. Retry reopens the failed provider page and, where the same on-demand URL and approximate duration are reported, restores the last known position and prior playing/paused state. Recovery does not call the paid destination API. Unsupported/DRM failures retain the Safari fallback.

`session-v1.json` stores the selected library section/source and safe provider page URLs, with reported on-demand progress. Common authentication paths and credential-bearing query/fragment callbacks are excluded. Selecting Last session on launch restores the previous section and lazily reopens source pages; on-demand playback restores paused, and live playback never seeks to an old timestamp. Explicit Home/source launch preferences remain available. Session write/read errors preserve existing files rather than replacing unreadable data.

Manual acceptance to perform separately: verify Go Live and the live-delay label on a provider that exposes infinite duration/seekable ranges, including pause and DVR seeking; interrupt the network, retry, and confirm episode position; terminate a content process and verify the recovery action; relaunch with Last session, Home, and an explicit source; confirm authentication pages and fragments are not persisted. No runtime checks or test code were added for these features.
## Interface refresh, watchlist organization, and discovery on your services

**Home** leads with a compact resume card (about 230 points tall instead of 310–420), then source shortcuts, other unfinished titles, unwatched watchlist items, and discovery. Empty shelves are hidden; a first-run hint is a single row.

**Discovery** has separate Films and Series shelves. Streamy fetches the catalog's official watch-provider lists for the selected country (`/watch/providers/movie` and `/watch/providers/tv`), matches them to the enabled sources by name and alias, and requests `/discover/movie` and `/discover/tv` restricted to those provider IDs with subscription, free, and ad-supported offers. Matching uses each source's existing aliases and custom-source catalog names, plus the same service's ad-supported, kids, premium, and free tiers. Reseller channels ("… Amazon Channel") never match. For discovery, the catalog's plain "YouTube" entry is its rent/buy storefront, so only YouTube Premium and YouTube Free count. A custom source's alias must agree on a trailing "+" (so "Example+" never matches a separate "Example" store). No provider IDs are hard-coded. The provider list is cached on disk for seven days in `catalog-providers-v1.json`; a stale list is reused if refreshing fails. Discovery results are kept in memory for an hour per country, source set, and filter.

When more than one source matches, filter chips narrow discovery to one source. Sources missing from the country's provider list are named in a footnote. If none match, or the list cannot be loaded, the section is titled **Popular Now** and says why. A load failure offers Try Again and is not cached, and a failed refresh keeps the previous shelves with an inline notice. Series discovery leaves out daily news and talk shows. Home discovery and hovering make no Movie of the Night requests; paid lookups happen only on Check Streaming Links or when a title is saved to the watchlist.

**Search** opens with Recently Watched and a poster grid from discovery. Results come in this order: library matches (history and watchlist, deduplicated), catalog posters with an All/Films/Series scope, and labeled source searches. The field is a native search field: Escape clears it, and the clear button works.

**Watchlist** has search (⌘F), a To Watch/Watched/All filter, a source filter, and sorting by date added, title, or source (grouped). Mark a title as watched from its hover checkmark, the context menu, or a VoiceOver action. The choice is stored as an optional `watchedAt` date on each item, so existing `watchlist.json` files load unchanged and item IDs and saved provider URLs are kept. Recorded playback progress appears on matching saved pages. The sidebar badge counts unwatched items.

**Playback controls** sit in a dark-material bottom overlay with a seekable timeline (it seeks once when you release the slider), centered transport, mute and volume, and an overflow menu. That menu holds viewing mode, captions, PiP, mini-player, full screen, Zoom to Fill, quality, and Safari. Browser-reported live streams show their distance from the seekable edge and a Go Live action; other streams without a finite duration show elapsed time with no timeline. Player messages now appear as a floating capsule rather than a bottom inset, so a message no longer changes the web view's height during playback. The browsing bar can toggle whether the current page is in the watchlist.

Recovery uses a floating card with Retry Playback, Safari, and Dismiss actions, so failures do not resize the player. Last Session is the default launch choice for fresh preferences; an existing explicit Home/source choice is retained. Reduced Motion suppresses hover scaling and transport movement.

**Settings** is split into General, Sources, Playback, Discovery, and Credits tabs. TMDB and JustWatch attribution appears only in Credits.

Recommended manual checks: Home and Search at narrow and wide sizes in light and dark appearance. With a token, check country changes, filter chips, a country where some sources aren't listed, and offline behavior with a cached provider list. In the watchlist, mark items watched or to watch, relaunch, and confirm the state persists. Open an older `watchlist.json` without `watchedAt`. During playback, drag the timeline and use arrow keys on it; confirm a player message doesn't resize the video and the playback drawer still overlays without a resize. Only compile and static checks were performed for this change.

## Shelf scrolling

Overflowing horizontal shelves expose Previous Items / Next Items buttons and native horizontal scroll indicators. Buttons move about 80 percent of the visible row and disable at either end; trackpad scrolling stays native. Paging respects Reduced Motion. The shared shelf covers film/series suggestions, saved titles, and source shortcuts.

Recommended manual checks: use both arrow buttons through the first and last suggested titles; swipe horizontally with a trackpad or drag the horizontal scrollbar; resize the window and change the discovery filter; confirm vertical Home scrolling still works. Compile and package checks only; no runtime checks or test code added.

## Language filters, Search, and hidden navigation

Home suggestions and catalog Search share a persisted language menu with English, Hindi, and Marathi, all selected initially. At least one remains selected. Discovery fetches each selected original language separately, merges/deduplicates by title ID, and sorts by popularity; its cache key includes the selection. Regional provider availability stays independent from language. There is no Indian-production filter. Catalog search filters returned titles by original language and offers explicit Load More Results for later pages. Local history/watchlist and source website searches remain independent because they do not expose reliable original-language metadata. Dubbed audio availability is not inferred.

The Search header now has a title, navigation toggle, larger field, and aligned content width. When navigation is hidden, a left-edge handle opens the existing overlay drawer on hover or click; it never resizes the provider viewport. Recently Watched rows have a remove button and context action; Clear History asks for confirmation and saves an empty local history without changing the watchlist.

Recommended manual checks: select each language and combinations on Home/Search, relaunch, and confirm persistence; search a title with mixed-language results and load later pages; open Search directly before Home; hover/click the hidden navigation handle in Search and playback, close the drawer and select a destination; remove individual history rows and clear all, relaunch, and confirm the watchlist survives. No tests or manual runtime checks were added/performed. Discovery uses the official original-language parameter documented at https://developer.themoviedb.org/reference/discover-movie and https://developer.themoviedb.org/reference/discover-tv.


## Watchalong and removal of ambient effects

Ambient mode has been removed from the app menus, preferences API, injected stylesheet, canvas creation, pixel reads, sampling timers, and accent fallback. Existing stored ambient preferences have no effect. Zoom to Fill remains available.

From a source page, use Video → Watchalong → Add Watchalong and choose another source (for example YouTube beside a match on SonyLIV). The same menu appears in the browsing and playback overflow menus. The native split divider resizes the panes. Both explicitly selected sources may play simultaneously; each retains its existing web view, login, and playback state. The watchalong header provides independent playback/audio actions and closes only that pane. Main-window media keys/Now Playing remain assigned to the main source. Other sources remain suspended as before.

Watchalong → Open in Separate Window moves the same watchalong view into a resizable window. Move Watchalong to Display places it on a named connected display; Return to Split View moves it back. Closing the separate window or pressing ⌘W while it is focused ends only the watchalong. Selecting the watchalong's source in the main window first ends the secondary presentation so the same web view is never hosted twice. This supports two different sources; two independent pages from the same source are not supported. Mini-player requires detaching or closing the split pane first. Watchalong placement is not restored after relaunch.

Recommended manual checks: play a match and YouTube together; verify independent mute/pause, seeking for watchalong delay, and main media keys; drag the split divider; detach, select an external display, return to split, and close with the header, title-bar close, and ⌘W; change the main source and choose the secondary source as primary; open Home/Search and return; check picture-in-picture and full screen, monitor unplugging, and restart. Confirm no ambient canvases/container styles are injected. Only compile, script syntax, packaging, and signature checks are performed; no test code or playback runtime checks added.

## Home genre shelves

Browse by Genre adds up to eight populated shelves beneath Films and Series. Genre names/IDs come from the official movie and TV genre lists (kept as separate namespaces and reused in memory for the session). The rows group the existing discovery pool, preserving the selected original languages, sources, availability country, and source filter. Shelves need at least two matching titles and are ordered by the number of available suggestions; titles are ordered by popularity and show Film/Series labels. These are categories from the current suggestion pool, not exhaustive genre catalogs. No additional title-discovery or Movie of the Night calls are made per shelf. Genre-list failures keep Films/Series usable and expose the existing retry action.

Recommended manual checks: verify genre labels against title metadata, horizontal paging and opening a mixed film/series shelf item, switching languages and source filters, and a genre-list network failure with retry. Only compile/package/signature checks are performed; no tests or runtime/provider validation added.


## Explicit streaming-link checks and richer title cards

Opening a title now loads only TMDB metadata/credits and TMDB-reported regional providers. Details include the synopsis, tagline, genres, runtime, rating/vote count, status, season/episode totals, creators/directors, languages, production information, full returned cast with roles/photos, and expandable full crew. Missing metadata is omitted. Movies append credits; series append aggregate credits across episodes. Metadata is cached in memory for one hour (up to 100 titles), independently from exact streaming links.

Movie of the Night lookup is called only by the Check Streaming Links / Refresh Streaming Links button and by saving a catalog title to the watchlist. View lifecycle tasks, country changes, and credential changes never call lookup. Saved results are displayed through a read-only cache accessor, including a stale label where appropriate. Refresh explicitly bypasses freshness; existing deduplication, cooldown, quota, key rejection, cache persistence, and exact destination URLs remain unchanged. Retrying TMDB details/providers cannot consume paid requests.

Recommended manual checks: note the local attempt count, open several movie/series cards, browse all cast/crew, change country, retry metadata/provider failures, and reopen a card; confirm no paid attempts. Click Check once, reopen to see saved links, then explicitly Refresh; confirm the intended attempt count and no double-click duplicates. Check missing credits, aggregate TV roles/jobs, a failed/limited paid check, and bookmarking/opening an exact returned link. Only compilation, static call-site review, packaging, and signature checks performed; no test code or API/runtime verification added.


## Full app windows and consistent navigation

File → New Window (⌘N) opens a complete independent Streamy window on Home. The initial launch window still honors the launch preference. Each window owns its source controllers/web views, search results, discovery state, and watchalong. Two full windows can open different pages on the same source and play simultaneously. Website cookies/sign-ins, watchlist, recents, viewing history, followed series, and saved-session storage remain shared. The paid destination store, deduplicated requests, cache, and monthly accounting are shared across windows. TMDB credentials/settings changes propagate without sharing transient search state.

Menu commands and media keys follow the most recently focused Streamy window (including its detached watchalong). Closing a full window stops that window's playback/watchalong and removes its media-command handlers; other windows continue. When multiple windows view the same title, viewing history reflects the most recent reported progress rather than storing separate histories per window.

Navigation is now always the same 240-point overlay drawer in Home, Search, Watchlist, source browsing, and playback. Click the navigation control or use ⌘S to toggle it. Hover never opens it. The native split-view sidebar has been removed; the overlay is the only navigation drawer and no navigation action changes the content/player width. Closing with the drawer button or outside click and selecting a destination use the same drawer state. This supersedes the earlier hover and library split-sidebar behavior documented above.

Recommended manual acceptance: ⌘N twice, independently navigate/search in each full window, open the same source on different titles, focus each window and verify menus/media keys, and close a playing window without affecting the other. Follow/save/remove items across windows and verify shared state; confirm paid request attempts/cache are shared and still button-only. Exercise a detached watchalong, Settings, and window close/reopen. Toggle navigation via every button and ⌘S in all library/player states; move the pointer over the left edge and verify no automatic opening or content resizing. Compile/package/signature checks only; no test code or runtime feature checks performed.

## Player ownership across full windows and displays

Full-window sessions are now explicitly retained by their WindowGroup UUID, with the same UUID applied to the root view identity. Window view reconstruction retrieves the existing session instead of constructing reference-type stores as SwiftUI State initial values. Closing a full window releases its registered session after playback cleanup.

The WebViewContainer now waits for a real window and nonzero bounds before attaching/sizing the player, reapplies sizing on layout/frame changes, and requests display on backing-display changes. A normal app window cannot take a web view from a different visible window. Explicit watchalong detach/return is the only cross-window transfer path; retired hosts and hosts whose player has been transferred cannot reclaim it during later updates. No navigation, reload, pause, seek, or source recreation is triggered by these host/layout callbacks.

Recommended manual acceptance: play in window A on one display, use ⌘N for B, move B to a second display, open the same source with a different title, and repeatedly switch focus/move both windows. Confirm A stays visible and both pages remain independent. Repeat with full screen, mixed display scaling, display disconnect, and watchalong detach/return. Compilation and package/signature checks only; this external-display playback reproduction remains unverified and no test code was added.


## Fullscreen ownership, window placement, and FanCode fill

Actual player fullscreen is enabled again. Streamy's Full Screen Video action (⌥⌘F) requests fullscreen on the focused source's video/frame; provider fullscreen buttons work through WebKit. Full Screen Window and the standard macOS window shortcut (⌃⌘F) remain distinct operations. The earlier change disabling element fullscreen has been reverted because it enlarged the app without expanding the video.

WKWebView.fullscreenState is observed explicitly. As documented in the SDK, WebKit moves the web view into its fullscreen window and leaves a placeholder. The native host does not reparent, size, or redraw the player during entering/fullscreen/exiting states; it resumes normal attachment/layout after WebKit restores the view. Mini-player also respects the native player fullscreen state. Presentation-window focus routes commands/media keys back to the correct owning app session, including a fullscreen watchalong. ⌘W exits player fullscreen first. Moving a watchalong between windows requires exiting fullscreen first.

Launch navigation runs once per window session, so view reappearance during fullscreen cannot restore another window's recently saved Home/source selection. Independent window identities, explicit new-window display placement, disabled automatic tabbing/tiling, and transition guards remain in place. macOS controls Space switching.

FanCode Zoom to Fill applies reversible, inline-important object-fit and video width/height/max-size overrides to the video only, including embedded frames. A video-style observer reapplies fill if the provider rewrites its inline sizing; it writes only changed values and restores provider styles when disabled or when the selected video changes. No fixed-position player container, document scrolling override, ambient effect, reload, or video extraction is used.

Recommended manual acceptance: use Full Screen Video on a playing FanCode match, toggle Zoom to Fill off/on, and verify cropping within the player. Repeat fullscreen on a second source/window on another display; switch focus and exit either fullscreen independently. Open ⌘N while A is fullscreen and confirm A stays on its title and visible; return from fullscreen without a launch redirect. Check player ad transitions, command/media-key routing, external-display placement, and watchalong fullscreen entry/exit. Compile, script-syntax, package, and signature checks only; the exact signed-in multi-display playback reproduction remains unverified. No tests or paid API calls were added for verification.

### Full-screen video around the notch

Native window full screen and WebKit element full screen both stop at `NSScreen.safeAreaInsets` (Apple documents this for `toggleFullScreen`; WebKit's `WKFullScreenWindowController` sizes to `safeScreenFrame`). Resizing WebKit's full-screen window or its views after entry did not move the video above the camera strip, so that approach was removed.

With Video → Full Screen Video Around Notch on (the default), Full Screen Video on a display with a top safe-area inset moves the service's persistent web view into a borderless window spanning `NSScreen.frame`, like IINA's legacy full screen without its camera-housing offset. This applies to Streamy's command (menu, ⌥⌘F, playback controls, context menu) and to the page's own requests: a page-world script wraps `requestFullscreen`, `webkitRequestFullscreen`, and `webkitEnterFullscreen`, and asks Streamy first, so provider buttons, double-click, and keyboard shortcuts use the same window. Requests without user activation, or ones Streamy declines (no notch, option off, Picture in Picture, already in WebKit full screen), call the original function. A page request while the window is up exits it, so provider buttons act as toggles.

In that window, isolation pins the provider's player box (the highest ancestor that closely wraps the video) to the viewport, so its controls stay visible above the video. Boxes between that player and the video are stretched to it as well (100% size, no padding or margin), because YouTube otherwise keeps a 16:9 inner player and lifts its control bar about 145 points above the screen's bottom edge; the video itself is pinned inside it and, with Zoom to Fill, uses `object-fit: cover` to reach the strip beside the notch. Only the frame that owns the active video isolates; an embedded frame notifies its parent with `postMessage`, and the parent pins that frame element instead of its own content. Isolation neutralizes ancestor transforms, containment, `overflow`, and `border-radius` (crossing shadow roots): YouTube's rounded player otherwise kept clipping the full-screen video layer to its inline rectangle. The borderless video window sits above the menu bar and status items on its original display, including while another display has focus. When the user switches to an app that has a window on that display, it steps back to a normal window level so that app is not hidden behind the video, and returns above the menu bar when Streamy is active again. Moving the web view between windows no longer leaves YouTube's search field focused, and if SwiftUI replaced the original host while the video was full screen, the current host takes the player back. Streamy does not change app-wide menu/Dock presentation options. The other display retains normal menu and Dock behavior. The window stays pinned to its original display ID and rejects pointer events outside its frame. Escape, ⌥⌘F, ⌘W, or Full Screen Video again returns the web view to its original host and window. Screen-parameter notifications only re-apply the original display frame; the mode exits only if that display disappears. The physical camera housing still covers part of the image.

Verified on 29 Oct 2026 on the built-in notched display with YouTube via Video → Full Screen Video ; later on-screen checks confirmed entry through YouTube's button, double-click, `f`, and ⌥⌘F, exits through Escape, ⌥⌘F, ⌘W, and YouTube's button, Zoom to Fill letterboxing when off, and YouTube's control bar at the screen's bottom edge: the window spans 1728×1117 at y=0, the menu bar is hidden, and screen captures show video pixels from the top row across the full width; Escape returns the page to its window with normal layout while playback continues.

Limits: the player-box heuristic depends on provider markup; when no close-fitting ancestor exists, only the video is shown and provider controls stay hidden. Build, package, and signature checks do not establish visual success. Manual acceptance: on the built-in display, enter with YouTube's own button, double-click, `f`, and ⌥⌘F; confirm video beside the notch, usable provider controls, and exit with Escape, the provider button, and ⌥⌘F. Repeat on a DRM source and an embedded-frame player, from a watchalong window, on an external display (expect WebKit full screen), after switching apps, and while unplugging a display.

## Stable viewing mode and lighter rendering (31 Oct 2026)

Viewing mode (which hides the docked sidebar) now follows a per-source watching state instead of each video report. It starts only when a long or live title is actually playing on its player page (YouTube `/watch`, Netflix `/watch/`, JioHotstar `…/watch`, SonyLIV `?watch=true`) or when the video covers at least half the page. Browse-page trailers and live hover previews no longer hide the sidebar. Once started, it holds through pauses, ad breaks, player element swaps, and brief metadata gaps on the same title. It ends 1.5 s after leaving the title, or 8 s on a player page so an autoplaying next episode does not flash the sidebar. Turning viewing mode off lasts for that title and no longer resets when the video briefly disappears. The docked sidebar now stays available down to an 820 pt window, so a half-screen tile on the built-in display keeps it.

Menus and the main window read capability flags that change only when a capability changes, not per-second playback progress, so the window and menu bar no longer re-render every second during playback. Custom-source definitions and service icons are decoded once instead of on every render. Preference writes re-render sources only when source settings change. Suspended background sources skip the page script's layout scans. Opening a page in Safari pauses, but no longer suspends, the source on screen, and focusing a window resumes its visible source.

Checked on 31 Oct 2026 on the built-in notched display with YouTube: Home → song → Home → second song, and a song chosen from YouTube's list after a full-screen round trip, each played unmuted. The docked sidebar did not reappear while switching songs inside YouTube, came back about a second after returning to YouTube's home page, and stayed while a live thumbnail previewed. The full-screen window dropped to a normal level while T3 Code was frontmost and returned above the menu bar when Streamy was reactivated.


## JioHotstar in Streamy Player (bundled Chromium engine)

JioHotstar now plays in **Streamy Player**, a castLabs ECS (Chromium) player bundled inside Streamy at `Streamy.app/Contents/Helpers/Streamy Player.app`. Every other source stays on WebKit inside Streamy's window. Settings → Playback → JioHotstar → Player switches between "Streamy Player (Chromium)" (the default) and "Built-in (WebKit)". No other source offers the choice yet: Netflix documents UHD only in Safari, and nothing has been measured for the others. Design and evidence are in `docs/playback-engine-plan.md`.

**What you see.** macOS cannot embed one process's view in another's window, so the video plays in the player's own native window, placed over Streamy's window the first time it opens. Streamy's window shows a JioHotstar pane instead of a web page. It has the player's status, the title with artwork and position (or live status), play/pause, ±10 s, mute, Picture in Picture when the page offers it, Full Screen Video, back/forward/reload, and **Show Player Window**. No WKWebView is ever created for JioHotstar in this mode.

**Full screen.** The provider's own full-screen button, Streamy's ⌥⌘F, or the pane's button puts the page into real Chromium HTML full screen. With Full Screen Video Around Notch on, the player shows it in a borderless window spanning the whole physical display, including the strip beside the camera. Escape and the provider's button exit. Zoom to Fill and Around Notch are Streamy's settings, and the player follows them; changing either in the player's own menu writes it back to Streamy.

**What keeps working.** Home, Search, Watchlist, History, resume from History (position restored through the player), saved sessions, recents, and the Video menu's transport commands all work as before. Links from Search or other apps open in the player. A link inside the player to another source (for example YouTube) opens that source in Streamy's window. Other links go to the default browser. Recovery messages and Retry appear in the pane; if the player crashes, Retry relaunches it and restores the position.

**One player at a time.** Streamy launches the player on demand, as a child process controlled over a private stdin/stdout pipe. It quits when Streamy quits (or crashes). Closing the player window (red button, ⌘W in the player, or ⌘W in Streamy on the JioHotstar pane) pauses the video and hides the window; the page and sign-in stay for next time. Quitting Streamy Player (⌘Q in the player) is treated as deliberate, and selecting JioHotstar again reopens it. Playback that starts in the player pauses whatever Streamy was playing, and playback that starts in Streamy pauses the player. Picture in Picture is exempt, as before.

**Sign-in and data.** The player has its own Chromium profile in `~/Library/Application Support/Streamy Player`, shared with the standalone Streamy Player build. Nothing is copied between it and Streamy's WebKit data. Sign in to JioHotstar once in the player window. "Clear Data…" in Settings clears only WebKit data. Only one copy of the player can use the profile at a time. If a standalone Streamy Player is already open, the pane says so and offers to show it, so you can quit it and try again; Streamy never quits it for you.

**Not available for JioHotstar in this mode.** Mini-player, Music Mode, and Play in Background are disabled because they act on Streamy's window, not the player's. JioHotstar is also not offered as a Watchalong pane, because it has no page in Streamy's window; it can still be the main source beside a WebKit watchalong. Viewing mode does not hide the sidebar for it. Media keys and Now Playing for JioHotstar come from Chromium's own system integration in the player process, and Streamy clears its own Now Playing entry while JioHotstar plays so there is one owner. This handoff has not been verified at runtime.

**DRM status.** The player carries castLabs' development VMP signature. JioHotstar played on this Mac with it (see the plan's runtime evidence), but production acceptance in general, subscription titles, resolution and UHD, and long-session stability are not established. A production VMP signature needs the owner's castLabs EVS account (`STREAMY_EVS_SIGN=1 scripts/build-app.sh`).

**Building.** `cd player-host && npm ci` once, then `scripts/build-app.sh` from the repository root builds the player, embeds it, signs Streamy without `--deep` (the player is already signed inside out after VMP signing), runs `codesign --verify --deep --strict`, and checks the embedded VMP signature when `STREAMY_VMP_PYTHON` points at a Python with `cryptography` and `macholib`. `STREAMY_WITHOUT_PLAYER=1` builds without it (all sources on WebKit). Player logs go to `~/Library/Logs/Streamy/Streamy Player.log`.

Recommended manual acceptance: select JioHotstar from the sidebar with no player running, and with the window closed; resume a JioHotstar title from History; open a hotstar.com link from another app; ⌥⌘F and the provider's button, then Escape; toggle Zoom to Fill and Around Notch in Streamy and in the player; play YouTube in Streamy while JioHotstar plays and the reverse; media keys during each; ⌘W on the pane and in the player; ⌘Q the player, then reselect JioHotstar; open the standalone Streamy Player first and select JioHotstar (busy message); switch the engine to WebKit and back in Settings; quit Streamy while the player plays and confirm the player exits.

## iCloud sync and the iPhone/iPad app

The watchlist (with watched state), viewing history, followed series, the Home and Search settings (country, languages, visible services and their order, discovery filter, YouTube shelf), the TMDB token and the Movie of the Night key sync through your private iCloud database (container `iCloud.com.aditya.streamy`). Window, sidebar and viewing settings, sessions, recents and service sign-ins stay on each device. The newest edit of an item wins; deleting an item deletes it everywhere. Sync needs a build signed with the iCloud entitlement (see `scripts/build-app.sh`, `STREAMY_PROVISIONING_PROFILE`); other builds work as before, without sync.

The iPhone/iPad app (`ios/`, generate the project with `xcodegen`) opens titles in that device's own streaming apps, so subscriptions stay per device. The Movie of the Night monthly cap is counted per device: 700 on the Mac and 300 on iOS by default, together under the account's 1,000.

**Play On** (watchlist, Home and History context menus on the Mac) lists your iPhones and iPads that run Streamy. Choosing one sends a notification to it; tapping the notification opens the title in that device's streaming app. Requests older than an hour are ignored.

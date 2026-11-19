# PIID — Streamy for iPhone & iPad with CloudKit sync and Play-on-device
> **Source request:** "I now have an Apple developer sub, so it's time to build Streamy for iPhone and iPad. I want the watchlists to sync — maybe we create a server for this and push to the VPS. The apps still need to be installed and subs should still be per device." Follow-ups: sync everything seen on Home, Watchlist and Search; a Mac button to play on iPhone/iPad; use Movie of the Night for exact links (key already set). — Aditya, 2026-11-19

# 1. Context
## Problem
Streamy only runs on macOS (`Package.swift` → `.macOS(.v15)`), and all of its state lives in local JSON files under `~/Library/Application Support/Streamy/`. Something saved on the Mac doesn't exist on the iPhone or iPad, and there's no way to start a Mac title on another device.

## Why this needs a fix
The owner wants to browse and save titles anywhere and watch on whichever device is at hand. Each device keeps its own streaming subscriptions and logins: Netflix, Prime and the others are signed in in that device's native apps.

## Goal
- A universal iPhone/iPad Streamy app, distributed through TestFlight, showing the same Home, Watchlist and Search as the Mac.
- Tapping Play on iOS opens the **native** streaming app on the exact title. There's no in-app playback on iOS.
- Sync uses CloudKit through the owner's Apple ID. Single user, **no server, nothing on the VPS**.
- A Mac "Play on iPhone/iPad" button sends a push notification to the chosen device. Tapping it opens the native app on that title.

# 2. References & Blast Radius
Read in this order (data flows from storage → stores → views → build):

- Storage root and file naming: `FavoritesStore.defaultFileURL()` [Sources/Streamy/Models/Favorites.swift:113]. Every store derives its file from this directory.
- Watchlist model and store: `FavoriteItem` [Favorites.swift:63], `FavoritesStore` add/remove/setWatched/load/save [Favorites.swift:97-249]. Items are keyed by `UUID`, and the URL is normalized by `PlaybackHistory.normalizedURL`.
- Playback history (capped at 100): [Sources/Streamy/Models/PlaybackHistory.swift:4, :27, :63]. Item id is `"service:url"`.
- Followed series (max 20): [Sources/Streamy/Models/FollowedSeriesStore.swift].
- Credentials: `.env` file holding `TMDB_TOKEN`, `MOTN_API_KEY` [Sources/Streamy/Models/LocalCredentials.swift]. These are plain-file key/value pairs, **not** the Keychain. `VIEWING.md:68` is wrong about this.
- TMDB catalog client: [Sources/Streamy/Models/CatalogStore.swift:134, token at :239, request at :490].
- Movie of the Night client: [Sources/Streamy/Models/StreamingDestinations.swift]. Monthly local cap is at :88 (default 900, max 1000). Only `lookup` sends requests (:130), and only on explicit actions. Cache is ≤500 entries.
- **Highest-value pattern:** `CatalogTitleMenu.save` [Sources/Streamy/Views/CatalogTitleMenu.swift:57-91]. It already resolves the Movie of the Night exact link and stores **it as the watchlist item's `url`**. It depends on `WebViewStore.source(for:)` and `store.services`, which are Mac-side, so extract that mapping.
- Home composition: [Sources/Streamy/Views/LibraryHome.swift:25-69] (subs shelf, watchlist "up next", discovery, upcoming, following). Search: [Sources/Streamy/Views/LibrarySearch.swift]. Detail with exact links: [Sources/Streamy/Views/CatalogDetail.swift:84, :408-428].
- `@AppStorage` keys that drive Home and Search: `catalogCountry`, `catalogLanguages`, `discoveryFilter`, `visibleServices`, `serviceOrder`, `homeShowsSubscriptions`. Run `grep -rn "@AppStorage" Sources`.
- YouTube subs feed, which uses the WKWebView cookie store: [Sources/Streamy/Models/YouTubeSubscriptions.swift:49, :69-71]. It works on iOS unchanged once the user signs in inside a WKWebView.
- Only AppKit dependency in Models: `StreamingService.iconImage` (`NSImage`) [Sources/Streamy/Models/StreamingService.swift:1, :77-83].
- Store wiring: [Sources/Streamy/StreamyApp.swift:16], [Sources/Streamy/Web/WebViewStore.swift:56].
- Signing: [scripts/build-app.sh:96-97] uses ad-hoc signing (`-`) by default, and the bundle id is `com.aditya.streamy` (:16).
- Apple docs: CKSyncEngine (WWDC23 "Sync to iCloud with CKSyncEngine"), `CKQuerySubscription`, `UIApplication.open(_:options:[.universalLinksOnly: true])`.

Footer: written 2026-11-19 11:30 IST at commit `1b53701`. The working tree had uncommitted edits in CatalogStore, Favorites, PlaybackHistory, CatalogDetail, CatalogTitleMenu, ContentView, WebViewContainer and WebViewStore. Commit or land those first. If repo behavior has drifted since this commit, stop, flag it to the user, and rework this piid.

# 3. Analysis
## Solution
- **StreamyCore library target** in `Package.swift` (platforms `.macOS(.v15)`, `.iOS(.v18)`). It holds the stores (Favorites, PlaybackHistory, FollowedSeries, CatalogStore, StreamingDestinations, LocalCredentials, PageTitle, YouTubeSubscriptions, StreamingService) and the new sync layer. The Mac executable depends on it. `iconImage` moves into a platform extension (`#if canImport(AppKit)` / UIKit).
- **Sync = `CKSyncEngine`**, private database, one custom zone `Streamy`. The JSON files remain the local source of truth. On each mutation the store tells the engine the record id changed. When a fetch arrives, the change is applied to the store and saved.
  - Record types: `WatchlistItem` (id = UUID), `HistoryItem` (id = existing `service:url`, hashed if needed), `FollowedSeries` (id = `CatalogTitle.key`), `Settings` (one record: the six `@AppStorage` keys plus `tmdbToken` and `motnKey`), `PlayRequest` (see below).
  - Conflicts: compare `modifiedAt` per record and keep the newest. Deletes propagate.
  - First launch with an empty zone: upload all local data. If the zone has data, merge by id.
- **Movie of the Night:** reuse `StreamingDestinations` as-is in Core. Watchlist items already carry the exact link (CatalogTitleMenu.save), so iOS watchlist playback needs **zero** paid requests. iOS detail/search screens call `lookup` only on explicit open, as the Mac does. The per-device cap becomes Mac 700 / iOS 300 (change only the default at :88, by platform) so the combined total stays under 1000.
- **iOS app:** an Xcode project at `ios/StreamyMobile.xcodeproj`, one universal iPhone/iPad target that depends on the local package's `StreamyCore`. SwiftUI screens:
  - Home: subs shelf, watchlist up next, upcoming, following, discovery and genres
  - Watchlist: filter, sort, watched, remove
  - Search
  - Title detail: exact links and save
  - History: read-only
  - Settings: country, languages, services, YouTube sign-in, key status
  - Visual language follows the Mac app's components, re-implemented for touch rather than shared.
- **Play on iOS:** `UIApplication.shared.open(url, options: [.universalLinksOnly: true])`. On `false`, open normally (Safari). If there's no exact link, use `service.searchURL(for:)`.
- **YouTube on iOS:** a Settings → "Sign in to YouTube" sheet with a WKWebView on `accounts.google.com` → youtube.com, using `WKWebsiteDataStore.default()`. After that, `YouTubeSubscriptions.refresh` works unchanged.
- **Play on device (Mac → iOS):**
  - Each iOS install writes a `Device` record (id = `identifierForVendor`, name = `UIDevice.current.name`, model) on launch.
  - The Mac button "Play on…" (in the watchlist item menu and title detail) lists those devices and writes a `PlayRequest {deviceID, title, url, service, createdAt}`.
  - Each iOS device registers a `CKQuerySubscription` on `PlayRequest` where `deviceID == self`, with an alert notification ("Play *%title*"). Tapping it opens the url as above and deletes the request.
  - Requests older than 1 hour are ignored and deleted.
  - Use a separate record path from CKSyncEngine (plain `CKDatabase` saves in the same zone or the default zone), so the alert subscription stays simple.
- **Signing:** both apps use team ID + iCloud container `iCloud.com.aditya.streamy` + push (`aps-environment`). The Mac `build-app.sh` must embed a provisioning profile and entitlements, because CloudKit fails on ad-hoc builds. iOS ships through TestFlight.

## Iterations
**Preliminary solution:** a custom sync server on the owner's VPS with a watchlist API, built and run alongside an iOS port of the Mac app.

**Findings:**
- Single user, Apple-only devices: use the CloudKit private DB. No auth, hosting or backups to build. The VPS is dropped (user confirmed).
- iOS can't ship the castLabs Chromium player, and WKWebView DRM for Netflix and Hotstar is unreliable: iOS hands off to native apps (user confirmed). This is also what keeps subscriptions per device.
- Data volume is tiny (history ≤100, followed ≤20, watchlist ~hundreds, MOTN cache ≤500 and not synced): CKSyncEngine without a SwiftData/Core Data migration. The existing JSON stores stay.
- `NSUbiquitousKeyValueStore` was considered as the laziest option, but whole-array last-writer-wins loses concurrent adds and has a 1024-key limit: rejected for collections.
- `CatalogTitleMenu.save` already stores the MOTN exact link as `FavoriteItem.url`: no new model field is needed, and synced items are playable on iOS for free.
- The MOTN cap is per device (900 default) against a 1000/month account limit: split it 700/300.
- Home and Search are computed from TMDB plus settings: syncing the settings and token makes them match, so nothing computed needs syncing.
- iOS can't launch apps from the background: Play-on-device works through a tappable push notification (user chose this over Handoff).
- The YouTube feed uses WKWebView cookies: a per-device YouTube sign-in on iOS (user chose this over syncing the Mac feed).
- Only `StreamingService.iconImage` blocks the Models from compiling on iOS. Separately, `CatalogTitleMenu.save` reaches into `WebViewStore`, so extract `source(for:)` and the enabled services into Core.
- CloudKit requires real signing with entitlements: the Mac build script must change.

# 4. Implementation Instructions
One agent, in order. The steps are in one repo and depend on each other. Land a PR to `main` after each numbered step; per repo memory, PRs are merged and the Mac app rebuilt and installed without asking.

1. **Extract StreamyCore.**
   - Add a `StreamyCore` library target. Move the model files listed in §3 into it, mark the needed API `public`, and split `iconImage` by platform.
   - Move the option→service mapping used by `CatalogTitleMenu.save` (`WebViewStore.source(for:)`) and the "enabled services" list into Core.
   - Verify: `swift build` for macOS passes, the Mac app behaves the same, and `swift build --triple arm64-apple-ios18.0-simulator` (or an Xcode iOS build of the package) compiles Core.
2. **Signing + entitlements (Mac).**
   - Create the iCloud container `iCloud.com.aditya.streamy`, enable CloudKit and Push on App ID `com.aditya.streamy`, and add a Mac development/Developer ID provisioning profile. Ask the owner to do these portal steps or approve them.
   - Update `build-app.sh` to copy the profile to `Contents/embedded.provisionprofile` and sign with `--entitlements` (icloud-container-identifiers, icloud-services CloudKit, aps-environment). Keep the player-helper signing as it is.
   - Verify: `codesign -d --entitlements -` shows the keys, and the app launches.
3. **Sync engine in Core.**
   - Add `SyncEngine` (a CKSyncEngine wrapper). Persist its state serialization next to the JSON files (`sync-state.json`).
   - Give each store a `didChange(ids:)` hook and an `apply(remote:)` method. Add `modifiedAt` to `FavoriteItem` as an optional field, so old files still decode; `PlaybackItem` already has `updatedAt`.
   - Move the six `@AppStorage` keys plus the two credentials into a `Settings` record. Mirror incoming values back into `UserDefaults` and `LocalCredentials` so the existing views stay as they are.
   - Verify on the Mac: add, remove and mark-watched show up in the CloudKit Console (development env). Deleting local JSON and relaunching restores the data from the cloud.
4. **MOTN cap split.** Make the default cap 700 on macOS and 300 on iOS (StreamingDestinations.swift:88). Keep the user override. Fix `VIEWING.md:68` to say the key is stored in the `.env` file.
5. **iOS app shell.**
   - Create `ios/StreamyMobile.xcodeproj`: universal target, bundle `com.aditya.streamy.mobile` (or the same id if the owner prefers), same iCloud container, push, iOS 18.
   - Wire the Core stores and SyncEngine. Build the screens from §3. Play uses the universal-links-only open with a fallback.
   - Verify on a real iPhone and iPad: Mac edits appear within seconds of foregrounding, and iOS edits appear on the Mac.
6. **YouTube sign-in on iOS.** Add the WKWebView sign-in sheet in Settings. Verify that the subs shelf fills after sign-in.
7. **Play on device.**
   - Add `Device` records on iOS and a `PlayRequest` query subscription with an alert body. Handle the tap in the app delegate / `UNUserNotificationCenterDelegate`, then delete the request.
   - Add a Mac "Play on ‹device›" menu in the watchlist item context menu and in title detail.
   - Verify that a Mac click puts a notification on the iPad, and tapping it opens the native app on the title.
8. **Link handoff audit.** On a device with each app installed, open one exact MOTN link per service: Netflix, Prime Video, JioHotstar, SonyLIV, ZEE5, FanCode, YouTube. Record which ones open the app on the title, which open its home screen, and which open Safari. Report the table in the PR. Only fix things inside Streamy, for example a known URL rewrite.
9. **TestFlight.** Archive the iOS target, upload, and add the owner as an internal tester. Production CloudKit schema: deploy dev → prod in the CloudKit Console before the TestFlight build, because TestFlight uses the production environment.

# 5. Miscellaneous
- **Go-live blockers:** the owner has to finish the Apple Developer portal setup (container, App IDs, profiles, push key/cert) and push the CloudKit schema to production.
- Edge cases:
  - iCloud signed out → stores keep working locally and Settings shows "iCloud sync off".
  - A `canPersist == false` store must never push or overwrite cloud data.
  - A `PlayRequest` for a device that's no longer around expires after 1 hour.
- Not in this round: an iOS "continue watching" writer (native apps don't report progress), a shared MOTN cache across devices, Apple TV, and a web view of the watchlist.

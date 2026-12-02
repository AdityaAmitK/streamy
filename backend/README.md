# Streamy backend (Convex)

The only home of each Streamy account's data, plus the catalog relay for every Streamy app.

- Accounts: WorkOS AuthKit (Google sign-in). `/auth/*` in `convex/http.ts` exchanges and refreshes tokens.
- `sync.ts`: watchlist, history, followed series and synced settings, one `syncItems` row per item. Apps push edits
  (newest `modified` wins) and subscribe to `sync:changes` after the last `seq` they applied.
- `devices.ts`: every device signed in to an account. `play.ts`: "Play On" requests between them. Open apps
  subscribe to `play:pending`; `push.ts` wakes closed Apple devices through APNs (`APNS_KEY`, `APNS_KEY_ID`,
  `APNS_TEAM_ID`). Android and web will use Firebase Cloud Messaging (`pushService: "fcm"`).
- Catalog relay: holds the TMDB and Movie of the Night keys, so users need none. Movie of the Night responses are
  cached in `relayCache` (each lookup is paid); TMDB passes straight through with `Cache-Control` for the apps.
- `GET /tmdb/3/<path>`: the TMDB v3 paths listed in `convex/http.ts`; anything else returns 404.
- `GET /motn/shows/<movie|tv>/<id>`: Movie of the Night lookups, cached seven days, capped per UTC month by
  `MOTN_MONTHLY_CAP` (default 900).

Production (self-hosted on VPS): `https://streamy-site.adityakinjawadekar.com` / `https://streamy-api.adityakinjawadekar.com` (set in `Sources/Streamy/Models/StreamyRelay.swift` and `web/src/lib/config.ts`).

```sh
npm ci
npx convex dev --once        # push to the dev deployment
npx convex deploy -y         # push to production
npx convex env set --prod --from-file <file>   # TMDB_TOKEN, MOTN_API_KEY, APNS_*, optional MOTN_MONTHLY_CAP
```

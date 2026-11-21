# Streamy backend (Convex)

Catalog relay for every Streamy app. It holds the TMDB and Movie of the Night keys, so users need none, and caches
responses in `relayCache` so one upstream request serves everyone.

- `GET /tmdb/3/<path>`: the TMDB v3 paths listed in `convex/http.ts`; anything else returns 404.
- `GET /motn/shows/<movie|tv>/<id>`: Movie of the Night lookups, cached seven days, capped per UTC month by
  `MOTN_MONTHLY_CAP` (default 900).

Production: `https://outstanding-ocelot-249.convex.site` (set in `Sources/Streamy/Models/StreamyRelay.swift`).

```sh
npm ci
npx convex dev --once        # push to the dev deployment
npx convex deploy -y         # push to production
npx convex env set --prod --from-file <file>   # TMDB_TOKEN, MOTN_API_KEY, optional MOTN_MONTHLY_CAP
```

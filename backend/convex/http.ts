import { httpRouter } from "convex/server";
import { internal } from "./_generated/api";
import { httpAction } from "./_generated/server";

const HOUR = 60 * 60 * 1000;
const DAY = 24 * HOUR;
// A Convex document holds at most 1 MiB; larger responses are relayed but not cached.
const MAX_CACHED_BODY = 900_000;
const MAX_QUERY = 1_000;

/** The TMDB v3 paths Streamy calls, with how long each response stays fresh. Anything else is refused. */
const TMDB_ROUTES: [RegExp, number][] = [
  [/^search\/multi$/, 6 * HOUR],
  [/^genre\/(movie|tv)\/list$/, 7 * DAY],
  [/^discover\/(movie|tv)$/, 6 * HOUR],
  [/^watch\/providers\/(movie|tv)$/, 7 * DAY],
  [/^(movie|tv)\/\d+\/watch\/providers$/, 12 * HOUR],
  [/^(movie|tv)\/\d+$/, DAY],
];
const MOTN_ROUTE = /^(movie|tv)\/\d+$/;
const MOTN_TTL = 7 * DAY;

const json = (body: string, status = 200, extra: Record<string, string> = {}) =>
  new Response(body, {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "public, max-age=300", ...extra },
  });
const failure = (message: string, status: number, extra: Record<string, string> = {}) =>
  json(JSON.stringify({ error: message }), status, { ...extra, "Cache-Control": "no-store" });

/** The query string sorted by name, so the same request always shares one cache entry. */
function canonicalQuery(url: URL, drop: string[] = []): string {
  const params = [...url.searchParams.entries()].filter(([name]) => !drop.includes(name));
  params.sort(([a, va], [b, vb]) => (a === b ? va.localeCompare(vb) : a.localeCompare(b)));
  return new URLSearchParams(params).toString();
}

const tmdb = httpAction(async (ctx, request) => {
  const url = new URL(request.url);
  const path = url.pathname.replace(/^\/tmdb\/3\//, "");
  const ttl = TMDB_ROUTES.find(([pattern]) => pattern.test(path))?.[1];
  if (ttl === undefined) return failure("Unsupported catalog path.", 404);
  const query = canonicalQuery(url, ["api_key"]);
  if (query.length > MAX_QUERY) return failure("Query too long.", 414);

  const key = `tmdb:${path}?${query}`;
  const hit = await ctx.runQuery(internal.relayStore.cached, { key });
  if (hit) return json(hit.body, hit.status, { "X-Streamy-Cache": "hit" });

  const token = process.env.TMDB_TOKEN;
  if (!token) return failure("The catalog relay is not configured.", 503);
  const upstream = await fetch(`https://api.themoviedb.org/3/${path}${query ? `?${query}` : ""}`, {
    headers: { Authorization: `Bearer ${token}`, Accept: "application/json" },
  });
  const body = await upstream.text();
  // Only successful responses are shared; errors pass through uncached so a retry can succeed.
  if (upstream.status !== 200) return failure("Catalog request failed.", upstream.status === 404 ? 404 : 502);
  if (body.length <= MAX_CACHED_BODY) await ctx.runMutation(internal.relayStore.store, { key, status: 200, body, ttlMs: ttl });
  return json(body, 200, { "X-Streamy-Cache": "miss" });
});

const motn = httpAction(async (ctx, request) => {
  const url = new URL(request.url);
  const id = decodeURIComponent(url.pathname.replace(/^\/motn\/shows\//, ""));
  if (!MOTN_ROUTE.test(id)) return failure("Unsupported title identifier.", 404);

  const key = `motn:${id}`;
  const hit = await ctx.runQuery(internal.relayStore.cached, { key });
  if (hit) return json(hit.body, hit.status, { "X-Streamy-Cache": "hit" });

  const apiKey = process.env.MOTN_API_KEY;
  if (!apiKey) return failure("The links relay is not configured.", 503);
  // Every attempt counts, as the provider bills it, so the cap holds even when requests fail.
  const cap = Number(process.env.MOTN_MONTHLY_CAP ?? "900");
  if (!(await ctx.runMutation(internal.relayStore.reserve, { service: "motn", cap }))) {
    return failure("The monthly link lookup budget is used up.", 429, { "Retry-After": "86400" });
  }
  const upstream = await fetch(
    `https://api.movieofthenight.com/v4/shows/${encodeURIComponent(id)}?series_granularity=show`,
    { headers: { "X-API-Key": apiKey, Accept: "application/json" } },
  );
  const body = await upstream.text();
  if (upstream.status === 200 || upstream.status === 404) {
    if (body.length <= MAX_CACHED_BODY) {
      await ctx.runMutation(internal.relayStore.store, { key, status: upstream.status, body, ttlMs: MOTN_TTL });
    }
    return json(body, upstream.status, { "X-Streamy-Cache": "miss" });
  }
  if (upstream.status === 429) return failure("The link lookup service is rate limited.", 429, { "Retry-After": upstream.headers.get("Retry-After") ?? "3600" });
  return failure("Link lookup failed.", 502);
});

const http = httpRouter();
http.route({ pathPrefix: "/tmdb/3/", method: "GET", handler: tmdb });
http.route({ pathPrefix: "/motn/shows/", method: "GET", handler: motn });
export default http;

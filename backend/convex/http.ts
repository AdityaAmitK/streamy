import { httpRouter } from "convex/server";
import { internal } from "./_generated/api";
import { httpAction, type ActionCtx } from "./_generated/server";

const HOUR = 60 * 60 * 1000;
const DAY = 24 * HOUR;
// A Convex document holds at most 1 MiB; larger Movie of the Night responses are relayed but not cached.
const MAX_CACHED_BODY = 900_000;
const MAX_QUERY = 1_000;
const WEB_ORIGIN = "https://streamy.adityakinjawadekar.com";
const WEB_DEV_ORIGIN = "http://localhost:5173";
const CORS_ORIGINS = new Set([WEB_ORIGIN, WEB_DEV_ORIGIN, "http://127.0.0.1:5173", "http://localhost:4173"]);

/** The TMDB v3 paths Streamy calls, with how long apps may cache each response. Anything else is refused. */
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

function withCors(handler: (ctx: ActionCtx, request: Request) => Promise<Response> | Response) {
  return httpAction(async (ctx, request) => {
    let response: Response;
    try {
      response = await handler(ctx, request);
    } catch {
      response = failure("Request failed.", 500);
    }
    response.headers.append("Vary", "Origin");
    const origin = request.headers.get("Origin");
    if (origin && CORS_ORIGINS.has(origin)) {
      response.headers.set("Access-Control-Allow-Origin", origin);
      response.headers.set("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
      response.headers.set("Access-Control-Allow-Headers", "Content-Type, Authorization");
    }
    return response;
  });
}

/** The query string sorted by name, so the same request always shares one cache entry. */
function canonicalQuery(url: URL, drop: string[] = []): string {
  const params = [...url.searchParams.entries()].filter(([name]) => !drop.includes(name));
  params.sort(([a, va], [b, vb]) => (a === b ? va.localeCompare(vb) : a.localeCompare(b)));
  return new URLSearchParams(params).toString();
}

const tmdb = withCors(async (_ctx, request) => {
  const url = new URL(request.url);
  const path = url.pathname.replace(/^\/tmdb\/3\//, "");
  const ttl = TMDB_ROUTES.find(([pattern]) => pattern.test(path))?.[1];
  if (ttl === undefined) return failure("Unsupported catalog path.", 404);
  const query = canonicalQuery(url, ["api_key"]);
  if (query.length > MAX_QUERY) return failure("Query too long.", 414);

  const token = process.env.TMDB_TOKEN;
  if (!token) return failure("The catalog relay is not configured.", 503);
  const upstream = await fetch(`https://api.themoviedb.org/3/${path}${query ? `?${query}` : ""}`, {
    headers: { Authorization: `Bearer ${token}`, Accept: "application/json" },
  });
  const body = await upstream.text();
  // Only successful responses are shared; errors pass through uncached so a retry can succeed.
  if (upstream.status !== 200) return failure("Catalog request failed.", upstream.status === 404 ? 404 : 502);
  // Not stored here (TMDB is free); the freshness window goes to the apps' own HTTP caches instead.
  return json(body, 200, { "Cache-Control": `public, max-age=${Math.floor(ttl / 1000)}` });
});

const motn = withCors(async (ctx, request) => {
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

// MARK: Sign-in
// The apps sign in with AuthKit's hosted page using PKCE. WorkOS returns here over HTTPS, and this hands the code
// to the app's callback. Token exchange and refresh run here, so the WorkOS API key never ships in an app.

const APP_CALLBACK = "streamy://auth/callback";
const DEV_CALLBACK_ORIGINS = [
  ["webdev:", WEB_DEV_ORIGIN],
  ["webdev4173:", "http://localhost:4173"],
  ["webdev127:", "http://127.0.0.1:5173"],
];
const callbackURL = (request: Request) => `${new URL(request.url).origin}/auth/callback`;

const authConfig = withCors(async (_ctx, request) => {
  const clientId = process.env.WORKOS_CLIENT_ID;
  if (!clientId) return failure("Sign-in is not configured.", 503);
  return json(JSON.stringify({ clientId, redirectUri: callbackURL(request) }), 200, { "Cache-Control": "no-store" });
});

const authCallback = httpAction(async (_ctx, request) => {
  const incoming = new URL(request.url).searchParams;
  const state = incoming.get("state");
  if (!state?.trim()) return failure("Missing sign-in state.", 400);
  const forward = new URLSearchParams();
  for (const name of ["code", "state", "error", "error_description"]) {
    const value = incoming.get(name);
    if (value) forward.set(name, value);
  }
  const devOrigin = DEV_CALLBACK_ORIGINS.find(([prefix]) => state.startsWith(prefix))?.[1];
  let destination = APP_CALLBACK;
  if (state.startsWith("web:")) destination = `${WEB_ORIGIN}/auth/callback`;
  if (devOrigin) {
    if (process.env.ALLOW_DEV_OAUTH !== "true") return failure("Development sign-in is disabled.", 400);
    destination = `${devOrigin}/auth/callback`;
  }
  return new Response(null, { status: 302, headers: { Location: `${destination}?${forward}`, "Cache-Control": "no-store" } });
});

type WorkOSAuth = {
  access_token: string;
  refresh_token: string;
  user: { id: string; email: string; first_name?: string | null; last_name?: string | null };
};

async function workosAuthenticate(grant: Record<string, string>) {
  const clientId = process.env.WORKOS_CLIENT_ID;
  const apiKey = process.env.WORKOS_API_KEY;
  if (!clientId || !apiKey) return failure("Sign-in is not configured.", 503);
  const upstream = await fetch("https://api.workos.com/user_management/authenticate", {
    method: "POST",
    headers: { "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify({ client_id: clientId, client_secret: apiKey, ...grant }),
  });
  if (!upstream.ok) {
    const status = upstream.status === 400 || upstream.status === 401 || upstream.status === 403 ? 401 : 502;
    return failure(status === 401 ? "Sign-in expired. Sign in again." : "Sign-in service failed.", status);
  }
  const auth = (await upstream.json()) as WorkOSAuth;
  const name = [auth.user.first_name, auth.user.last_name].filter(Boolean).join(" ");
  return json(
    JSON.stringify({
      accessToken: auth.access_token,
      refreshToken: auth.refresh_token,
      user: { id: auth.user.id, email: auth.user.email, name: name || null },
    }),
    200,
    { "Cache-Control": "no-store" },
  );
}

async function readBody(request: Request): Promise<Record<string, unknown> | null> {
  try {
    const body = await request.json();
    return body && typeof body === "object" ? (body as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

const authToken = withCors(async (_ctx, request) => {
  const body = await readBody(request);
  const code = body?.code, codeVerifier = body?.codeVerifier;
  if (typeof code !== "string" || typeof codeVerifier !== "string") return failure("Missing code.", 400);
  return workosAuthenticate({ grant_type: "authorization_code", code, code_verifier: codeVerifier });
});

const authRefresh = withCors(async (_ctx, request) => {
  const body = await readBody(request);
  const refreshToken = body?.refreshToken;
  if (typeof refreshToken !== "string") return failure("Missing refresh token.", 400);
  return workosAuthenticate({ grant_type: "refresh_token", refresh_token: refreshToken });
});

const http = httpRouter();
const preflight = withCors(() => new Response(null, { status: 204 }));
http.route({ path: "/auth/config", method: "GET", handler: authConfig });
http.route({ path: "/auth/callback", method: "GET", handler: authCallback });
http.route({ path: "/auth/token", method: "POST", handler: authToken });
http.route({ path: "/auth/refresh", method: "POST", handler: authRefresh });
http.route({ pathPrefix: "/tmdb/3/", method: "GET", handler: tmdb });
http.route({ pathPrefix: "/motn/shows/", method: "GET", handler: motn });
for (const path of ["/auth/config", "/auth/token", "/auth/refresh"]) {
  http.route({ path, method: "OPTIONS", handler: preflight });
}
for (const pathPrefix of ["/tmdb/3/", "/motn/shows/"]) {
  http.route({ pathPrefix, method: "OPTIONS", handler: preflight });
}
export default http;

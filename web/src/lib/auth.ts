import { RELAY_URL, isLocalhost } from "./config";
import { Store } from "./store";
import { randomId, readJSON, writeJSON } from "./storage";

export interface SessionUser {
  id: string;
  email: string;
  name: string | null;
}

export interface Session {
  accessToken: string;
  refreshToken: string;
  user: SessionUser;
}

const SESSION_KEY = "streamy.session";
const PKCE_KEY = "streamy.pkce";
const RETURN_KEY = "streamy.returnTo";
const PKCE_MAX_AGE_MS = 10 * 60_000;

export const session = new Store<Session | null>(readJSON<Session | null>(SESSION_KEY, null));

/**
 * Bumped on every sign-in and sign-out (here or in another tab). Async work captures it first and drops its result if
 * it changed, so a slow refresh or upload can never write into a session that has since ended or changed hands.
 */
let sessionEpoch = 0;
export const currentSessionEpoch = () => sessionEpoch;

session.subscribe(() => writeJSON(SESSION_KEY, session.get()));

// Another tab signed in, out or refreshed the token.
window.addEventListener("storage", (event) => {
  if (event.key !== SESSION_KEY) return;
  const next = readJSON<Session | null>(SESSION_KEY, null);
  if ((next?.user.id ?? null) !== (session.get()?.user.id ?? null)) sessionEpoch++;
  session.set(next);
});

/** The OAuth state prefix the auth relay maps back to this origin. */
function statePrefix(): string {
  if (!isLocalhost) return "web:";
  switch (location.host) {
    case "127.0.0.1:5173":
      return "webdev127:";
    case "localhost:4173":
      return "webdev4173:";
    default:
      return "webdev:";
  }
}

function base64url(bytes: Uint8Array): string {
  let text = "";
  for (const byte of bytes) text += String.fromCharCode(byte);
  return btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function challengeFor(verifier: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
  return base64url(new Uint8Array(digest));
}

async function relay<T>(path: string, init?: RequestInit): Promise<T> {
  const response = await fetch(`${RELAY_URL}${path}`, init);
  const body = (await response.json().catch(() => ({}))) as T & { error?: string };
  if (!response.ok) throw new AuthError(body.error ?? `Sign-in failed (${response.status}).`, response.status);
  return body;
}

export class AuthError extends Error {
  constructor(message: string, readonly status = 0) {
    super(message);
  }
}

/** Sends the browser to AuthKit's Google sign-in with PKCE. */
export async function signIn(returnTo = location.pathname + location.search): Promise<void> {
  const config = await relay<{ clientId: string; redirectUri: string }>("/auth/config", { cache: "no-store" });
  const verifier = base64url(crypto.getRandomValues(new Uint8Array(48)));
  const state = statePrefix() + randomId(16);
  writeJSON(PKCE_KEY, { verifier, state, createdAt: Date.now() });
  writeJSON(RETURN_KEY, returnTo.startsWith("/auth") ? "/" : returnTo);
  const url = new URL("https://api.workos.com/user_management/authorize");
  url.search = new URLSearchParams({
    client_id: config.clientId,
    redirect_uri: config.redirectUri,
    response_type: "code",
    provider: "GoogleOAuth",
    state,
    code_challenge: await challengeFor(verifier),
    code_challenge_method: "S256",
  }).toString();
  location.assign(url.toString());
}

/** Finishes sign-in on /auth/callback. Returns where the person was before signing in. */
export async function completeSignIn(params: URLSearchParams): Promise<string> {
  const error = params.get("error_description") ?? params.get("error");
  if (error) throw new AuthError(error);
  const code = params.get("code");
  const state = params.get("state");
  const pkce = readJSON<{ verifier: string; state: string; createdAt?: number } | null>(PKCE_KEY, null);
  if (!code) throw new AuthError("The sign-in page didn’t return a code. Try signing in again.");
  const fresh = !!pkce?.createdAt && Date.now() - pkce.createdAt >= 0 && Date.now() - pkce.createdAt <= PKCE_MAX_AGE_MS;
  const valid = !!pkce && !!pkce.verifier && !!state && !!pkce.state && state === pkce.state && fresh;
  writeJSON(PKCE_KEY, null);
  if (!valid) throw new AuthError("This sign-in link expired. Try signing in again.");
  const result = await relay<Session>("/auth/token", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ code, codeVerifier: pkce.verifier }),
  });
  sessionEpoch++;
  session.set(result);
  const returnTo = readJSON<string>(RETURN_KEY, "/");
  writeJSON(RETURN_KEY, null);
  return returnTo;
}

export function signOut(): void {
  sessionEpoch++;
  session.set(null);
}

function expiresAt(token: string): number {
  try {
    const payload = JSON.parse(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/"))) as { exp?: number };
    return (payload.exp ?? 0) * 1000;
  } catch {
    return 0;
  }
}

let refreshing: Promise<string | null> | null = null;

async function refresh(): Promise<string | null> {
  const current = session.get();
  if (!current) return null;
  const epoch = sessionEpoch;
  try {
    const next = await relay<Session>("/auth/refresh", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ refreshToken: current.refreshToken }),
    });
    // Signed out or switched accounts meanwhile: never bring the old session back.
    if (epoch !== sessionEpoch) return null;
    session.set(next);
    return next.accessToken;
  } catch (error) {
    if (epoch !== sessionEpoch) return null;
    // A rejected refresh token means the session is over; a network failure keeps it for the next try.
    if (error instanceof AuthError && error.status === 401) {
      // Another tab may have rotated the token first.
      const stored = readJSON<Session | null>(SESSION_KEY, null);
      if (stored && stored.refreshToken !== current.refreshToken) {
        session.set(stored);
        return stored.accessToken;
      }
      sessionEpoch++;
      session.set(null);
    }
    return null;
  }
}

/** A valid access token, refreshed when it is about to expire. Null when signed out. */
export async function accessToken(forceRefresh = false): Promise<string | null> {
  const current = session.get();
  if (!current) return null;
  if (!forceRefresh && expiresAt(current.accessToken) - 60_000 > Date.now()) return current.accessToken;
  refreshing ??= refresh().finally(() => {
    refreshing = null;
  });
  return refreshing;
}

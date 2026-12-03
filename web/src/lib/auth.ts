import { initializeApp } from "firebase/app";
import {
  GoogleAuthProvider,
  RecaptchaVerifier,
  getAuth,
  getRedirectResult,
  linkWithPhoneNumber,
  onIdTokenChanged,
  signInWithPopup,
  signInWithRedirect,
  signOut as firebaseSignOut,
  type Auth,
  type ConfirmationResult,
  type User,
} from "firebase/auth";
import { API_URL } from "./config";
import { Store } from "./store";
import { readJSON, writeJSON } from "./storage";
import { toast } from "./toast";

// MARK: Types

export interface SessionUser {
  id: string;
  email: string;
  name: string | null;
}

export interface Session {
  user: SessionUser;
  phoneNumber?: string | null;
  phoneVerified: boolean;
}

export interface AuthConfig {
  firebase: { apiKey: string; authDomain: string; projectId: string; appId: string };
  phoneVerificationEnabled: boolean;
  webAuthUrl?: string;
}

export class AuthError extends Error {
  constructor(message: string, readonly status = 0, readonly code?: string) {
    super(message);
  }
}

// MARK: Stores

/** Cached profile only (no tokens), so the signed-in UI and the local library show before Firebase restores itself. */
const SESSION_KEY = "streamy.firebaseSession";
const LEGACY_SESSION_KEY = "streamy.session";
const RETURN_KEY = "streamy.returnTo";

writeJSON(LEGACY_SESSION_KEY, null);

export const session = new Store<Session | null>(readJSON<Session | null>(SESSION_KEY, null));
session.subscribe(() => writeJSON(SESSION_KEY, session.get()));

/** The backend's auth settings, once loaded. */
export const authConfig = new Store<AuthConfig | null>(null);

/** Bumped when the signed-in identity changes in a way live connections must re-authenticate for (sign-in, sign-out, phone linked). */
export const authChanged = new Store(0);

/** Set when phone verification is on and the signed-in person hasn't linked a phone yet (or the server asked for it). */
export const needsPhoneVerification = new Store(false);

/**
 * Bumped on every sign-in and sign-out (here or in another tab). Async work captures it first and drops its result if
 * it changed, so a slow refresh or upload can never write into a session that has since ended or changed hands.
 */
let sessionEpoch = 0;
export const currentSessionEpoch = () => sessionEpoch;

function recomputePhoneGate(serverDemanded = false) {
  const current = session.get();
  const enabled = !!authConfig.get()?.phoneVerificationEnabled || serverDemanded;
  needsPhoneVerification.set(!!current && enabled && !current.phoneVerified);
}

/** Called by the API client when the server rejects a call with `phone_verification_required`. */
export function requirePhoneVerification(): void {
  recomputePhoneGate(true);
}

authConfig.subscribe(() => recomputePhoneGate());

// MARK: Firebase setup

function envConfig(): AuthConfig | null {
  const env = import.meta.env;
  const apiKey = env.VITE_FIREBASE_API_KEY as string | undefined;
  if (!apiKey) return null;
  return {
    firebase: {
      apiKey,
      authDomain: (env.VITE_FIREBASE_AUTH_DOMAIN as string | undefined) ?? "",
      projectId: (env.VITE_FIREBASE_PROJECT_ID as string | undefined) ?? "",
      appId: (env.VITE_FIREBASE_APP_ID as string | undefined) ?? "",
    },
    phoneVerificationEnabled: env.VITE_PHONE_VERIFICATION_ENABLED === "true",
  };
}

async function loadConfig(): Promise<AuthConfig> {
  try {
    const response = await fetch(`${API_URL}/v1/auth/config`, { cache: "no-store" });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const body = (await response.json()) as AuthConfig;
    if (!body?.firebase?.apiKey) throw new Error("Missing Firebase config");
    return { ...body, phoneVerificationEnabled: body.phoneVerificationEnabled === true };
  } catch (error) {
    const fallback = envConfig();
    if (fallback) return fallback;
    throw new AuthError(`Sign-in is unavailable right now (${error instanceof Error ? error.message : String(error)}).`);
  }
}

function toSession(user: User): Session {
  return {
    user: { id: user.uid, email: user.email ?? "", name: user.displayName ?? null },
    phoneNumber: user.phoneNumber ?? null,
    phoneVerified: !!user.phoneNumber,
  };
}

function applyUser(user: User | null) {
  const previous = session.get();
  const next = user ? toSession(user) : null;
  const identityChanged = (previous?.user.id ?? null) !== (next?.user.id ?? null);
  const phoneChanged = (previous?.phoneVerified ?? false) !== (next?.phoneVerified ?? false);
  if (identityChanged) sessionEpoch++;
  session.set(next && previous && !identityChanged && !phoneChanged && JSON.stringify(previous) === JSON.stringify(next) ? previous : next);
  recomputePhoneGate();
  if (identityChanged || phoneChanged) authChanged.set((n) => n + 1);
}

let resolveReady: () => void = () => {};
/** Resolves once Firebase has restored (or ruled out) a signed-in user. */
export const authReady = new Promise<void>((resolve) => {
  resolveReady = resolve;
});

const authPromise: Promise<Auth> = (async () => {
  const config = await loadConfig();
  authConfig.set(config);
  const app = initializeApp(config.firebase);
  const auth = getAuth(app);
  let first = true;
  onIdTokenChanged(auth, (user) => {
    applyUser(user);
    if (first) {
      first = false;
      resolveReady();
    }
  });
  // Finishes a redirect sign-in (the popup fallback) if this page load is its return.
  getRedirectResult(auth).catch((error: unknown) => toast(friendlyError(error), "error"));
  return auth;
})();

authPromise.catch((error: unknown) => {
  console.warn("Streamy auth init failed", error);
  resolveReady();
});

export function firebaseAuth(): Promise<Auth> {
  return authPromise;
}

function errorCode(error: unknown): string {
  return typeof error === "object" && error && "code" in error ? String((error as { code: unknown }).code) : "";
}

function friendlyError(error: unknown): string {
  switch (errorCode(error)) {
    case "auth/network-request-failed":
      return "Couldn’t reach the sign-in service. Check your connection and try again.";
    case "auth/too-many-requests":
      return "Too many attempts. Wait a few minutes and try again.";
    case "auth/invalid-phone-number":
    case "auth/missing-phone-number":
      return "Enter your phone number with its country code, like +1 415 555 0100.";
    case "auth/invalid-verification-code":
      return "That code isn’t right. Check the SMS and try again.";
    case "auth/code-expired":
      return "That code expired. Send a new one.";
    case "auth/credential-already-in-use":
    case "auth/account-exists-with-different-credential":
      return "That phone number is already linked to another Streamy account.";
    case "auth/provider-already-linked":
      return "A phone number is already linked to this account.";
    case "auth/captcha-check-failed":
      return "The security check failed. Reload the page and try again.";
    case "auth/quota-exceeded":
      return "We can’t send more codes right now. Try again later.";
    case "auth/user-disabled":
      return "This account has been disabled.";
    case "auth/unauthorized-domain":
      return "Sign-in isn’t allowed from this address.";
  }
  return error instanceof Error ? error.message.replace(/^Firebase:\s*/, "").replace(/\s*\(auth\/[^)]+\)\.?$/, "") : String(error);
}

// MARK: Sign in / out

function googleProvider(): GoogleAuthProvider {
  const provider = new GoogleAuthProvider();
  provider.setCustomParameters({ prompt: "select_account" });
  return provider;
}

/**
 * Signs in with Google in a popup, falling back to a full-page redirect when popups are blocked.
 * Resolves to the signed-in user, or null when the person closed the popup or the page is redirecting.
 */
export async function signInWithGoogle(returnTo = location.pathname + location.search): Promise<User | null> {
  const auth = await firebaseAuth();
  try {
    const result = await signInWithPopup(auth, googleProvider());
    return result.user;
  } catch (error) {
    const code = errorCode(error);
    if (code === "auth/popup-closed-by-user" || code === "auth/cancelled-popup-request") return null;
    if (code === "auth/popup-blocked" || code === "auth/operation-not-supported-in-this-environment") {
      writeJSON(RETURN_KEY, returnTo.startsWith("/auth/callback") ? "/" : returnTo);
      await signInWithRedirect(auth, googleProvider());
      return null;
    }
    throw new AuthError(friendlyError(error), 0, code);
  }
}

/** Sign-in button handler: never throws, reports failures as a toast. */
export async function signIn(returnTo = location.pathname + location.search): Promise<void> {
  try {
    const user = await signInWithGoogle(returnTo);
    if (user) toast("Signed in. Syncing your library…", "success");
  } catch (error) {
    toast(error instanceof Error ? error.message : String(error), "error");
  }
}

/** Where to go after /auth/callback (only used after a redirect sign-in). */
export async function completeSignIn(): Promise<string> {
  await authReady;
  await firebaseAuth();
  const returnTo = readJSON<string>(RETURN_KEY, "/");
  writeJSON(RETURN_KEY, null);
  return returnTo;
}

const beforeSignOutHooks = new Set<() => Promise<unknown>>();

/** Work that must run while the old token still works (e.g. removing this browser from the device list). */
export function onBeforeSignOut(hook: () => Promise<unknown>): () => void {
  beforeSignOutHooks.add(hook);
  return () => beforeSignOutHooks.delete(hook);
}

export async function signOut(): Promise<void> {
  const hooks = [...beforeSignOutHooks].map((hook) => hook().catch(() => {}));
  await Promise.race([Promise.all(hooks), new Promise((resolve) => setTimeout(resolve, 2000))]);
  sessionEpoch++;
  session.set(null);
  recomputePhoneGate();
  try {
    await firebaseSignOut(await firebaseAuth());
  } catch {
    /* already signed out locally */
  }
}

/** A valid Firebase ID token, refreshed by Firebase when it is about to expire. Null when signed out. */
export async function accessToken(forceRefresh = false): Promise<string | null> {
  await authReady;
  try {
    const user = (await firebaseAuth()).currentUser;
    return user ? await user.getIdToken(forceRefresh) : null;
  } catch {
    return null;
  }
}

// MARK: Phone verification

let confirmation: ConfirmationResult | null = null;
let verifier: RecaptchaVerifier | null = null;

function clearVerifier() {
  try {
    verifier?.clear();
  } catch {
    /* already gone */
  }
  verifier = null;
}

/** Normalizes "+1 (415) 555-0100" to E.164, or throws a friendly error. */
export function normalizePhoneNumber(input: string): string {
  const compact = input.trim().replace(/[\s().-]/g, "");
  const withPlus = compact.startsWith("00") ? `+${compact.slice(2)}` : compact;
  if (!/^\+[1-9]\d{6,14}$/.test(withPlus)) throw new AuthError(friendlyError({ code: "auth/invalid-phone-number" }));
  return withPlus;
}

/**
 * Sends an SMS code to link `phoneNumber` to the signed-in account, using an invisible reCAPTCHA rendered inside
 * `container` (any element that stays mounted while the code is entered).
 */
export async function sendPhoneCode(phoneNumber: string, container: HTMLElement): Promise<void> {
  const auth = await firebaseAuth();
  const user = auth.currentUser;
  if (!user) throw new AuthError("Sign in first, then verify your phone.");
  const e164 = normalizePhoneNumber(phoneNumber);
  clearVerifier();
  container.replaceChildren();
  const host = document.createElement("div");
  container.appendChild(host);
  verifier = new RecaptchaVerifier(auth, host, { size: "invisible" });
  try {
    confirmation = await linkWithPhoneNumber(user, e164, verifier);
  } catch (error) {
    clearVerifier();
    confirmation = null;
    throw new AuthError(friendlyError(error), 0, errorCode(error));
  }
}

/** Confirms the 6-digit SMS code, links the phone and refreshes the ID token so the server sees it. */
export async function confirmPhoneCode(code: string): Promise<void> {
  const digits = code.replace(/\D/g, "");
  if (digits.length !== 6) throw new AuthError("Enter the 6-digit code from the SMS.");
  if (!confirmation) throw new AuthError("Send a code first.");
  try {
    const result = await confirmation.confirm(digits);
    await result.user.getIdToken(true);
    await result.user.reload();
    confirmation = null;
    clearVerifier();
    applyUser((await firebaseAuth()).currentUser);
  } catch (error) {
    throw new AuthError(friendlyError(error), 0, errorCode(error));
  }
}

export function cancelPhoneVerification(): void {
  confirmation = null;
  clearVerifier();
}

// MARK: Native app bridge

/** Mints a one-time code the Mac/iOS app exchanges (with its PKCE verifier) for this Firebase session. */
export async function createNativeCode(challenge: string): Promise<string> {
  const user = (await firebaseAuth()).currentUser;
  if (!user) throw new AuthError("Sign in first.");
  const idToken = await user.getIdToken(true);
  const response = await fetch(`${API_URL}/v1/auth/native-code`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ idToken, refreshToken: user.refreshToken, challenge }),
  });
  const body = (await response.json().catch(() => ({}))) as { code?: string; error?: string };
  if (!response.ok || !body.code) {
    if (body.code === "phone_verification_required") requirePhoneVerification();
    throw new AuthError(body.error ?? `Couldn’t finish signing in to the app (${response.status}).`, response.status, body.code);
  }
  return body.code;
}

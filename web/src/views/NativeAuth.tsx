import { useEffect, useState } from "react";
import { AlertCircle } from "lucide-react";
import { PhoneVerificationForm } from "../components/PhoneVerification";
import { authConfig, authReady, createNativeCode, session, signInWithGoogle, signOut } from "../lib/auth";
import { useStore } from "../lib/store";

const PARAMS_KEY = "streamy.nativeAuth";
const CALLBACK = "streamy://auth/callback";

interface NativeParams {
  state: string;
  challenge: string;
}

/** Reads state/challenge from the URL, or from sessionStorage after a redirect sign-in came back without them. */
function nativeParams(): NativeParams | null {
  const query = new URLSearchParams(location.search);
  const state = query.get("state");
  const challenge = query.get("challenge");
  try {
    if (state && challenge) {
      sessionStorage.setItem(PARAMS_KEY, JSON.stringify({ state, challenge }));
      return { state, challenge };
    }
    const saved = sessionStorage.getItem(PARAMS_KEY);
    return saved ? (JSON.parse(saved) as NativeParams) : null;
  } catch {
    return state && challenge ? { state, challenge } : null;
  }
}

/**
 * Hosted sign-in bridge for the Mac and iOS apps (opened in ASWebAuthenticationSession):
 * Google sign-in → optional phone verification → one-time code → streamy://auth/callback?code=…&state=….
 */
export function NativeAuth() {
  const [params] = useState(nativeParams);
  const current = useStore(session);
  const config = useStore(authConfig);
  const [ready, setReady] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState(false);

  useEffect(() => {
    document.title = "Sign in · Streamy";
    void authReady.then(() => setReady(true));
  }, []);

  const needsPhone = !!config?.phoneVerificationEnabled && !!current && !current.phoneVerified;

  const finish = async () => {
    if (!params) return;
    setBusy(true);
    setError(null);
    try {
      const code = await createNativeCode(params.challenge);
      try {
        sessionStorage.removeItem(PARAMS_KEY);
      } catch {
        /* storage unavailable */
      }
      setDone(true);
      location.assign(`${CALLBACK}?${new URLSearchParams({ code, state: params.state })}`);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const signInAndContinue = async () => {
    setBusy(true);
    setError(null);
    try {
      const user = await signInWithGoogle(location.pathname + location.search);
      // Null: popup closed, or a redirect is taking over the page.
      if (!user) return;
      const phoneRequired = !!authConfig.get()?.phoneVerificationEnabled && !user.phoneNumber;
      if (!phoneRequired) await finish();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const cancel = () => {
    if (params) location.assign(`${CALLBACK}?${new URLSearchParams({ error: "cancelled", state: params.state })}`);
  };

  let body;
  if (!params) {
    body = (
      <div className="empty">
        <AlertCircle />
        <h3>This sign-in link is incomplete</h3>
        <p>Go back to the Streamy app and choose Sign In again.</p>
      </div>
    );
  } else if (!ready || done) {
    body = (
      <div className="stack" style={{ justifyItems: "center" }}>
        <span className="spinner" />
        <p className="muted">{done ? "Returning to Streamy…" : "Loading…"}</p>
      </div>
    );
  } else if (current && needsPhone) {
    body = <PhoneVerificationForm onVerified={() => void finish()} onCancel={() => void signOut()} cancelLabel="Use another account" />;
  } else if (current) {
    body = (
      <div className="stack">
        <p className="muted">
          Continue to the Streamy app as <b>{current.user.email || current.user.name}</b>?
        </p>
        <div className="modal-actions">
          <button className="btn ghost" disabled={busy} onClick={() => void signOut()}>
            Use another account
          </button>
          <button className="btn primary" disabled={busy} onClick={() => void finish()}>
            {busy && <span className="spinner" />}
            Continue
          </button>
        </div>
      </div>
    );
  } else {
    body = (
      <div className="stack">
        <p className="muted">Sign in to sync your library, watch parties and devices with Streamy on this device.</p>
        <div className="modal-actions">
          <button className="btn ghost" disabled={busy} onClick={cancel}>
            Cancel
          </button>
          <button className="btn primary" disabled={busy} onClick={() => void signInAndContinue()}>
            {busy && <span className="spinner" />}
            Sign in with Google
          </button>
        </div>
      </div>
    );
  }

  return (
    <div className="center-screen">
      <div className="modal" style={{ maxWidth: 420, textAlign: "left", margin: "0 16px" }}>
        <h2>{needsPhone && current ? "Verify your phone" : "Sign in to Streamy"}</h2>
        {error && (
          <div className="notice error" role="alert">
            <AlertCircle />
            <div>{error}</div>
          </div>
        )}
        {body}
      </div>
    </div>
  );
}

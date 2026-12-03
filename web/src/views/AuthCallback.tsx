import { useEffect, useRef } from "react";
import { completeSignIn } from "../lib/auth";
import { navigate } from "../lib/router";

/** Landing page after a redirect sign-in: waits for Firebase to restore the session, then returns to where the person was. */
export function AuthCallback() {
  const started = useRef(false);

  useEffect(() => {
    if (started.current) return;
    started.current = true;
    void completeSignIn().then((returnTo) => navigate(returnTo, { replace: true }));
  }, []);

  return (
    <div className="center-screen">
      <div className="stack" style={{ justifyItems: "center" }}>
        <span className="spinner" />
        <p className="muted">Signing you in…</p>
      </div>
    </div>
  );
}

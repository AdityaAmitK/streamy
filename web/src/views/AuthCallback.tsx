import { useEffect, useRef, useState } from "react";
import { AlertCircle } from "lucide-react";
import { completeSignIn, signIn } from "../lib/auth";
import { navigate } from "../lib/router";
import { toast } from "../lib/toast";

export function AuthCallback() {
  const [error, setError] = useState<string | null>(null);
  const started = useRef(false);

  useEffect(() => {
    if (started.current) return;
    started.current = true;
    completeSignIn(new URLSearchParams(location.search)).then(
      (returnTo) => {
        toast("Signed in. Syncing your library…", "success");
        navigate(returnTo, { replace: true });
      },
      (e: Error) => setError(e.message),
    );
  }, []);

  return (
    <div className="center-screen">
      {error ? (
        <div className="empty" style={{ maxWidth: 460 }}>
          <AlertCircle />
          <h3>Couldn’t sign you in</h3>
          <p>{error}</p>
          <div className="row">
            <button className="btn primary" onClick={() => signIn("/")}>
              Try again
            </button>
            <button className="btn ghost" onClick={() => navigate("/", { replace: true })}>
              Continue without signing in
            </button>
          </div>
        </div>
      ) : (
        <div className="stack" style={{ justifyItems: "center" }}>
          <span className="spinner" />
          <p className="muted">Signing you in…</p>
        </div>
      )}
    </div>
  );
}

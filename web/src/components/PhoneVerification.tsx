import { useEffect, useRef, useState, type FormEvent } from "react";
import { Phone } from "lucide-react";
import { cancelPhoneVerification, confirmPhoneCode, needsPhoneVerification, sendPhoneCode, signOut } from "../lib/auth";
import { useStore } from "../lib/store";
import { Modal, Notice } from "./ui";

/** Two-step phone verification: send an SMS code (invisible reCAPTCHA), then confirm the 6-digit code. */
export function PhoneVerificationForm({ onVerified, onCancel, cancelLabel = "Cancel" }: { onVerified?: () => void; onCancel?: () => void; cancelLabel?: string }) {
  const [step, setStep] = useState<"phone" | "code">("phone");
  const [phone, setPhone] = useState("");
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const recaptcha = useRef<HTMLDivElement>(null);

  useEffect(() => () => cancelPhoneVerification(), []);

  const send = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!recaptcha.current) return;
    setBusy(true);
    setError(null);
    try {
      await sendPhoneCode(phone, recaptcha.current);
      setCode("");
      setStep("code");
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const confirm = async (event: FormEvent) => {
    event.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await confirmPhoneCode(code);
      onVerified?.();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="stack">
      {step === "phone" ? (
        <form className="stack" onSubmit={send}>
          <p className="muted">Streamy needs a phone number to finish setting up your account. We’ll text you a 6-digit code.</p>
          <label className="field">
            <span>Phone number</span>
            <input
              className="input"
              type="tel"
              autoComplete="tel"
              inputMode="tel"
              placeholder="+1 415 555 0100"
              value={phone}
              onChange={(e) => setPhone(e.target.value)}
              autoFocus
              required
            />
            <small>Include your country code.</small>
          </label>
          {error && <Notice tone="error">{error}</Notice>}
          <div className="modal-actions">
            {onCancel && (
              <button type="button" className="btn ghost" onClick={onCancel} disabled={busy}>
                {cancelLabel}
              </button>
            )}
            <button type="submit" className="btn primary" disabled={busy || !phone.trim()}>
              {busy ? <span className="spinner" /> : <Phone />}
              Send code
            </button>
          </div>
        </form>
      ) : (
        <form className="stack" onSubmit={confirm}>
          <p className="muted">Enter the 6-digit code we sent to {phone.trim()}.</p>
          <label className="field">
            <span>Verification code</span>
            <input
              className="input"
              autoComplete="one-time-code"
              inputMode="numeric"
              pattern="[0-9]{6}"
              maxLength={6}
              placeholder="123456"
              value={code}
              onChange={(e) => setCode(e.target.value.replace(/\D/g, "").slice(0, 6))}
              autoFocus
              required
            />
          </label>
          {error && <Notice tone="error">{error}</Notice>}
          <div className="modal-actions">
            <button type="button" className="btn ghost" onClick={() => setStep("phone")} disabled={busy}>
              Change number
            </button>
            <button type="button" className="btn ghost" onClick={() => void send()} disabled={busy}>
              Resend code
            </button>
            <button type="submit" className="btn primary" disabled={busy || code.length !== 6}>
              {busy && <span className="spinner" />}
              Verify
            </button>
          </div>
        </form>
      )}
      <div ref={recaptcha} />
    </div>
  );
}

/** Shown across the web app while phone verification is on and the signed-in account has no verified phone. */
export function PhoneVerificationGate() {
  const needed = useStore(needsPhoneVerification);
  if (!needed) return null;
  return (
    <Modal title="Verify your phone" onClose={() => void signOut()}>
      <PhoneVerificationForm onCancel={() => void signOut()} cancelLabel="Sign out" />
    </Modal>
  );
}

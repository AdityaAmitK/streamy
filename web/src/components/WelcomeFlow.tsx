import { useEffect, useState, type CSSProperties, type ReactNode } from "react";
import { AlertTriangle, Check } from "lucide-react";
import { session, signInWithGoogle, type Session } from "../lib/auth";
import {
  COUNTRIES,
  country as countryStore,
  countryChosen,
  countryFlag,
  countryName,
  finishOnboarding,
  isOnboardingComplete,
  onboardedAccounts,
  onboardingCompleted,
  onboardingRequested,
  orderedServices,
  serviceOrder,
  signInDeferred,
  suggestedCountry,
  visibleServices,
} from "../lib/prefs";
import { serviceById, serviceIcon, type ServiceId, type StreamingService } from "../lib/services";
import { useStore } from "../lib/store";
import { library } from "../lib/sync";
import { ServiceBadge } from "./ui";

// Mirrors `AccountGate` / `WelcomeView` / `SetupView` in Sources/Streamy/Views/WelcomeFlow.swift.

export type OnboardingStage = "welcome" | "loading" | "setup" | "app";

/** Pages that open on their own, without sign-in or setup (links from the apps, legal pages, party invites). */
const BYPASS = ["/auth/native", "/auth/callback", "/privacy", "/terms", "/admin", "/download", "/party"];
const bypassed = (path: string) => BYPASS.some((prefix) => path === prefix || path.startsWith(prefix + "/"));

/** Sign-in until there is an account (or the person signs up later), then setup until services are chosen, then the app. */
export function useOnboardingStage(path: string): OnboardingStage {
  const user = useStore(session)?.user;
  const status = useStore(library).status;
  // Read so settings arriving from another device end setup on their own.
  useStore(onboardedAccounts);
  useStore(onboardingCompleted);
  const requested = useStore(onboardingRequested);
  useStore(visibleServices);
  useStore(serviceOrder);
  useStore(countryStore);
  const deferred = useStore(signInDeferred);

  if (bypassed(path)) return "app";
  if (!user && !deferred && !requested && !isOnboardingComplete(null)) return "welcome";
  // The account's settings decide whether setup is needed, so wait for them to arrive.
  if (user && status === "loading" && !isOnboardingComplete(user.id)) return "loading";
  return isOnboardingComplete(user?.id) ? "app" : "setup";
}

export function WelcomeFlow({ stage }: { stage: Exclude<OnboardingStage, "app"> }) {
  return (
    <div className="welcome-flow" key={stage}>
      <ServiceWash />
      {stage === "welcome" ? <WelcomeView /> : stage === "loading" ? <LoadingAccountView /> : <SetupView />}
    </div>
  );
}

// MARK: - Shared look

const SHOWCASE: ServiceId[] = ["zee5", "primevideo", "netflix", "youtube", "jiohotstar", "sonyliv", "fancode"];

/** A faint, static wash of the providers' own colours behind every onboarding screen. */
function ServiceWash() {
  return <div className="service-wash" aria-hidden="true" />;
}

function LoadingAccountView() {
  return (
    <div className="welcome-loading" role="status">
      <span className="spinner lg" />
      <span>Loading your library…</span>
    </div>
  );
}

// MARK: - Sign in

function WelcomeView() {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const start = async () => {
    setBusy(true);
    setError(null);
    try {
      await signInWithGoogle();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <main className="welcome">
      <BadgeFan />
      <div className="welcome-copy">
        <h1>Streamy</h1>
        <p>Everything you stream, in one library.</p>
      </div>
      <div className="welcome-actions">
        <button className="btn primary welcome-cta" onClick={start} disabled={busy} title="Opens Google sign-in, where you can choose which account to use.">
          {busy && <span className="spinner on-accent" />}
          {busy ? "Waiting for Sign-In…" : error ? "Try Again" : "Continue with Google"}
        </button>
        {error && (
          <p className="welcome-error" role="alert">
            <AlertTriangle />
            {error}
          </p>
        )}
        <button className="btn ghost welcome-later" onClick={() => signInDeferred.set(true)} disabled={busy}>
          Sign up later
        </button>
        <p className="welcome-foot">Choose any of your Google accounts, or add another. Your watchlist, history and settings follow you to every device.</p>
      </div>
    </main>
  );
}

/** The providers' real badges fanned like cards on a shelf; the welcome screen's one moving element. */
function BadgeFan() {
  const middle = (SHOWCASE.length - 1) / 2;
  return (
    <div className="badge-fan" aria-hidden="true">
      {SHOWCASE.map((id, index) => {
        const distance = Math.abs(index - middle);
        const style = {
          "--scale": 1 - distance * 0.13,
          "--tilt": `${(index - middle) * 5}deg`,
          "--drop": distance * distance,
          "--float-dir": index % 2 === 0 ? 1 : -1,
          "--float-time": `${2.6 + index * 0.35}s`,
          zIndex: 10 - Math.round(distance),
        } as CSSProperties;
        return (
          <span className="fan-card" key={id} style={style}>
            <span className="service-badge">
              <img src={serviceIcon(id)} alt="" />
            </span>
          </span>
        );
      })}
    </div>
  );
}

// MARK: - First-run setup

type Step = 1 | 2;
const STEP_COUNT = 2;

const STEP_TITLES: Record<Step, string> = {
  1: "Which services do you use?",
  2: "Where do you watch?",
};
const STEP_LEDES: Record<Step, string> = {
  1: "Streamy keeps them in one place and searches across all of them. Choose at least one.",
  2: "What’s on each service depends on the country. Streamy uses this to show what you can actually watch.",
};

function SetupView() {
  const current: Session | null = useStore(session);
  const user = current?.user;
  const services = orderedServices(useStore(serviceOrder));
  const [step, setStep] = useState<Step>(1);
  const [forward, setForward] = useState(true);
  const [chosen, setChosen] = useState<Set<ServiceId>>(() => new Set(visibleServices.get() ?? []));
  const suggested = suggestedCountry();
  const [country, setCountry] = useState(() => (countryChosen() ? countryStore.get() : suggested));
  const chosenInOrder = services.filter((s) => chosen.has(s.id));
  const firstName = user?.name?.trim().split(/\s+/)[0];
  const canLeaveToWelcome = !user && !onboardingRequested.get();

  // Each step starts at the top, like a new page.
  useEffect(() => {
    window.scrollTo({ top: 0 });
  }, [step]);

  const go = (next: Step) => {
    setForward(next > step);
    setStep(next);
  };
  const toggle = (id: ServiceId) =>
    setChosen((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  const finish = () =>
    finishOnboarding({
      services: chosenInOrder.map((s) => s.id),
      country,
      accountId: user?.id,
    });

  return (
    <div className="setup">
      <main className="setup-body">
        <header className="setup-head">
          <div className="setup-steps">
            {Array.from({ length: STEP_COUNT }, (_, i) => (
              <span key={i} className="step-pill" data-on={i + 1 <= step || undefined} data-current={i + 1 === step || undefined} />
            ))}
            <span className="step-label">
              Step {step} of {STEP_COUNT}
            </span>
          </div>
          {step === 1 && firstName && <p className="setup-greeting">Welcome, {firstName}</p>}
          <h1>{STEP_TITLES[step]}</h1>
          <p className="setup-lede">{STEP_LEDES[step]}</p>
        </header>

        <div className="setup-step" key={step} data-forward={forward || undefined}>
          {step === 1 ? (
            <div className="service-tiles" role="group" aria-label="Streaming services">
              {services.map((service) => (
                <ServiceTile key={service.id} service={service} selected={chosen.has(service.id)} toggle={() => toggle(service.id)} />
              ))}
            </div>
          ) : (
            <>
              <div className="region-card">
                <label className="region-row">
                  <span className="region-flag" aria-hidden="true">
                    {countryFlag(country)}
                  </span>
                  <span className="region-text">
                    <b>{countryName(country)}</b>
                    <span>{country === suggested ? "From this device’s region" : "Country or region"}</span>
                  </span>
                  <select className="select region-select" value={country} onChange={(e) => setCountry(e.target.value)} aria-label="Country or region">
                    {[...new Set([suggested, country, ...COUNTRIES])].map((code) => (
                      <option key={code} value={code}>
                        {countryFlag(code)} {countryName(code)}
                      </option>
                    ))}
                  </select>
                </label>
                <div className="region-divider" />
                <div className="region-services">
                  <span>Your services</span>
                  <span className="region-badges" aria-label={chosenInOrder.map((s) => s.name).join(", ")}>
                    {chosenInOrder.slice(0, 6).map((s) => (
                      <ServiceBadge key={s.id} service={s.id} size={28} />
                    ))}
                    {chosenInOrder.length > 6 && <span className="region-more">+{chosenInOrder.length - 6}</span>}
                  </span>
                </div>
              </div>
              <p className="setup-hint">You can change your services and country anytime in Settings.</p>
            </>
          )}
        </div>
      </main>

      <footer className="setup-foot">
        <div className="setup-foot-inner">
          {step === 1 ? (
            canLeaveToWelcome ? (
              <button className="btn lg ghost" onClick={() => signInDeferred.set(false)}>
                Back
              </button>
            ) : (
              <span className="setup-count" aria-live="polite">
                {chosen.size ? `${chosen.size} selected` : "None selected"}
              </span>
            )
          ) : (
            <button className="btn lg" onClick={() => go(1)}>
              Back
            </button>
          )}
          <div className="setup-foot-end">
            {step === 1 && canLeaveToWelcome && (
              <span className="setup-count" aria-live="polite">
                {chosen.size ? `${chosen.size} selected` : "None selected"}
              </span>
            )}
            {step === 1 ? (
              <PrimaryButton disabled={!chosen.size} onClick={() => go(2)}>
                Continue
              </PrimaryButton>
            ) : (
              <PrimaryButton onClick={finish}>Start Watching</PrimaryButton>
            )}
          </div>
        </div>
      </footer>
    </div>
  );
}

function PrimaryButton({ children, disabled, onClick }: { children: ReactNode; disabled?: boolean; onClick: () => void }) {
  return (
    <button className="btn lg primary setup-primary" disabled={disabled} onClick={onClick}>
      {children}
    </button>
  );
}

function ServiceTile({ service, selected, toggle }: { service: StreamingService; selected: boolean; toggle: () => void }) {
  return (
    <button
      type="button"
      className="service-tile"
      aria-pressed={selected}
      title={selected ? `Remove ${service.name}` : `Add ${service.name}`}
      onClick={toggle}
      style={{ "--tint": serviceById(service.id)?.tint ?? "var(--blue)" } as CSSProperties}
    >
      <span className="tile-badge">
        <ServiceBadge service={service.id} size={60} />
      </span>
      <span className="tile-name">{service.name}</span>
      <span className="tile-check" aria-hidden="true">
        {selected && <Check strokeWidth={3} />}
      </span>
    </button>
  );
}

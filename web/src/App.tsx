import { useEffect, type ReactNode } from "react";
import { Compass } from "lucide-react";
import { CommandPalette } from "./components/CommandPalette";
import { PhoneVerificationGate } from "./components/PhoneVerification";
import { PlayRequests } from "./components/PlayRequests";
import { Shell } from "./components/Shell";
import { WelcomeFlow, useOnboardingStage } from "./components/WelcomeFlow";
import { Empty, Toasts } from "./components/ui";
import { trackEvent } from "./lib/analytics";
import { Link, ParamsProvider, match, useLocation } from "./lib/router";
import { startSync } from "./lib/sync";
import { Admin } from "./views/Admin";
import { AuthCallback } from "./views/AuthCallback";
import { Download } from "./views/Download";
import { Home } from "./views/Home";
import { History, Watchlist } from "./views/Library";
import { PrivacyPolicy, TermsOfService } from "./views/Legal";
import { NativeAuth } from "./views/NativeAuth";
import { PartyDownload } from "./views/PartyDownload";
import { Search } from "./views/Search";
import { Settings } from "./views/Settings";
import { SharedListInvite } from "./views/SharedListInvite";
import { Title } from "./views/Title";

const routes: [string, () => ReactNode][] = [
  ["/", () => <Home />],
  ["/search", () => <Search />],
  ["/watchlist", () => <Watchlist />],
  ["/list/:code", () => <SharedListInvite />],
  ["/history", () => <History />],
  ["/title/:mediaType/:id", () => <Title />],
  ["/party", () => <PartyDownload />],
  ["/party/:code", () => <PartyDownload />],
  ["/download", () => <Download />],
  ["/settings", () => <Settings />],
  ["/privacy", () => <PrivacyPolicy />],
  ["/terms", () => <TermsOfService />],
  ["/admin", () => <Admin />],
  ["/auth/callback", () => <AuthCallback />],
];

function NotFound() {
  return (
    <div className="center-screen">
      <Empty
        icon={<Compass />}
        title="This page doesn’t exist"
        action={
          <Link to="/" className="btn primary">
            Go home
          </Link>
        }
      >
        Check the link, or head back home.
      </Empty>
    </div>
  );
}

export function App() {
  const { path } = useLocation();
  const nativeBridge = path === "/auth/native";
  const stage = useOnboardingStage(path);
  useEffect(() => (nativeBridge ? undefined : startSync()), [nativeBridge]);
  useEffect(() => {
    if (!nativeBridge && path !== "/admin" && !path.startsWith("/auth/")) {
      trackEvent("pageview", path);
    }
  }, [nativeBridge, path]);

  // The Mac/iOS sign-in bridge renders on its own, without the app chrome.
  if (nativeBridge) {
    return (
      <>
        <NativeAuth />
        <Toasts />
      </>
    );
  }

  // First run: sign in (or sign up later), then choose services and region, as in the Mac and iOS apps.
  if (stage !== "app") {
    return (
      <>
        <WelcomeFlow stage={stage} />
        {stage !== "welcome" && <PhoneVerificationGate />}
        <Toasts />
      </>
    );
  }

  let page: ReactNode = <NotFound />;
  let params: Record<string, string> = {};
  for (const [pattern, render] of routes) {
    const found = match(pattern, path);
    if (found) {
      params = found;
      page = render();
      break;
    }
  }

  return (
    <Shell>
      <PlayRequests />
      <PhoneVerificationGate />
      <ParamsProvider value={params} key={path.startsWith("/party/") || path.startsWith("/title/") ? path : undefined}>
        {page}
      </ParamsProvider>
      <CommandPalette />
      <Toasts />
    </Shell>
  );
}

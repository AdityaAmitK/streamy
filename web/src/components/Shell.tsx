import { useEffect, type ReactNode } from "react";
import { Bookmark, Download, History, House, LibraryBig, LogIn, Moon, Search, Settings, Sun, Users } from "lucide-react";
import { session, signIn } from "../lib/auth";
import { theme, useShownServices } from "../lib/prefs";
import { Link, useLocation } from "../lib/router";
import type { StreamingService } from "../lib/services";
import { useStore } from "../lib/store";
import { library } from "../lib/sync";
import { toast } from "../lib/toast";
import { openPalette } from "./CommandPalette";
import { Avatar, ServiceBadge } from "./ui";

const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);
const isWindows = typeof navigator !== "undefined" && /Win/i.test(navigator.platform || navigator.userAgent);
const isDesktopShell =
  (typeof navigator !== "undefined" && /\bElectron\//i.test(navigator.userAgent)) ||
  (typeof document !== "undefined" && document.documentElement.dataset.streamyDesktop === "1");
export const modKey = isMac ? "⌘" : "Ctrl";

function current(path: string, prefix: string) {
  return prefix === "/" ? path === "/" : path === prefix || path.startsWith(prefix + "/");
}

function openService(service: StreamingService | undefined) {
  if (service) window.open(service.home, "_blank", "noopener,noreferrer");
}

export function Shell({ children }: { children: ReactNode }) {
  const { path } = useLocation();
  const user = useStore(session)?.user;
  const lib = useStore(library);
  const mode = useStore(theme);
  const sources = useShownServices();
  const isDesktopApp = isDesktopShell;
  const partyCode = /^\/party\/([^/]+)/.exec(path)?.[1]?.toUpperCase();
  const unwatched = lib.watchlist.filter((item) => !item.watchedAt).length;

  // ⌘1…⌘N open the shown sources in sidebar order, as in the Mac sidebar (where the browser lets the page see the shortcut).
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (!(isMac ? event.metaKey : event.ctrlKey) || event.shiftKey || event.altKey) return;
      const index = Number(event.key) - 1;
      if (!Number.isInteger(index) || index < 0 || index >= sources.length) return;
      event.preventDefault();
      openService(sources[index]);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [sources]);

  const nav = (to: string, label: string, icon: ReactNode, extra?: ReactNode) => (
    <Link to={to} className="nav-item" aria-current={current(path, to) ? "page" : undefined}>
      {icon}
      <span className="label">{label}</span>
      {extra}
    </Link>
  );

  const startSignIn = () => signIn().catch((error) => toast(error.message, "error"));
  const syncLabel =
    lib.status === "synced" ? "Synced" : lib.status === "loading" ? "Syncing…" : lib.status === "offline" ? "Offline" : lib.status === "error" ? "Sync paused" : "On this browser";
  const toggleTheme = () => theme.set(mode === "dark" ? "light" : "dark");

  return (
    <div className="app">
      <aside className="sidebar" aria-label="Streamy">
        <button className="search-trigger" onClick={openPalette} aria-label="Quick search">
          <Search />
          Search
          <kbd>{modKey}K</kbd>
        </button>

        <nav aria-label="Library">
          <div className="side-head">Library</div>
          <div className="side-group">
            {nav("/", "Home", <House />)}
            {nav("/search", "Search", <Search />)}
            {nav("/watchlist", "Watchlist", <Bookmark />, unwatched ? <span className="count">{unwatched}</span> : null)}
            {nav("/history", "History", <History />)}
          </div>
        </nav>

        <nav aria-label="Sources">
          <div className="side-head">Sources</div>
          <div className="side-group">
            {sources.map((service, index) => (
              <a key={service.id} className="nav-item" href={service.home} target="_blank" rel="noopener noreferrer" title={`Open ${service.name} in a new tab`}>
                <ServiceBadge service={service.id} size={24} />
                <span className="label">{service.name}</span>
                {index < 9 && (
                  <span className="hint" aria-hidden="true">
                    {modKey}
                    {index + 1}
                  </span>
                )}
              </a>
            ))}
          </div>
        </nav>

        <nav aria-label="More" style={{ marginTop: 10 }}>
          <div className="side-group">
            {nav("/party", "Watch Party", <Users />, partyCode ? <span className="code-pill">{partyCode}</span> : null)}
            {!isDesktopApp && nav("/download", isWindows ? "Install Windows App" : isMac ? "Download Mac App" : "Get the Apps", <Download />)}
            {nav("/settings", "Settings", <Settings />)}
          </div>
        </nav>

        <div className="sidebar-foot">
          <div className="foot-row">
            {user ? (
              <Link to="/settings" className="account-chip">
                <Avatar name={user.name || user.email} size="sm" />
                <span className="meta">
                  <b>{user.name || user.email}</b>
                  <span>{syncLabel}</span>
                </span>
              </Link>
            ) : (
              <button className="nav-item" onClick={startSignIn} style={{ flex: 1 }}>
                <LogIn />
                <span className="label">Sign In with Google</span>
              </button>
            )}
            <button className="btn ghost icon sm" onClick={toggleTheme} aria-label={`Switch to ${mode === "dark" ? "light" : "dark"} appearance`} title="Appearance">
              {mode === "dark" ? <Sun /> : <Moon />}
            </button>
          </div>
          <div style={{ display: "flex", gap: 10, padding: "6px 6px 0", fontSize: 11, opacity: 0.65 }}>
            <Link to="/privacy">Privacy</Link>
            <Link to="/terms">Terms</Link>
            <a href="https://github.com/AdityaAmitK/streamy" target="_blank" rel="noopener noreferrer">
              GitHub
            </a>
          </div>
        </div>
      </aside>

      <main className="main" id="main">
        <div className="mobile-top">
          <Link to="/" className="brand" aria-label="Streamy home">
            <img src="/assets/favicon-64.png" alt="" />
            Streamy
          </Link>
          <div className="row" style={{ gap: 4 }}>
            {!isDesktopApp && (
              <Link to="/download" className="btn ghost icon" aria-label="Download Streamy">
                <Download />
              </Link>
            )}
            <button className="btn ghost icon" onClick={toggleTheme} aria-label="Toggle appearance">
              {mode === "dark" ? <Sun /> : <Moon />}
            </button>
            {user ? (
              <Link to="/settings" aria-label="Account">
                <Avatar name={user.name || user.email} size="sm" />
              </Link>
            ) : (
              <button className="btn sm" onClick={startSignIn}>
                Sign In
              </button>
            )}
          </div>
        </div>
        {children}
      </main>

      <nav className="tabbar" aria-label="Tabs">
        <Link to="/" aria-current={current(path, "/") ? "page" : undefined}>
          <House />
          Home
        </Link>
        <Link to="/search" aria-current={current(path, "/search") ? "page" : undefined}>
          <Search />
          Search
        </Link>
        <Link to="/watchlist" aria-current={current(path, "/watchlist") || current(path, "/history") ? "page" : undefined}>
          <LibraryBig />
          Library
        </Link>
        <Link to="/party" aria-current={current(path, "/party") ? "page" : undefined}>
          <Users />
          Party
        </Link>
        <Link to="/settings" aria-current={current(path, "/settings") || current(path, "/download") ? "page" : undefined}>
          <Settings />
          Settings
        </Link>
      </nav>
    </div>
  );
}

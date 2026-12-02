import type { ReactNode } from "react";
import { Bookmark, Download, History, Home, LibraryBig, LogIn, Moon, PartyPopper, Search, Settings, Sun } from "lucide-react";
import { session, signIn } from "../lib/auth";
import { theme } from "../lib/prefs";
import { Link, useLocation } from "../lib/router";
import { useStore } from "../lib/store";
import { library } from "../lib/sync";
import { toast } from "../lib/toast";
import { openPalette } from "./CommandPalette";
import { Avatar } from "./ui";

const isMac = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);
export const modKey = isMac ? "⌘" : "Ctrl";

function current(path: string, prefix: string) {
  return prefix === "/" ? path === "/" : path === prefix || path.startsWith(prefix + "/");
}

export function Shell({ children }: { children: ReactNode }) {
  const { path } = useLocation();
  const user = useStore(session)?.user;
  const lib = useStore(library);
  const mode = useStore(theme);

  const nav = (to: string, label: string, icon: ReactNode, count?: number) => (
    <Link to={to} className="nav-item" aria-current={current(path, to) ? "page" : undefined}>
      {icon}
      {label}
      {count ? <span className="count">{count}</span> : null}
    </Link>
  );

  const startSignIn = () => signIn().catch((error) => toast(error.message, "error"));
  const syncLabel =
    lib.status === "synced" ? "Synced" : lib.status === "loading" ? "Syncing…" : lib.status === "offline" ? "Offline" : lib.status === "error" ? "Sync paused" : "On this browser";

  return (
    <div className="app">
      <div className="ambient" aria-hidden="true" />
      <aside className="sidebar" aria-label="Streamy">
        <Link to="/" className="brand" aria-label="Streamy home">
          <img src="/assets/favicon-64.png" alt="" />
          Streamy
          <small>Web</small>
        </Link>
        <button className="search-trigger" onClick={openPalette}>
          <Search size={16} />
          Search titles, links…
          <kbd>{modKey} K</kbd>
        </button>
        <nav aria-label="Main" style={{ display: "grid", gap: 2 }}>
          {nav("/", "Home", <Home />)}
          {nav("/search", "Search", <Search />)}
          {nav("/party", "Watch Party", <PartyPopper />)}
          <div className="nav-label">Library</div>
          {nav("/watchlist", "Watchlist", <Bookmark />, lib.watchlist.length)}
          {nav("/history", "History", <History />, lib.history.length)}
          <div className="nav-label">Streamy</div>
          {nav("/download", "Get the apps", <Download />)}
          {nav("/settings", "Settings", <Settings />)}
        </nav>
        <div className="sidebar-foot">
          <button
            className="btn ghost sm"
            style={{ justifyContent: "flex-start" }}
            onClick={() => theme.set(mode === "dark" ? "light" : "dark")}
            aria-label={`Switch to ${mode === "dark" ? "light" : "dark"} mode`}
          >
            {mode === "dark" ? <Sun /> : <Moon />}
            {mode === "dark" ? "Light mode" : "Dark mode"}
          </button>
          {user ? (
            <Link to="/settings" className="account-chip">
              <Avatar name={user.name || user.email} />
              <span className="meta">
                <b>{user.name || user.email}</b>
                <span>{syncLabel}</span>
              </span>
            </Link>
          ) : (
            <button className="btn primary" onClick={startSignIn}>
              <LogIn />
              Sign in with Google
            </button>
          )}
        </div>
      </aside>

      <main className="main" id="main">
        <div className="mobile-top">
          <Link to="/" className="brand" aria-label="Streamy home">
            <img src="/assets/favicon-64.png" alt="" />
            Streamy
          </Link>
          <div className="row">
            <button className="btn ghost icon sm" onClick={openPalette} aria-label="Quick search">
              <Search />
            </button>
            <button className="btn ghost icon sm" onClick={() => theme.set(mode === "dark" ? "light" : "dark")} aria-label="Toggle theme">
              {mode === "dark" ? <Sun /> : <Moon />}
            </button>
            {user ? (
              <Link to="/settings" aria-label="Account">
                <Avatar name={user.name || user.email} size="sm" />
              </Link>
            ) : (
              <button className="btn sm" onClick={startSignIn}>
                Sign in
              </button>
            )}
          </div>
        </div>
        {children}
      </main>

      <nav className="tabbar" aria-label="Tabs">
        <Link to="/" aria-current={current(path, "/") ? "page" : undefined}>
          <Home />
          Home
        </Link>
        <Link to="/search" aria-current={current(path, "/search") ? "page" : undefined}>
          <Search />
          Search
        </Link>
        <Link to="/party" aria-current={current(path, "/party") ? "page" : undefined}>
          <PartyPopper />
          Party
        </Link>
        <Link to="/watchlist" aria-current={current(path, "/watchlist") || current(path, "/history") ? "page" : undefined}>
          <LibraryBig />
          Library
        </Link>
        <Link to="/settings" aria-current={current(path, "/settings") || current(path, "/download") ? "page" : undefined}>
          <Settings />
          Settings
        </Link>
      </nav>
    </div>
  );
}

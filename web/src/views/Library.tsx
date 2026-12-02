import { useState } from "react";
import { Bookmark, History as HistoryIcon, LogIn, Search } from "lucide-react";
import { HistoryRow, WatchlistRow, cleanTitle } from "../components/LibraryCards";
import { Empty, Notice, ServiceBadge, serviceName } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { useTitle } from "../lib/hooks";
import { Link } from "../lib/router";
import { useStore } from "../lib/store";
import { isInProgress, library } from "../lib/sync";

function LibraryTabs({ active }: { active: "watchlist" | "history" }) {
  return (
    <nav className="segmented" aria-label="Library">
      <Link to="/watchlist" aria-current={active === "watchlist" ? "page" : undefined}>
        Watchlist
      </Link>
      <Link to="/history" aria-current={active === "history" ? "page" : undefined}>
        History
      </Link>
    </nav>
  );
}

function SyncNote() {
  const user = useStore(session)?.user;
  const lib = useStore(library);
  if (!user) {
    return (
      <Notice>
        Saved on this browser only.{" "}
        <button className="grad-text" style={{ fontWeight: 700 }} onClick={() => signIn()}>
          Sign in
        </button>{" "}
        to sync with Streamy on your Mac, iPhone and iPad.
      </Notice>
    );
  }
  if (lib.status === "error" || lib.status === "offline") return <Notice tone="error">{lib.message ?? "Sync is paused. Changes are kept here and upload when you’re back online."}</Notice>;
  return null;
}

function ServiceFilter({ services, value, onChange }: { services: string[]; value: string; onChange: (v: string) => void }) {
  if (services.length < 2) return null;
  return (
    <div className="row wrap" role="group" aria-label="Filter by service">
      <button className="chip" aria-pressed={value === ""} onClick={() => onChange("")}>
        All services
      </button>
      {services.map((s) => (
        <button key={s} className="chip" aria-pressed={value === s} onClick={() => onChange(value === s ? "" : s)}>
          <ServiceBadge service={s} size={16} />
          {serviceName(s)}
        </button>
      ))}
    </div>
  );
}

const matches = (title: string, service: string, query: string) => !query || cleanTitle(title, service).toLowerCase().includes(query.toLowerCase());

export function Watchlist() {
  useTitle("Watchlist");
  const lib = useStore(library);
  const [status, setStatus] = useState<"all" | "unwatched" | "watched">("all");
  const [service, setService] = useState("");
  const [query, setQuery] = useState("");
  const services = [...new Set(lib.watchlist.map((i) => i.service))];
  const items = lib.watchlist.filter(
    (i) => (status === "all" || (status === "watched") === !!i.watchedAt) && (!service || i.service === service) && matches(i.title, i.service, query),
  );

  return (
    <>
      <div className="page-head">
        <div>
          <h1>Watchlist</h1>
          <p>Everything you’ve saved, on every device. Play it on its service or start a watch party.</p>
        </div>
        <LibraryTabs active="watchlist" />
      </div>
      <SyncNote />
      {lib.watchlist.length === 0 ? (
        <div style={{ marginTop: 18 }}>
          <Empty
            icon={<Bookmark />}
            title="Your watchlist is empty"
            action={
              <Link to="/search" className="btn primary">
                <Search />
                Find something to watch
              </Link>
            }
          >
            Save titles from search or a title page. Anything you save in Streamy on Mac or iPhone shows up here too.
          </Empty>
        </div>
      ) : (
        <>
          <div className="toolbar" style={{ marginTop: 16 }}>
            <input className="input grow" value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Filter by title" aria-label="Filter watchlist by title" />
            <div className="segmented" role="group" aria-label="Watched status">
              {(["all", "unwatched", "watched"] as const).map((s) => (
                <button key={s} aria-pressed={status === s} onClick={() => setStatus(s)}>
                  {s === "all" ? "All" : s === "unwatched" ? "To watch" : "Watched"}
                </button>
              ))}
            </div>
          </div>
          <div style={{ marginBottom: 16 }}>
            <ServiceFilter services={services} value={service} onChange={setService} />
          </div>
          {items.length === 0 ? (
            <p className="muted">Nothing matches these filters.</p>
          ) : (
            <div className="list">
              {items.map((item) => (
                <WatchlistRow key={item.id} item={item} />
              ))}
            </div>
          )}
        </>
      )}
    </>
  );
}

export function History() {
  useTitle("History");
  const lib = useStore(library);
  const user = useStore(session)?.user;
  const [scope, setScope] = useState<"all" | "progress" | "finished">("all");
  const [service, setService] = useState("");
  const [query, setQuery] = useState("");
  const services = [...new Set(lib.history.map((i) => i.service))];
  const items = lib.history.filter(
    (i) =>
      (scope === "all" || (scope === "progress" ? isInProgress(i) : i.completed)) && (!service || i.service === service) && matches(i.title, i.service, query),
  );

  return (
    <>
      <div className="page-head">
        <div>
          <h1>History</h1>
          <p>What you’ve played in Streamy on Mac and iPhone, with where you stopped.</p>
        </div>
        <LibraryTabs active="history" />
      </div>
      <SyncNote />
      {lib.history.length === 0 ? (
        <div style={{ marginTop: 18 }}>
          <Empty
            icon={<HistoryIcon />}
            title="No history yet"
            action={
              !user ? (
                <button className="btn primary" onClick={() => signIn()}>
                  <LogIn />
                  Sign in to see your history
                </button>
              ) : undefined
            }
          >
            Titles you play in the Streamy apps appear here with your progress, so you can resume or watch together.
          </Empty>
        </div>
      ) : (
        <>
          <div className="toolbar" style={{ marginTop: 16 }}>
            <input className="input grow" value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Filter by title" aria-label="Filter history by title" />
            <div className="segmented" role="group" aria-label="Progress">
              {(["all", "progress", "finished"] as const).map((s) => (
                <button key={s} aria-pressed={scope === s} onClick={() => setScope(s)}>
                  {s === "all" ? "All" : s === "progress" ? "In progress" : "Finished"}
                </button>
              ))}
            </div>
          </div>
          <div style={{ marginBottom: 16 }}>
            <ServiceFilter services={services} value={service} onChange={setService} />
          </div>
          {items.length === 0 ? (
            <p className="muted">Nothing matches these filters.</p>
          ) : (
            <div className="list">
              {items.map((item) => (
                <HistoryRow key={`${item.service}:${item.url}`} item={item} />
              ))}
            </div>
          )}
        </>
      )}
    </>
  );
}

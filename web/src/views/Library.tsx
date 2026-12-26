import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { Bookmark, Check, Copy, ExternalLink, History as HistoryIcon, LogIn, Plus, Search, Share2, Trash2, Users } from "lucide-react";
import { HistoryRow, WatchlistRow, cleanTitle } from "../components/LibraryCards";
import { Empty, Notice, ServiceBadge, serviceName } from "../components/ui";
import { session, signIn } from "../lib/auth";
import { api, client, type SharedWatchlistItem, type SharedWatchlistSummary } from "../lib/client";
import { useTitle } from "../lib/hooks";
import { Link, useLocation } from "../lib/router";
import { useStore } from "../lib/store";
import { isInProgress, library } from "../lib/sync";
import { toast } from "../lib/toast";

const LIBRARY_BATCH_SIZE = 50;
const LIBRARY_RESTORE_STEP = 250;
// Sync rebuilds the item objects even when their persisted fields are unchanged.
function sameRowItem<T extends object>({ item: previous }: { item: T }, { item: next }: { item: T }) {
  if (previous === next) return true;
  const keys = Object.keys(previous) as (keyof T)[];
  return keys.length === Object.keys(next).length &&
    keys.every((key) => Object.is(previous[key], next[key]));
}

const PersonalWatchlistRow = memo(WatchlistRow, sameRowItem);
const PersonalHistoryRow = memo(HistoryRow, sameRowItem);

function useLibraryRows(total: number, view: string) {
  const [limit, setLimit] = useState<number>(() => window.history.state?.streamyLibraryRows ?? LIBRARY_BATCH_SIZE);
  const [previousView, setPreviousView] = useState(view);
  const sentinel = useRef<HTMLDivElement>(null);
  const hasMore = total > limit;

  if (previousView !== view) {
    setPreviousView(view);
    setLimit(LIBRARY_BATCH_SIZE);
  }

  useLayoutEffect(() => {
    // Save enough height for Back/Forward without writing history on every batch.
    const state = window.history.state;
    const restoreLimit = limit === LIBRARY_BATCH_SIZE
      ? limit
      : Math.ceil(limit / LIBRARY_RESTORE_STEP) * LIBRARY_RESTORE_STEP;
    if ((state?.streamyLibraryRows ?? LIBRARY_BATCH_SIZE) !== restoreLimit) {
      try {
        window.history.replaceState({ ...state, streamyLibraryRows: restoreLimit }, "");
      } catch {
        // Browsers can limit history writes during rapid scrolling.
      }
    }
  }, [limit]);

  useEffect(() => {
    if (!hasMore || !sentinel.current) return;
    const observer = new IntersectionObserver((entries) => {
      if (!entries.some((entry) => entry.isIntersecting)) return;
      observer.disconnect();
      setLimit((current) => current === limit ? current + LIBRARY_BATCH_SIZE : current);
    }, { rootMargin: "0px 0px 800px" });
    observer.observe(sentinel.current);
    return () => observer.disconnect();
  }, [hasMore, limit, view]);

  return {
    limit,
    deferOffscreen: total > LIBRARY_BATCH_SIZE && limit > LIBRARY_BATCH_SIZE,
    sentinel: hasMore ? <div ref={sentinel} aria-hidden="true" /> : null,
    append: hasMore ? () => setLimit(limit + LIBRARY_BATCH_SIZE) : undefined,
  };
}

function LibraryRows({ children, items, append, deferOffscreen }: {
  children: ReactNode;
  items: readonly object[];
  append?: () => void;
  deferOffscreen: boolean;
}) {
  const focused = useRef<{ button: HTMLButtonElement; row: Element; index: number; action: number } | null>(null);
  const list = useRef<HTMLDivElement>(null);

  useLayoutEffect(() => {
    const previous = focused.current;
    if (!previous || !list.current) return;
    const rows = list.current.children;
    if (previous.button.isConnected) {
      previous.index = Array.prototype.indexOf.call(rows, previous.row);
    } else {
      focused.current = null;
      if (document.activeElement !== document.body) return;
      const row = rows[Math.min(previous.index, rows.length - 1)];
      row?.querySelectorAll("button")[previous.action]?.focus({ preventScroll: true });
    }
  }, [items]);

  return (
    <div
      className={deferOffscreen ? "list library-rows" : "list"}
      ref={list}
      onFocus={(event) => {
        const button = event.target;
        if (!(button instanceof HTMLButtonElement)) return;
        const row = button.closest(".list-row");
        if (!row) return;
        focused.current = {
          button,
          row,
          index: Array.prototype.indexOf.call(event.currentTarget.children, row),
          action: Array.prototype.indexOf.call(row.querySelectorAll("button"), button),
        };
      }}
      onBlur={(event) => {
        if (event.relatedTarget) focused.current = null;
      }}
      onKeyDown={(event) => {
        if (!append || event.key !== "Tab" || event.shiftKey || event.altKey || event.ctrlKey || event.metaKey) return;
        const tail = event.currentTarget.lastElementChild;
        if (event.target !== tail?.querySelector(".actions > button:last-child")) return;
        // Extend the list before the browser resolves the next Tab stop.
        flushSync(append);
      }}
    >
      {children}
    </div>
  );
}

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
        <button className="link" onClick={() => signIn()}>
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
  const user = useStore(session)?.user;
  const lib = useStore(library);
  const { search } = useLocation();
  const initialListId = new URLSearchParams(search).get("list");

  const [sharedLists, setSharedLists] = useState<SharedWatchlistSummary[]>([]);
  const [selectedListId, setSelectedListId] = useState<string | null>(initialListId);
  const [sharedItems, setSharedItems] = useState<SharedWatchlistItem[]>([]);
  const [sharedStatus, setSharedStatus] = useState<"unwatched" | "watched" | "all">("unwatched");
  const [newUrl, setNewUrl] = useState("");
  const [newTitle, setNewTitle] = useState("");
  const [status, setStatus] = useState<"all" | "unwatched" | "watched">("all");
  const [service, setService] = useState("");
  const [query, setQuery] = useState("");

  useEffect(() => {
    if (!user) {
      setSharedLists([]);
      setSelectedListId(null);
      return;
    }
    return client.onUpdate(api.watchlist.list, {}, (lists) => {
      setSharedLists(lists);
    });
  }, [user]);

  useEffect(() => {
    if (!user || !selectedListId) {
      setSharedItems([]);
      return;
    }
    return client.onUpdate(api.watchlist.changes, { watchlistId: selectedListId, limit: 200 }, (res) => {
      if (!res) return;
      setSharedItems(res.items.filter((i) => !i.deleted));
    });
  }, [user, selectedListId]);

  const activeShared = selectedListId ? sharedLists.find((l) => l.id === selectedListId) ?? null : null;

  async function createSharedList() {
    const name = window.prompt("New Shared Watchlist name (e.g. Me & Bro):");
    if (!name?.trim()) return;
    try {
      const res = await client.mutation(api.watchlist.create, { name: name.trim() });
      setSelectedListId(res.id);
      toast(`Created ${res.name}`);
    } catch (err) {
      toast(err instanceof Error ? err.message : "Could not create list.", "error");
    }
  }

  async function joinSharedList() {
    const input = window.prompt("Paste a 6-character invite code or Streamy list link:");
    if (!input?.trim()) return;
    const matchCode = input.trim().match(/([A-Za-z0-9]{6})$/)?.[1]?.toUpperCase() ?? input.trim().toUpperCase();
    try {
      const res = await client.mutation(api.watchlist.joinByCode, { code: matchCode });
      setSelectedListId(res.id);
      toast(`Joined ${res.name}`);
    } catch (err) {
      toast(err instanceof Error ? err.message : "Could not join list.", "error");
    }
  }

  async function addLinkToShared(e: React.FormEvent) {
    e.preventDefault();
    if (!activeShared || !newUrl.trim()) return;
    const raw = newUrl.trim();
    const url = raw.includes("://") ? raw : `https://${raw}`;
    try {
      const parsed = new URL(url);
      const res = await client.mutation(api.watchlist.addItem, {
        watchlistId: activeShared.id,
        title: newTitle.trim() || parsed.hostname.replace(/^www\./, ""),
        mediaUrl: parsed.toString(),
      });
      setNewUrl("");
      setNewTitle("");
      toast(res.duplicate ? "Already in To Watch" : `Added to ${activeShared.name}`);
    } catch (err) {
      toast(err instanceof Error ? err.message : "Enter a valid URL.", "error");
    }
  }

  const services = useMemo(() => [...new Set(lib.watchlist.map((i) => i.service))], [lib.watchlist]);
  const items = useMemo(() => lib.watchlist.filter(
    (i) => (status === "all" || (status === "watched") === !!i.watchedAt) && (!service || i.service === service) && matches(i.title, i.service, query),
  ), [lib.watchlist, status, service, query]);

  const rows = useLibraryRows(activeShared ? 0 : items.length, JSON.stringify([activeShared?.id, status, service, query]));
  const rowElements = useMemo(() => activeShared ? [] : items.map((item) => (
    <PersonalWatchlistRow key={item.id} item={item} />
  )), [activeShared, items]);

  const visibleSharedItems = sharedItems
    .filter((i) => {
      if (sharedStatus === "unwatched" && i.status !== "to_watch") return false;
      if (sharedStatus === "watched" && i.status !== "watched") return false;
      if (query && !i.title.toLowerCase().includes(query.toLowerCase()) && !i.addedByName.toLowerCase().includes(query.toLowerCase())) return false;
      return true;
    })
    .sort((a, b) => (a.status === b.status ? a.position - b.position : a.status === "to_watch" ? -1 : 1));

  return (
    <>
      <div className="page-head">
        <div>
          <h1>{activeShared ? activeShared.name : "Watchlist"}</h1>
          <p>
            {activeShared
              ? `${activeShared.toWatchCount} to watch · ${activeShared.watchedCount} watched · ${activeShared.memberCount} member${activeShared.memberCount === 1 ? "" : "s"}`
              : "Everything you’ve saved, on every device. Play it on its service or watch together."}
          </p>
        </div>
        <LibraryTabs active="watchlist" />
      </div>
      <SyncNote />

      {user && (
        <div className="row wrap" style={{ gap: 8, marginTop: 14, marginBottom: 14 }} role="group" aria-label="Watchlists">
          <button className="chip" aria-pressed={!selectedListId} onClick={() => setSelectedListId(null)}>
            Personal ({lib.watchlist.filter((w) => !w.watchedAt).length})
          </button>
          {sharedLists.map((list) => (
            <button key={list.id} className="chip" aria-pressed={selectedListId === list.id} onClick={() => setSelectedListId(list.id)}>
              {list.liveMemberCount > 0 && <span style={{ width: 7, height: 7, borderRadius: "50%", background: "#22c55e", display: "inline-block" }} />}
              <Users size={14} />
              {list.name} ({list.toWatchCount})
            </button>
          ))}
          <button className="chip" onClick={createSharedList}>
            <Plus size={14} /> New Shared
          </button>
          <button className="chip" onClick={joinSharedList}>
            Join Code
          </button>
        </div>
      )}

      {activeShared ? (
        <>
          <div className="toolbar" style={{ marginTop: 8 }}>
            <input className="input grow" value={query} onChange={(e) => setQuery(e.target.value)} placeholder="Filter shared list" />
            <div className="segmented" role="group" aria-label="Shared list status">
              {(["unwatched", "watched", "all"] as const).map((s) => (
                <button key={s} aria-pressed={sharedStatus === s} onClick={() => setSharedStatus(s)}>
                  {s === "unwatched" ? "To watch" : s === "watched" ? "Watched" : "All"}
                </button>
              ))}
            </div>
            <button
              className="btn"
              onClick={() => {
                navigator.clipboard?.writeText(`${window.location.origin}/list/${activeShared.code}`);
                toast(`Copied invite link (${activeShared.code})`);
              }}
            >
              <Share2 size={15} /> Share
            </button>
            <a className="btn primary" href={`streamy://list/${activeShared.code}`}>
              <ExternalLink size={15} /> {activeShared.liveMemberCount > 0 ? `Join Live (${activeShared.liveMemberCount})` : "Open in App"}
            </a>
          </div>

          <form onSubmit={addLinkToShared} className="row wrap" style={{ gap: 8, marginTop: 12, marginBottom: 16 }}>
            <input className="input grow" value={newUrl} onChange={(e) => setNewUrl(e.target.value)} placeholder="Paste YouTube, Netflix, Prime, or any video link…" />
            <input className="input" style={{ width: 200 }} value={newTitle} onChange={(e) => setNewTitle(e.target.value)} placeholder="Title (optional)" />
            <button className="btn primary" type="submit" disabled={!newUrl.trim()}>
              <Plus size={15} /> Add
            </button>
          </form>

          {visibleSharedItems.length === 0 ? (
            <Empty icon={<Users />} title={sharedStatus === "watched" ? "Nothing watched yet" : "No videos queued yet"}>
              {sharedStatus === "watched"
                ? "Videos you finish together automatically move here."
                : `Paste a link above or share code ${activeShared.code} so others can add videos too.`}
            </Empty>
          ) : (
            <div className="list">
              {visibleSharedItems.map((item) => (
                <div key={item.id} className="row" style={{ justifyContent: "space-between", padding: "10px 12px", borderRadius: 10, border: "1px solid var(--border)", gap: 12 }}>
                  <div style={{ minWidth: 0 }}>
                    <a href={item.mediaUrl} target="_blank" rel="noreferrer" style={{ fontWeight: 600, opacity: item.status === "watched" ? 0.6 : 1 }}>
                      {item.title}
                    </a>
                    <div className="muted" style={{ fontSize: 13 }}>
                      {item.service ? `${serviceName(item.service)} · ` : ""}Added by {item.addedByName}
                    </div>
                  </div>
                  <div className="row" style={{ gap: 6, flexShrink: 0 }}>
                    <button
                      className="btn"
                      title={item.status === "watched" ? "Mark as To Watch" : "Mark as Watched"}
                      onClick={() =>
                        client.mutation(api.watchlist.updateItem, {
                          watchlistId: activeShared.id,
                          itemId: item.id,
                          status: item.status === "watched" ? "to_watch" : "watched",
                        })
                      }
                    >
                      <Check size={15} />
                    </button>
                    <button
                      className="btn"
                      title="Copy link"
                      onClick={() => {
                        navigator.clipboard?.writeText(item.mediaUrl);
                        toast("Link copied");
                      }}
                    >
                      <Copy size={15} />
                    </button>
                    <button
                      className="btn"
                      title="Remove"
                      onClick={() => client.mutation(api.watchlist.removeItem, { watchlistId: activeShared.id, itemId: item.id })}
                    >
                      <Trash2 size={15} />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </>
      ) : lib.watchlist.length === 0 ? (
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
            <>
              <LibraryRows items={items} append={rows.append} deferOffscreen={rows.deferOffscreen}>
                {rowElements.slice(0, rows.limit)}
              </LibraryRows>
              {rows.sentinel}
            </>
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
  const services = useMemo(() => [...new Set(lib.history.map((i) => i.service))], [lib.history]);
  const items = useMemo(() => lib.history.filter(
    (i) =>
      (scope === "all" || (scope === "progress" ? isInProgress(i) : i.completed)) && (!service || i.service === service) && matches(i.title, i.service, query),
  ), [lib.history, scope, service, query]);

  const rows = useLibraryRows(items.length, JSON.stringify([scope, service, query]));
  const rowElements = useMemo(() => items.map((item) => (
    <PersonalHistoryRow key={`${item.service}:${item.url}`} item={item} />
  )), [items]);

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
            <>
              <LibraryRows items={items} append={rows.append} deferOffscreen={rows.deferOffscreen}>
                {rowElements.slice(0, rows.limit)}
              </LibraryRows>
              {rows.sentinel}
            </>
          )}
        </>
      )}
    </>
  );
}

import { useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { Bookmark, Download, ExternalLink, History, Home, Link2, PartyPopper, Search, Settings, Users } from "lucide-react";
import { openExternal, startPartyWith } from "../lib/actions";
import { useAsync, useDebounced } from "../lib/hooks";
import { detectMedia, normalizeURL } from "../lib/media";
import { normalizeCode } from "../lib/party";
import { rememberSearch } from "../lib/prefs";
import { navigate } from "../lib/router";
import { Store, useStore } from "../lib/store";
import { image, searchMulti } from "../lib/tmdb";

const open = new Store(false);
export const openPalette = () => open.set(true);

interface Item {
  id: string;
  group: string;
  label: string;
  hint?: string;
  icon?: ReactNode;
  thumb?: string;
  run: () => void;
}

export function CommandPalette() {
  const isOpen = useStore(open);

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        open.set(!open.get());
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  return isOpen ? <Palette onClose={() => open.set(false)} /> : null;
}

function Palette({ onClose }: { onClose: () => void }) {
  const [query, setQuery] = useState("");
  const [index, setIndex] = useState(0);
  const listRef = useRef<HTMLDivElement>(null);
  const debounced = useDebounced(query.trim(), 250);
  const url = normalizeURL(query);
  const results = useAsync(debounced.length >= 2 && !url ? () => searchMulti(debounced) : null, [debounced, !!url]);

  const items = useMemo<Item[]>(() => {
    const list: Item[] = [];
    const go = (to: string) => () => {
      navigate(to);
      onClose();
    };
    if (url) {
      const media = detectMedia(url);
      list.push({
        id: "party-url",
        group: "Link",
        label: "Start a watch party with this link",
        hint: media.kind === "service" ? media.service.name : media.kind === "youtube" ? "YouTube · synced player" : media.kind === "video" ? "Video file · synced player" : url,
        icon: <PartyPopper />,
        run: () => {
          startPartyWith({ url, service: media.kind === "service" ? media.service.id : media.kind === "youtube" ? "youtube" : undefined });
          onClose();
        },
      });
      list.push({ id: "open-url", group: "Link", label: "Open link", hint: url, icon: <ExternalLink />, run: () => (openExternal(url), onClose()) });
    }
    const code = normalizeCode(query);
    if (!url && /^[A-HJ-NP-Z2-9]{6}$/.test(code)) {
      list.push({ id: "join", group: "Watch party", label: `Join party ${code}`, icon: <Users />, run: go(`/party/${code}`) });
    }
    for (const title of (results.data ?? []).slice(0, 8)) {
      list.push({
        id: `t-${title.mediaType}-${title.id}`,
        group: "Titles",
        label: title.title,
        hint: `${title.mediaType === "tv" ? "Series" : "Movie"}${title.year ? ` · ${title.year}` : ""}`,
        thumb: image(title.poster, "w185") ?? "",
        run: () => {
          rememberSearch(debounced);
          go(`/title/${title.mediaType}/${title.id}`)();
        },
      });
    }
    if (debounced.length >= 2 && !url) {
      list.push({ id: "all", group: "Titles", label: `See all results for “${debounced}”`, icon: <Search />, run: go(`/search?q=${encodeURIComponent(debounced)}`) });
    }
    const pages: [string, string, ReactNode][] = [
      ["Home", "/", <Home key="h" />],
      ["Search", "/search", <Search key="s" />],
      ["Watch Party", "/party", <PartyPopper key="p" />],
      ["Watchlist", "/watchlist", <Bookmark key="w" />],
      ["History", "/history", <History key="hi" />],
      ["Get the apps", "/download", <Download key="d" />],
      ["Settings", "/settings", <Settings key="se" />],
    ];
    const needle = query.trim().toLowerCase();
    for (const [label, to, icon] of pages) {
      if (!needle || label.toLowerCase().includes(needle)) list.push({ id: `nav-${to}`, group: "Go to", label, icon, run: go(to) });
    }
    if (!list.length && query.trim()) list.push({ id: "none", group: "Titles", label: results.loading ? "Searching…" : "No matches", icon: <Link2 />, run: () => {} });
    return list;
  }, [url, query, debounced, results.data, results.loading, onClose]);

  useEffect(() => setIndex(0), [query, results.data]);
  useEffect(() => {
    listRef.current?.querySelector(`[data-index="${index}"]`)?.scrollIntoView({ block: "nearest" });
  }, [index]);

  const onKey = (event: React.KeyboardEvent) => {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      setIndex((i) => Math.min(items.length - 1, i + 1));
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      setIndex((i) => Math.max(0, i - 1));
    } else if (event.key === "Enter") {
      event.preventDefault();
      items[index]?.run();
    } else if (event.key === "Escape") {
      onClose();
    }
  };

  let lastGroup = "";
  return (
    <div className="overlay" onMouseDown={(e) => e.target === e.currentTarget && onClose()}>
      <div className="palette" role="dialog" aria-modal="true" aria-label="Quick search">
        <div className="palette-input">
          <Search />
          <input
            autoFocus
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            onKeyDown={onKey}
            placeholder="Search movies & series, paste a link, or enter a party code"
            aria-label="Search"
            role="combobox"
            aria-expanded="true"
            aria-controls="palette-list"
            aria-activedescendant={items[index] ? `pi-${items[index].id}` : undefined}
          />
          {results.loading && <span className="spinner" aria-label="Searching" />}
        </div>
        <div className="palette-list" id="palette-list" role="listbox" ref={listRef}>
          {items.map((item, i) => {
            const header = item.group !== lastGroup ? <div className="palette-group">{item.group}</div> : null;
            lastGroup = item.group;
            return (
              <div key={item.id}>
                {header}
                <button
                  id={`pi-${item.id}`}
                  data-index={i}
                  className="palette-item"
                  role="option"
                  aria-selected={i === index}
                  onMouseMove={() => setIndex(i)}
                  onClick={item.run}
                >
                  {item.thumb !== undefined ? (
                    item.thumb ? <img className="thumb" src={item.thumb} alt="" /> : <span className="thumb" style={{ width: 34, height: 50, borderRadius: 6, background: "var(--surface-2)" }} />
                  ) : (
                    <span className="ico">{item.icon}</span>
                  )}
                  <span className="txt">
                    <b>{item.label}</b>
                    {item.hint && <span>{item.hint}</span>}
                  </span>
                </button>
              </div>
            );
          })}
        </div>
        <div className="palette-foot">
          <span>
            <kbd>↑</kbd> <kbd>↓</kbd> to move
          </span>
          <span>
            <kbd>↵</kbd> to open
          </span>
          <span>
            <kbd>esc</kbd> to close
          </span>
        </div>
      </div>
    </div>
  );
}

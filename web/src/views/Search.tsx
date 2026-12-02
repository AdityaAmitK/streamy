import { useEffect, useRef, useState } from "react";
import { Clock, ExternalLink, Film, Link2, PartyPopper, Search as SearchIcon, X } from "lucide-react";
import { Empty, Notice, PosterCard, PosterSkeletons, ServiceBadge } from "../components/ui";
import { openExternal, startPartyWith } from "../lib/actions";
import { useAsync, useDebounced, useTitle } from "../lib/hooks";
import { detectMedia, normalizeURL } from "../lib/media";
import { recentSearches, rememberSearch } from "../lib/prefs";
import { navigate, useLocation } from "../lib/router";
import { SERVICES, searchURL } from "../lib/services";
import { useStore } from "../lib/store";
import { searchMulti } from "../lib/tmdb";

type Filter = "all" | "movie" | "tv";

export function Search() {
  const { search } = useLocation();
  const [query, setQuery] = useState(search.get("q") ?? "");
  const [filter, setFilter] = useState<Filter>((search.get("type") as Filter) || "all");
  const recent = useStore(recentSearches);
  const input = useRef<HTMLInputElement>(null);
  const debounced = useDebounced(query.trim(), 300);
  const url = normalizeURL(query);
  const results = useAsync(debounced.length >= 2 && !url ? () => searchMulti(debounced) : null, [debounced, !!url]);
  useTitle(debounced ? `“${debounced}”` : "Search");

  useEffect(() => {
    const params = new URLSearchParams();
    if (debounced && !url) params.set("q", debounced);
    if (filter !== "all") params.set("type", filter);
    const next = `/search${params.size ? `?${params}` : ""}`;
    if (next !== location.pathname + location.search) navigate(next, { replace: true });
  }, [debounced, filter, url]);

  // Another page (the quick search) sent a new query while this one is open.
  const external = search.get("q") ?? "";
  useEffect(() => {
    if (external && external !== debounced) setQuery(external);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [external]);

  useEffect(() => {
    if (results.data?.length) rememberSearch(debounced);
  }, [results.data, debounced]);

  const filtered = (results.data ?? []).filter((t) => filter === "all" || t.mediaType === filter);
  const media = url ? detectMedia(url) : null;

  return (
    <>
      <div className="search-hero">
        <h1 style={{ fontSize: "clamp(1.8rem, 3.4vw, 2.5rem)", fontWeight: 800 }}>Search</h1>
        <div className="input-wrap">
          <SearchIcon />
          <input
            ref={input}
            className="input xl"
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="Movies, series, or paste any video link"
            aria-label="Search movies and series, or paste a link"
            autoFocus
            spellCheck={false}
          />
          {query && (
            <button className="btn ghost icon sm" style={{ position: "absolute", right: 10, top: "50%", translate: "0 -50%" }} aria-label="Clear search" onClick={() => (setQuery(""), input.current?.focus())}>
              <X />
            </button>
          )}
        </div>
        {!url && (
          <div className="row wrap between">
            <div className="segmented" role="group" aria-label="Filter results">
              {(["all", "movie", "tv"] as const).map((f) => (
                <button key={f} aria-pressed={filter === f} onClick={() => setFilter(f)}>
                  {f === "all" ? "All" : f === "movie" ? "Movies" : "TV"}
                </button>
              ))}
            </div>
            {debounced.length >= 2 && (
              <div className="service-search" aria-label="Search on a service">
                {SERVICES.filter((s) => s.search).map((s) => (
                  <a key={s.id} className="chip" href={searchURL(s, debounced)} target="_blank" rel="noopener noreferrer" title={`Search ${s.name} for “${debounced}”`}>
                    <ServiceBadge service={s.id} size={16} />
                    {s.name}
                  </a>
                ))}
              </div>
            )}
          </div>
        )}
      </div>

      {media && url && (
        <div className="url-card">
          {media.kind === "service" ? <ServiceBadge service={media.service.id} size={44} /> : media.kind === "youtube" ? <ServiceBadge service="youtube" size={44} /> : <Link2 size={32} />}
          <div className="info">
            <b>
              {media.kind === "youtube"
                ? "YouTube video — plays in sync for everyone"
                : media.kind === "video"
                  ? "Video file — plays in sync for everyone"
                  : media.kind === "service"
                    ? `${media.service.name} link — everyone follows one shared clock`
                    : "Web link"}
            </b>
            <span>{url}</span>
          </div>
          <div className="row wrap">
            <button className="btn accent" onClick={() => startPartyWith({ url, service: media.kind === "service" ? media.service.id : media.kind === "youtube" ? "youtube" : undefined })}>
              <PartyPopper />
              Start watch party
            </button>
            <button className="btn" onClick={() => openExternal(url)}>
              <ExternalLink />
              Play
            </button>
          </div>
        </div>
      )}

      {!url && debounced.length < 2 && (
        <>
          {recent.length > 0 && (
            <section className="section" style={{ marginTop: 18 }}>
              <div className="section-head">
                <h2>Recent searches</h2>
                <button onClick={() => recentSearches.set([])}>Clear</button>
              </div>
              <div className="row wrap">
                {recent.map((r) => (
                  <button key={r} className="chip" onClick={() => setQuery(r)}>
                    <Clock />
                    {r}
                  </button>
                ))}
              </div>
            </section>
          )}
          <div style={{ marginTop: 24 }}>
            <Empty icon={<Film />} title="Find something to watch">
              Search TMDB for any movie or series to see where it’s streaming in your country. Paste a YouTube, video or streaming link to play it or start a watch party.
            </Empty>
          </div>
        </>
      )}

      {!url && debounced.length >= 2 && (
        <div style={{ marginTop: 22 }}>
          {results.error ? (
            <Notice tone="error">Search failed: {results.error}</Notice>
          ) : results.loading && !results.data ? (
            <PosterSkeletons grid count={12} />
          ) : filtered.length === 0 ? (
            <Empty icon={<SearchIcon />} title={`No ${filter === "tv" ? "series" : filter === "movie" ? "movies" : "titles"} match “${debounced}”`}>
              Check the spelling, try the original title, or search a service directly above.
            </Empty>
          ) : (
            <div className="poster-grid">
              {filtered.map((t) => (
                <PosterCard key={`${t.mediaType}-${t.id}`} title={t} />
              ))}
            </div>
          )}
        </div>
      )}
    </>
  );
}

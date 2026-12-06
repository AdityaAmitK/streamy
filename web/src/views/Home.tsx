import { useState } from "react";
import { Globe, History as HistoryIcon, ListFilter, Search } from "lucide-react";
import { cleanTitle } from "../components/LibraryCards";
import { openPalette } from "../components/CommandPalette";
import { LiveSportsTray } from "../components/LiveSportsTray";
import { modKey } from "../components/Shell";
import { Notice, PosterCard, PosterSkeletons, ServiceBadge, Shelf, serviceName } from "../components/ui";
import { openExternal } from "../lib/actions";
import { useAsync, useTitle } from "../lib/hooks";
import { COUNTRIES, country, countryName } from "../lib/prefs";
import { Link } from "../lib/router";
import { serviceById, type ServiceId } from "../lib/services";
import { useStore } from "../lib/store";
import { isInProgress, library } from "../lib/sync";
import { discover, type MediaType, type TitleSummary } from "../lib/tmdb";

/** TMDB watch-provider ids for the sources the catalog can filter by. */
const PROVIDERS: { id: ServiceId; tmdb: string }[] = [
  { id: "netflix", tmdb: "8" },
  { id: "sonyliv", tmdb: "237" },
  { id: "primevideo", tmdb: "119" },
  { id: "zee5", tmdb: "232" },
  { id: "jiohotstar", tmdb: "2336|122" },
];
const ALL_PROVIDERS = PROVIDERS.map((p) => p.tmdb).join("|");

async function popular(mediaType: MediaType, region: string, filter: string) {
  const providers = PROVIDERS.find((p) => p.id === filter)?.tmdb ?? ALL_PROVIDERS;
  const titles = await discover(mediaType, region, providers);
  // Outside the services' regions, fall back to what is popular there at all.
  return titles.length || filter ? titles : discover(mediaType, region);
}

export function Home() {
  useTitle("");
  const region = useStore(country);
  const lib = useStore(library);
  const [filter, setFilter] = useState<string>("");
  const films = useAsync(() => popular("movie", region, filter), [region, filter]);
  const series = useAsync(() => popular("tv", region, filter), [region, filter]);
  const inProgress = lib.history.filter(isInProgress).length;
  const upNext = lib.watchlist.filter((item) => !item.watchedAt);

  return (
    <>
      <header className="home-head">
        <h1 className="large-title">Home</h1>
        <Link to="/history" className="capsule" title="Resume titles and see everything you played">
          <HistoryIcon />
          History
          {inProgress > 0 && <span className="n" aria-label={`${inProgress} in progress`}>{inProgress}</span>}
        </Link>
        <button className="capsule search" onClick={openPalette}>
          <Search />
          Films, series, and your library
          <kbd>{modKey}K</kbd>
        </button>
      </header>

      <LiveSportsTray />

      {upNext.length > 0 && (
        <section className="section" aria-labelledby="watchlist-title">
          <div className="section-head">
            <h2 id="watchlist-title">Watchlist</h2>
            {upNext.length > 16 && <span className="detail">{upNext.length} to watch</span>}
            <Link to="/watchlist">See All</Link>
          </div>
          <Shelf>
            {upNext.slice(0, 16).map((item) => {
              const title = cleanTitle(item.title, item.service);
              return (
                <button key={item.id} className="poster" onClick={() => openExternal(item.url)} aria-label={`Play ${title} on ${serviceName(item.service)}`}>
                  <div className="poster-art">
                    {item.artwork ? <img src={item.artwork} alt="" loading="lazy" /> : <div className="fallback">{title}</div>}
                    <div className="corner">
                      <ServiceBadge service={item.service} size={20} />
                    </div>
                  </div>
                  <div className="poster-meta">
                    <b>{title}</b>
                    <span>{serviceName(item.service)}</span>
                  </div>
                </button>
              );
            })}
          </Shelf>
        </section>
      )}

      <section className="section" aria-labelledby="popular-title">
        <div className="section-head">
          <h2 id="popular-title">Popular on Your Services</h2>
          {(films.loading || series.loading) && <span className="spinner" aria-label="Loading" />}
          <Link to="/search">Search All Titles</Link>
        </div>
        <div className="filter-row">
          <ListFilter aria-hidden="true" />
          <div className="chips" role="group" aria-label="Filter by source">
            <button className="chip lg" aria-pressed={filter === ""} onClick={() => setFilter("")}>
              All
            </button>
            {PROVIDERS.map((p) => (
              <button key={p.id} className="chip lg" aria-pressed={filter === p.id} onClick={() => setFilter(filter === p.id ? "" : p.id)}>
                <ServiceBadge service={p.id} size={16} />
                {serviceById(p.id)?.name}
              </button>
            ))}
          </div>
          <label className="region-pick">
            <Globe aria-hidden="true" />
            <select className="select" value={region} onChange={(e) => country.set(e.target.value)} aria-label="Country">
              {COUNTRIES.map((code) => (
                <option key={code} value={code}>
                  {countryName(code)}
                </option>
              ))}
            </select>
          </label>
        </div>

        <Ranked id="films" title="Top 10 Films" state={films} />
        <Ranked id="series" title="Top 10 Series" state={series} />
      </section>

      <footer className="foot">
        <p>Streamy isn’t affiliated with Netflix, Amazon, JioStar, Sony, ZEE, Google or FanCode. You need your own subscription to each service.</p>
        <p>This product uses the TMDB API but is not endorsed or certified by TMDB.</p>
      </footer>
    </>
  );
}

function Ranked({ id, title, state }: { id: string; title: string; state: { data?: TitleSummary[]; error?: string; loading: boolean } }) {
  const [all, setAll] = useState(false);
  const titles = state.data ?? [];
  return (
    <div className="ranked-block" aria-labelledby={`${id}-title`} role="region">
      <div className="section-head">
        <h2 id={`${id}-title`} className="headline">
          {all ? title.replace("Top 10", "Popular") : title}
        </h2>
        {titles.length > 10 && <button onClick={() => setAll(!all)}>{all ? "Show Top 10" : `Browse All ${titles.length}`}</button>}
      </div>
      {state.error ? (
        <Notice tone="error">Couldn’t load this row. {state.error}</Notice>
      ) : !state.data ? (
        <PosterSkeletons />
      ) : titles.length === 0 ? (
        <p className="muted">Nothing is reported for this selection right now.</p>
      ) : all ? (
        <div className="poster-grid fixed" style={{ gridTemplateColumns: "repeat(auto-fill, 132px)" }}>
          {titles.map((t) => (
            <PosterCard key={t.id} title={t} />
          ))}
        </div>
      ) : (
        <Shelf className="ranked">
          {titles.slice(0, 10).map((t, index) => (
            <div key={t.id} className="ranked-item">
              <span className="rank" aria-hidden="true">
                {index + 1}
              </span>
              <PosterCard title={t} />
            </div>
          ))}
        </Shelf>
      )}
    </div>
  );
}

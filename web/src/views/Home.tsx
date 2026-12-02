import { useState } from "react";
import { ArrowRight, Bookmark, Clapperboard, ExternalLink, Info, PartyPopper, Play, Users } from "lucide-react";
import { ContinueCard, cleanTitle } from "../components/LibraryCards";
import { PosterCard, PosterSkeletons, ServiceBadge, Notice, serviceName } from "../components/ui";
import { openExternal, startPartyWith } from "../lib/actions";
import { useAsync, useTitle } from "../lib/hooks";
import { normalizeCode } from "../lib/party";
import { country, countryName } from "../lib/prefs";
import { Link, navigate } from "../lib/router";
import { SERVICES } from "../lib/services";
import { useStore } from "../lib/store";
import { historyProgress, isInProgress, library } from "../lib/sync";
import { discover, image, type TitleSummary } from "../lib/tmdb";

export function Home() {
  useTitle("");
  const region = useStore(country);
  const lib = useStore(library);
  const movies = useAsync(() => discover("movie", region), [region]);
  const series = useAsync(() => discover("tv", region), [region]);
  const continuing = lib.history.filter(isInProgress).slice(0, 12);
  const featured = (movies.data ?? []).find((t) => t.backdrop) ?? (series.data ?? []).find((t) => t.backdrop);

  return (
    <>
      <Hero resume={continuing[0]} featured={featured} />
      <PartyStrip />

      <section className="section" aria-labelledby="services-title">
        <div className="section-head">
          <h2 id="services-title">Your services</h2>
          <span className="muted" style={{ fontSize: "0.82rem" }}>
            Opens in a new tab
          </span>
        </div>
        <div className="service-row">
          {SERVICES.map((service) => (
            <a key={service.id} href={service.home} target="_blank" rel="noopener noreferrer" className="service-tile" style={{ ["--tint" as string]: service.tint }}>
              <ServiceBadge service={service.id} size={52} />
              {service.name}
            </a>
          ))}
        </div>
      </section>

      {continuing.length > 0 && (
        <section className="section" aria-labelledby="continue-title">
          <div className="section-head">
            <h2 id="continue-title">Continue watching</h2>
            <Link to="/history">
              History <ArrowRight />
            </Link>
          </div>
          <div className="shelf wide">
            {continuing.map((item) => (
              <ContinueCard key={`${item.service}:${item.url}`} item={item} />
            ))}
          </div>
        </section>
      )}

      {lib.watchlist.length > 0 && (
        <section className="section" aria-labelledby="watchlist-title">
          <div className="section-head">
            <h2 id="watchlist-title">Your watchlist</h2>
            <Link to="/watchlist">
              See all {lib.watchlist.length} <ArrowRight />
            </Link>
          </div>
          <div className="shelf">
            {lib.watchlist.slice(0, 16).map((item) => {
              const title = cleanTitle(item.title, item.service);
              return (
                <button key={item.id} className="poster" style={{ textAlign: "left" }} onClick={() => openExternal(item.url)} aria-label={`Play ${title} on ${serviceName(item.service)}`}>
                  <div className="poster-art">
                    {item.artwork ? <img src={item.artwork} alt="" loading="lazy" /> : <div className="fallback">{title}</div>}
                    <div className="corner">
                      <ServiceBadge service={item.service} size={24} />
                    </div>
                  </div>
                  <div className="poster-meta">
                    <b>{title}</b>
                    <span>{item.watchedAt ? "Watched" : serviceName(item.service)}</span>
                  </div>
                </button>
              );
            })}
          </div>
        </section>
      )}

      <Shelf id="movies" title={`Popular movies in ${countryName(region)}`} state={movies} />
      <Shelf id="series" title={`Popular series in ${countryName(region)}`} state={series} />

      <footer className="foot">
        <p>Streamy isn’t affiliated with Netflix, Amazon, JioStar, Sony, ZEE, Google or FanCode. You need your own subscription to each service.</p>
        <p>This product uses the TMDB API but is not endorsed or certified by TMDB.</p>
      </footer>
    </>
  );
}

function Shelf({ id, title, state }: { id: string; title: string; state: { data?: TitleSummary[]; error?: string; loading: boolean } }) {
  return (
    <section className="section" aria-labelledby={`${id}-title`}>
      <div className="section-head">
        <h2 id={`${id}-title`}>{title}</h2>
      </div>
      {state.error ? (
        <Notice tone="error">Couldn’t load this row. {state.error}</Notice>
      ) : !state.data ? (
        <PosterSkeletons />
      ) : (
        <div className="shelf">
          {state.data.slice(0, 20).map((t) => (
            <PosterCard key={t.id} title={t} />
          ))}
        </div>
      )}
    </section>
  );
}

function Hero({ resume, featured }: { resume?: ReturnType<typeof library.get>["history"][number]; featured?: TitleSummary }) {
  if (resume) {
    const title = cleanTitle(resume.title, resume.service);
    const progress = historyProgress(resume);
    return (
      <section className="hero" aria-labelledby="hero-title">
        <div className="hero-media">{resume.artwork && <img src={resume.artwork} alt="" />}</div>
        <div className="hero-body">
          <span className="eyebrow">Pick up where you left off</span>
          <h1 id="hero-title">{title}</h1>
          <div className="hero-meta">
            <ServiceBadge service={resume.service} size={20} />
            {serviceName(resume.service)}
            {progress > 0 && <span>{Math.round(progress * 100)}% watched</span>}
          </div>
          {progress > 0 && (
            <div className="progress">
              <i style={{ width: `${progress * 100}%` }} />
            </div>
          )}
          <div className="row wrap">
            <button className="btn primary lg" onClick={() => openExternal(resume.url)}>
              <Play />
              Resume on {serviceName(resume.service)}
            </button>
            <button className="btn lg" onClick={() => startPartyWith({ url: resume.url, title, service: resume.service, poster: resume.artwork, position: resume.position })}>
              <PartyPopper />
              Watch together
            </button>
          </div>
        </div>
      </section>
    );
  }
  if (!featured) {
    return <div className="hero skeleton" aria-hidden="true" />;
  }
  return (
    <section className="hero" aria-labelledby="hero-title">
      <div className="hero-media">
        <img src={image(featured.backdrop, "w1280")} alt="" />
      </div>
      <div className="hero-body">
        <span className="eyebrow">Popular right now</span>
        <h1 id="hero-title">{featured.title}</h1>
        <div className="hero-meta">
          <span>{featured.mediaType === "tv" ? "Series" : "Movie"}</span>
          {featured.year && <span>{featured.year}</span>}
          {featured.rating && <span>★ {featured.rating.toFixed(1)}</span>}
        </div>
        <p>{featured.overview}</p>
        <div className="row wrap">
          <button className="btn primary lg" onClick={() => navigate(`/title/${featured.mediaType}/${featured.id}`)}>
            <Info />
            Where to watch
          </button>
          <Link to="/watchlist" className="btn lg">
            <Bookmark />
            Your watchlist
          </Link>
        </div>
      </div>
    </section>
  );
}

function PartyStrip() {
  const [code, setCode] = useState("");
  const clean = normalizeCode(code);
  return (
    <div className="party-strip">
      <div className="party-card feature">
        <h3>
          <PartyPopper />
          Watch together, anywhere
        </h3>
        <p>Start a party from any YouTube link, video file or streaming title. Everyone stays in sync, with chat and voice, on the web, Mac and iPhone.</p>
        <div className="row wrap">
          <Link to="/party" className="btn accent">
            <Clapperboard />
            Start a party
          </Link>
          <Link to="/search" className="btn ghost">
            <ExternalLink />
            Paste a link
          </Link>
        </div>
      </div>
      <form
        className="party-card"
        onSubmit={(e) => {
          e.preventDefault();
          if (clean) navigate(`/party/${clean}`);
        }}
      >
        <h3>
          <Users />
          Have a code?
        </h3>
        <p>Enter the room code or paste the invite link a friend sent you.</p>
        <div className="join-row">
          <input className="input" value={code} onChange={(e) => setCode(e.target.value)} placeholder="ROOM CODE" aria-label="Room code or invite link" autoComplete="off" spellCheck={false} />
          <button className="btn primary" disabled={!clean}>
            Join
          </button>
        </div>
      </form>
    </div>
  );
}

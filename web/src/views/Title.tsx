import { useMemo, useState } from "react";
import { Bookmark, BookmarkCheck, ExternalLink, Link2, PartyPopper, Play, Sparkles, Star } from "lucide-react";
import { PlayOnButton } from "../components/PlayOn";
import { Empty, Modal, Notice, ServiceBadge } from "../components/ui";
import { openExternal, startPartyWith } from "../lib/actions";
import { useAsync, useTitle } from "../lib/hooks";
import { country, countryName } from "../lib/prefs";
import { useParams } from "../lib/router";
import { SERVICES, searchURL, serviceForMotnId, serviceForProvider, type StreamingService } from "../lib/services";
import { useStore } from "../lib/store";
import { addToWatchlist, library, removeFromWatchlist } from "../lib/sync";
import { exactLinks, image, titleDetail, watchProviders, type MediaType, type MotnOption, type Provider } from "../lib/tmdb";
import { toast } from "../lib/toast";

const KIND_LABEL: Record<Provider["kind"], string> = { flatrate: "Subscription", free: "Free", ads: "Free with ads", rent: "Rent", buy: "Buy" };

interface Destination {
  service: StreamingService;
  url: string;
  exact: boolean;
  label: string;
}

export function Title() {
  const params = useParams();
  const mediaType = (params.mediaType === "tv" ? "tv" : "movie") as MediaType;
  const id = Number(params.id);
  const region = useStore(country);
  const lib = useStore(library);
  const detail = useAsync(() => titleDetail(mediaType, id), [mediaType, id]);
  const providers = useAsync(() => watchProviders(mediaType, id, region), [mediaType, id, region]);
  const [links, setLinks] = useState<{ loading: boolean; options?: MotnOption[]; error?: string }>({ loading: false });
  const [choosing, setChoosing] = useState(false);
  useTitle(detail.data?.title ?? "");

  const title = detail.data;
  const poster = image(title?.poster, "w342");

  // Streamy services this title is on, with the best link for each: exact (Movie of the Night) or the service's search.
  const destinations = useMemo<Destination[]>(() => {
    if (!title) return [];
    const result = new Map<string, Destination>();
    for (const option of links.options ?? []) {
      const service = serviceForMotnId(option.service.id) ?? serviceForProvider(option.service.name);
      if (!service || result.has(service.id)) continue;
      const kind = option.type === "subscription" ? "Subscription" : option.type === "free" ? "Free" : option.type === "addon" ? `Add-on${option.addon ? `: ${option.addon.name}` : ""}` : option.type.charAt(0).toUpperCase() + option.type.slice(1);
      result.set(service.id, { service, url: option.link, exact: true, label: [kind, option.price?.formatted, option.quality?.toUpperCase()].filter(Boolean).join(" · ") });
    }
    for (const provider of providers.data?.providers ?? []) {
      const service = serviceForProvider(provider.name);
      if (!service || result.has(service.id)) continue;
      result.set(service.id, { service, url: searchURL(service, title.title), exact: false, label: KIND_LABEL[provider.kind] });
    }
    return [...result.values()];
  }, [title, links.options, providers.data]);

  const others = (providers.data?.providers ?? []).filter((p) => !serviceForProvider(p.name));
  const best = destinations[0];
  const saved = lib.watchlist.find((item) => (poster && item.artwork === poster) || destinations.some((d) => d.url === item.url));

  const save = (destination: Destination) => {
    if (!title) return;
    const added = addToWatchlist({ title: title.title, service: destination.service.id, url: destination.url, artwork: poster });
    toast(added ? `Saved “${title.title}” to your watchlist.` : "Already in your watchlist.", added ? "success" : "info");
  };

  const toggleWatchlist = () => {
    if (!title) return;
    if (saved) {
      removeFromWatchlist(saved.id);
      toast(`Removed “${title.title}” from your watchlist.`);
    } else if (best) save(best);
    else setChoosing(true);
  };

  const findLinks = async () => {
    setLinks({ loading: true, options: links.options });
    try {
      const options = await exactLinks(mediaType, id, region);
      setLinks({ loading: false, options });
      if (!options.length) toast(`No direct links found in ${countryName(region)}.`);
    } catch (error) {
      setLinks({ loading: false, error: (error as Error).message });
    }
  };

  if (detail.error) {
    return (
      <div className="center-screen">
        <Empty icon={<Sparkles />} title="Couldn’t load this title">
          {detail.error}
        </Empty>
      </div>
    );
  }

  return (
    <>
      <div className="title-hero">
        <div className="backdrop">{title?.backdrop && <img src={image(title.backdrop, "w1280")} alt="" />}</div>
        <div className="title-layout">
          <div className="poster-art">{poster ? <img src={poster} alt="" /> : <div className={title ? "fallback" : "skeleton"} style={{ position: "absolute", inset: 0 }}>{title?.title}</div>}</div>
          <div className="title-info">
            {title ? (
              <>
                <span className="eyebrow">{mediaType === "tv" ? "Series" : "Movie"}</span>
                <h1>{title.title}</h1>
                {title.tagline && <p className="tagline">{title.tagline}</p>}
                <div className="facts">
                  {title.rating && (
                    <span className="star">
                      <Star size={12} fill="currentColor" style={{ verticalAlign: -1 }} /> {title.rating.toFixed(1)}
                    </span>
                  )}
                  {title.year && <span>{title.year}</span>}
                  {title.runtime && <span>{title.runtime >= 60 ? `${Math.floor(title.runtime / 60)}h ${title.runtime % 60}m` : `${title.runtime}m`}{mediaType === "tv" ? " / ep" : ""}</span>}
                  {title.seasons && <span>{title.seasons} season{title.seasons === 1 ? "" : "s"}</span>}
                  {title.genres.length > 0 && <span>{title.genres.slice(0, 3).join(" · ")}</span>}
                </div>
              </>
            ) : (
              <>
                <div className="skeleton" style={{ height: 44, width: "60%" }} />
                <div className="skeleton" style={{ height: 14, width: "40%" }} />
              </>
            )}
          </div>
        </div>
        {title && (
          <div style={{ marginTop: 18, display: "grid", gap: 14 }}>
            {title.overview && <p className="overview">{title.overview}</p>}
            <div className="title-actions">
              {best && (
                <button className="btn primary lg" onClick={() => openExternal(best.url)}>
                  <Play />
                  {best.exact ? "Play" : "Find"} on {best.service.name}
                </button>
              )}
              <button className="btn lg" onClick={toggleWatchlist} aria-pressed={!!saved}>
                {saved ? <BookmarkCheck /> : <Bookmark />}
                {saved ? "In watchlist" : "Add to watchlist"}
              </button>
              <button
                className="btn accent lg"
                onClick={() =>
                  startPartyWith({ url: best?.url ?? "", title: title.title, service: best?.service.id, poster: image(title.backdrop, "w780") ?? poster })
                }
              >
                <PartyPopper />
                Start watch party
              </button>
              {best && <PlayOnButton title={title.title} url={best.url} />}
            </div>
          </div>
        )}
      </div>

      <div className="title-body">
        <section className="panel" aria-labelledby="where-title">
          <div className="panel-title" id="where-title">
            <Play />
            Where to watch in {countryName(region)}
            <span className="right">
              <button className="btn sm" onClick={findLinks} disabled={links.loading} title="Looks up exact links to this title on each service">
                {links.loading ? <span className="spinner" /> : <Link2 />}
                {links.options ? "Refresh direct links" : "Find direct links"}
              </button>
            </span>
          </div>
          {links.error && (
            <div style={{ marginBottom: 12 }}>
              <Notice tone="error">{links.error}</Notice>
            </div>
          )}
          {providers.loading && !providers.data ? (
            <div className="stack">
              {[0, 1, 2].map((i) => (
                <div key={i} className="skeleton" style={{ height: 60 }} />
              ))}
            </div>
          ) : destinations.length === 0 && others.length === 0 ? (
            <p className="muted">Not streaming in {countryName(region)} right now. Change your country in Settings to check elsewhere.</p>
          ) : (
            <div className="provider-list">
              {destinations.map((d) => (
                <div className="provider" key={d.service.id}>
                  <ServiceBadge service={d.service.id} size={38} />
                  <div className="info">
                    <b>{d.service.name}</b>
                    <span>
                      {d.label}
                      {d.exact ? " · direct link" : " · opens search"}
                    </span>
                  </div>
                  <div className="actions">
                    <button className="btn sm icon" title="Save this link to your watchlist" aria-label={`Save ${d.service.name} link`} onClick={() => save(d)}>
                      {lib.watchlist.some((i) => i.url === d.url) ? <BookmarkCheck /> : <Bookmark />}
                    </button>
                    <button className="btn sm icon" title="Watch together" aria-label={`Start a watch party on ${d.service.name}`} onClick={() => title && startPartyWith({ url: d.url, title: title.title, service: d.service.id, poster: image(title.backdrop, "w780") ?? poster })}>
                      <PartyPopper />
                    </button>
                    <button className="btn sm primary" onClick={() => openExternal(d.url)}>
                      Open
                    </button>
                  </div>
                </div>
              ))}
              {others.map((p) => (
                <div className="provider" key={`${p.id}-${p.kind}`}>
                  {p.logo ? <img className="logo" src={p.logo} alt="" /> : <span className="logo" style={{ background: "var(--surface-2)" }} />}
                  <div className="info">
                    <b>{p.name}</b>
                    <span>{KIND_LABEL[p.kind]}</span>
                  </div>
                  {providers.data?.link && (
                    <div className="actions">
                      <a className="btn sm" href={providers.data.link} target="_blank" rel="noopener noreferrer">
                        <ExternalLink />
                        Details
                      </a>
                    </div>
                  )}
                </div>
              ))}
            </div>
          )}
          <p className="muted" style={{ fontSize: "0.74rem", marginTop: 14 }}>
            Availability from TMDB and JustWatch. Direct links from Movie of the Night.
          </p>
        </section>

        <section className="panel" aria-labelledby="party-title">
          <div className="panel-title" id="party-title">
            <PartyPopper />
            Watch it together
          </div>
          <div className="stack">
            <p className="muted">Start a party and share the code. Friends on the web, Mac or iPhone follow one shared clock, with chat and voice built in.</p>
            <p className="muted" style={{ fontSize: "0.86rem" }}>
              Everyone needs their own {best?.service.name ?? "service"} account. Streamy keeps play, pause and position in sync.
            </p>
            {title && (
              <button
                className="btn accent"
                onClick={() => startPartyWith({ url: best?.url ?? "", title: title.title, service: best?.service.id, poster: image(title.backdrop, "w780") ?? poster })}
              >
                <PartyPopper />
                Start watch party
              </button>
            )}
            {title?.languages.length ? <p className="muted" style={{ fontSize: "0.8rem" }}>Audio: {title.languages.slice(0, 4).join(", ")}</p> : null}
          </div>
        </section>
      </div>

      {choosing && title && (
        <Modal title="Where will you watch it?" onClose={() => setChoosing(false)}>
          <p className="muted">It isn’t listed on a Streamy service in {countryName(region)}. Pick one and Streamy saves a search for it.</p>
          <div className="provider-list">
            {SERVICES.filter((s) => s.search).map((s) => (
              <button
                key={s.id}
                className="provider"
                style={{ textAlign: "left" }}
                onClick={() => {
                  save({ service: s, url: searchURL(s, title.title), exact: false, label: "" });
                  setChoosing(false);
                }}
              >
                <ServiceBadge service={s.id} size={34} />
                <span className="info">
                  <b>{s.name}</b>
                </span>
              </button>
            ))}
          </div>
        </Modal>
      )}
    </>
  );
}

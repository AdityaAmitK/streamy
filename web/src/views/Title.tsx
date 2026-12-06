import { useMemo, useState } from "react";
import { Bookmark, BookmarkCheck, ChevronLeft, Sparkles, Star, Users } from "lucide-react";
import { PlayOnButton } from "../components/PlayOn";
import { Empty, Modal, Notice, ServiceBadge } from "../components/ui";
import { openExternal, startPartyWith } from "../lib/actions";
import { session, signIn } from "../lib/auth";
import { useAsync, useTitle } from "../lib/hooks";
import { country, countryName } from "../lib/prefs";
import { navigate, useParams } from "../lib/router";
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
  const user = useStore(session)?.user;
  const detail = useAsync(() => titleDetail(mediaType, id), [mediaType, id]);
  const providers = useAsync(() => watchProviders(mediaType, id, region), [mediaType, id, region]);
  const [links, setLinks] = useState<{ loading: boolean; options?: MotnOption[]; error?: string }>({ loading: false });
  const [choosing, setChoosing] = useState(false);
  const [expanded, setExpanded] = useState(false);
  useTitle(detail.data?.title ?? "");

  const title = detail.data;
  const poster = image(title?.poster, "w342");

  // Streamy services this title is on, with the best link for each: exact (Movie of the Night) or the service's search.
  const destinations = useMemo<Destination[]>(() => {
    if (!title) return [];
    const result = new Map<string, Destination>();
    for (const option of (user ? links.options : undefined) ?? []) {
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
  }, [title, links.options, providers.data, user]);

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
    // Direct links come from Movie of the Night, which needs a Streamy account.
    if (!user) {
      void signIn();
      return;
    }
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

  const runtime = title?.runtime ? (title.runtime >= 60 ? `${Math.floor(title.runtime / 60)}h ${title.runtime % 60}m` : `${title.runtime}m`) : undefined;
  const facts = title
    ? [title.year, mediaType === "tv" ? "Series" : "Film", runtime && `${runtime}${mediaType === "tv" ? " / ep" : ""}`, title.seasons && `${title.seasons} season${title.seasons === 1 ? "" : "s"}`].filter(Boolean)
    : [];
  const party = () => title && startPartyWith({ url: best?.url ?? "", title: title.title, service: best?.service.id, poster: image(title.backdrop, "w780") ?? poster });
  const otherText = others.map((p) => `${p.name} (${KIND_LABEL[p.kind].toLowerCase()})`);

  return (
    <div className="detail">
      <div className="detail-hero">
        <div className="backdrop">{(title?.poster || title?.backdrop) && <img src={image(title.poster ?? title.backdrop, "w342")} alt="" />}</div>
        <button className="back-link" onClick={() => (history.length > 1 ? history.back() : navigate("/"))}>
          <ChevronLeft />
          Back
        </button>
        <div className="detail-top">
          <div className="poster-art">{poster ? <img src={poster} alt="" /> : <div className={title ? "fallback" : "skeleton"} style={{ position: "absolute", inset: 0 }}>{title?.title}</div>}</div>
          <div className="detail-info">
            {title ? (
              <>
                <h1>{title.title}</h1>
                <div className="facts">
                  {facts.map((fact, i) => (
                    <span key={i}>
                      {i > 0 && <span className="sep">· </span>}
                      {fact}
                    </span>
                  ))}
                  {title.rating ? (
                    <span>
                      <span className="sep">· </span>
                      <Star fill="currentColor" /> {title.rating.toFixed(1)}
                    </span>
                  ) : null}
                </div>
                {title.genres.length > 0 && <div className="genres">{title.genres.slice(0, 3).join(", ")}</div>}
                <div className="detail-actions">
                  {best && (
                    <button className="btn primary lg" onClick={() => openExternal(best.url)}>
                      <ServiceBadge service={best.service.id} size={18} />
                      {best.exact ? "Watch on" : "Find on"} {best.service.name}
                    </button>
                  )}
                  <button className="btn lg" onClick={toggleWatchlist} aria-pressed={!!saved}>
                    {saved ? <BookmarkCheck /> : <Bookmark />}
                    {saved ? "Saved" : "Save"}
                  </button>
                  <button className="btn lg" onClick={party}>
                    <Users />
                    Watch Party
                  </button>
                  {best && <PlayOnButton title={title.title} url={best.url} />}
                </div>
                {best && !best.exact && (
                  <p className="detail-caption">
                    Find opens {best.service.name} and searches for this title. {user ? "Get direct links below to open it exactly." : "Sign in below for direct links."}
                  </p>
                )}
              </>
            ) : (
              <>
                <div className="skeleton" style={{ height: 34, width: "60%" }} />
                <div className="skeleton" style={{ height: 14, width: "40%" }} />
                <div className="skeleton" style={{ height: 32, width: 220, marginTop: 10 }} />
              </>
            )}
          </div>
        </div>
      </div>

      <div className="detail-body">
        {title?.overview && (
          <section className="synopsis" aria-label="Synopsis">
            {title.tagline && <p className="tagline">{title.tagline}</p>}
            <p className={`overview ${expanded ? "" : "clamp"}`}>{title.overview}</p>
            {title.overview.length > 320 && (
              <button className="more" onClick={() => setExpanded(!expanded)}>
                {expanded ? "Show Less" : "Show More"}
              </button>
            )}
            {title.languages.length ? <p className="muted" style={{ fontSize: 12 }}>Audio: {title.languages.slice(0, 4).join(", ")}</p> : null}
          </section>
        )}

        <section className="where" aria-labelledby="where-title">
          <div className="section-head">
            <h2 id="where-title">Where to Watch</h2>
            <span className="detail">{countryName(region)}</span>
          </div>
          {links.error && <Notice tone="error">{links.error}</Notice>}
          {providers.loading && !providers.data ? (
            <div className="provider-list">
              {[0, 1].map((i) => (
                <div key={i} className="skeleton" style={{ height: 54, borderRadius: 10 }} />
              ))}
            </div>
          ) : destinations.length === 0 && others.length === 0 ? (
            <p className="muted">No streaming services are listed for {countryName(region)}. Change your country in Settings to check elsewhere.</p>
          ) : (
            <>
              {destinations.length > 0 && (
                <div className="provider-list">
                  {destinations.map((d) => (
                    <div className="provider" key={d.service.id}>
                      <ServiceBadge service={d.service.id} size={36} />
                      <div className="info">
                        <b>{d.service.name}</b>
                        <span>
                          {d.label}
                          {d.exact ? " · Direct link" : ""}
                        </span>
                      </div>
                      <div className="actions">
                        <button className="btn sm icon ghost" title="Save this link to your watchlist" aria-label={`Save ${d.service.name} link`} onClick={() => save(d)}>
                          {lib.watchlist.some((i) => i.url === d.url) ? <BookmarkCheck /> : <Bookmark />}
                        </button>
                        <button className="btn sm icon ghost" title="Start a watch party" aria-label={`Start a watch party on ${d.service.name}`} onClick={() => title && startPartyWith({ url: d.url, title: title.title, service: d.service.id, poster: image(title.backdrop, "w780") ?? poster })}>
                          <Users />
                        </button>
                        <button className="btn sm" onClick={() => openExternal(d.url)}>
                          {d.exact ? "Open" : "Find"}
                        </button>
                      </div>
                    </div>
                  ))}
                </div>
              )}
              {otherText.length > 0 && (
                <p className="also">
                  {destinations.length ? "Also available from " : "Available from "}
                  {otherText.length > 1 ? `${otherText.slice(0, -1).join(", ")} and ${otherText[otherText.length - 1]}` : otherText[0]}.
                </p>
              )}
            </>
          )}
          <div className="links">
            {providers.data?.link && (
              <a href={providers.data.link} target="_blank" rel="noopener noreferrer">
                All Providers…
              </a>
            )}
            <button onClick={findLinks} disabled={links.loading} title={user ? "Looks up exact links to this title on each service" : "Sign in to look up exact links to this title on each service"}>
              {links.loading && <span className="spinner" />}
              {!user ? "Sign in for Direct Links" : links.options ? "Refresh Direct Links" : "Get Direct Links to This Title"}
            </button>
          </div>
          <p className="attribution">Availability from TMDB and JustWatch. Direct links from Movie of the Night.</p>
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
    </div>
  );
}

import { Bookmark, BookmarkCheck, Check, ExternalLink, PartyPopper, Trash2, Undo2 } from "lucide-react";
import { openExternal, startPartyWith } from "../lib/actions";
import { relativeTime } from "../lib/media";
import {
  addToWatchlist,
  findInWatchlist,
  historyDate,
  historyProgress,
  removeFromHistory,
  removeFromWatchlist,
  setWatched,
  type HistoryItem,
  type WatchlistItem,
} from "../lib/sync";
import { toast } from "../lib/toast";
import { PlayOnButton } from "./PlayOn";
import { ServiceBadge, serviceName } from "./ui";

/** Swift keeps whatever the page title was; drop service suffixes for display. */
export function cleanTitle(title: string, service: string): string {
  const name = serviceName(service);
  return title.replace(new RegExp(`\\s*[|\\-–]\\s*(${name}|Netflix|YouTube|Prime Video|JioHotstar|SonyLIV|ZEE5|FanCode)\\s*$`, "i"), "").trim() || name;
}

function remaining(item: HistoryItem) {
  if (item.duration <= 30) return null;
  const minutes = Math.max(1, Math.ceil((item.duration - item.position) / 60));
  return minutes >= 60 ? `${Math.floor(minutes / 60)}h ${minutes % 60}m left` : `${minutes}m left`;
}

export function ContinueCard({ item }: { item: HistoryItem }) {
  const title = cleanTitle(item.title, item.service);
  const progress = historyProgress(item);
  return (
    <div className="wide-card">
      <button className="wide-art" onClick={() => openExternal(item.url)} aria-label={`Resume ${title} on ${serviceName(item.service)}`} style={{ textAlign: "left" }}>
        {item.artwork ? <img src={item.artwork} alt="" loading="lazy" /> : <div className="fallback" style={{ position: "absolute", inset: 0, background: "var(--surface-2)" }} />}
        <span className="shade" />
        <span className="over">
          <ServiceBadge service={item.service} size={24} />
          <b>{title}</b>
        </span>
        {progress > 0 && (
          <span className="progress">
            <i style={{ width: `${progress * 100}%` }} />
          </span>
        )}
      </button>
      <div className="row between">
        <span className="muted" style={{ fontSize: "0.78rem" }}>
          {remaining(item) ?? relativeTime(historyDate(item))}
        </span>
        <div className="actions">
          <button className="btn ghost icon sm" title="Watch together" aria-label="Start a watch party" onClick={() => startPartyWith({ url: item.url, title, service: item.service, poster: item.artwork, position: item.position })}>
            <PartyPopper />
          </button>
          <PlayOnButton title={title} url={item.url} compact />
        </div>
      </div>
    </div>
  );
}

export function WatchlistRow({ item }: { item: WatchlistItem }) {
  const title = cleanTitle(item.title, item.service);
  return (
    <div className="list-row">
      <div className={`thumb ${item.artwork ? "" : "fallback"}`}>
        {item.artwork ? <img src={item.artwork} alt="" loading="lazy" /> : <ServiceBadge service={item.service} size={34} />}
        {item.artwork && <ServiceBadge service={item.service} size={22} />}
      </div>
      <div className="body">
        <b title={title}>{title}</b>
        <span className="sub">
          {serviceName(item.service)} · added {relativeTime(Date.parse(item.dateAdded))}
          {item.watchedAt && (
            <span className="badge ok">
              <Check /> Watched
            </span>
          )}
        </span>
      </div>
      <div className="actions">
        <button className="btn sm primary" onClick={() => openExternal(item.url)}>
          <ExternalLink />
          Play
        </button>
        <button className="btn sm icon" title="Watch together" aria-label="Start a watch party" onClick={() => startPartyWith({ url: item.url, title, service: item.service, poster: item.artwork })}>
          <PartyPopper />
        </button>
        <PlayOnButton title={title} url={item.url} compact />
        <button className="btn sm icon" title={item.watchedAt ? "Mark as not watched" : "Mark as watched"} aria-label={item.watchedAt ? "Mark as not watched" : "Mark as watched"} onClick={() => setWatched(item, !item.watchedAt)}>
          {item.watchedAt ? <Undo2 /> : <Check />}
        </button>
        <button
          className="btn sm icon danger"
          title="Remove"
          aria-label={`Remove ${title} from watchlist`}
          onClick={() => {
            removeFromWatchlist(item.id);
            toast(`Removed “${title}”.`, "info", {
              label: "Undo",
              run: () => addToWatchlist({ title: item.title, service: item.service, url: item.url, artwork: item.artwork }),
            });
          }}
        >
          <Trash2 />
        </button>
      </div>
    </div>
  );
}

export function HistoryRow({ item }: { item: HistoryItem }) {
  const title = cleanTitle(item.title, item.service);
  const progress = historyProgress(item);
  const saved = findInWatchlist(item.url);
  return (
    <div className="list-row">
      <div className={`thumb ${item.artwork ? "" : "fallback"}`}>
        {item.artwork ? <img src={item.artwork} alt="" loading="lazy" /> : <ServiceBadge service={item.service} size={34} />}
        {item.artwork && <ServiceBadge service={item.service} size={22} />}
      </div>
      <div className="body">
        <b title={title}>{title}</b>
        <span className="sub">
          {serviceName(item.service)} · {relativeTime(historyDate(item))}
          {item.completed ? <span className="badge ok">Finished</span> : remaining(item) ? <span>{remaining(item)}</span> : null}
        </span>
        {progress > 0 && !item.completed && (
          <span className="progress">
            <i style={{ width: `${progress * 100}%` }} />
          </span>
        )}
      </div>
      <div className="actions">
        <button className="btn sm primary" onClick={() => openExternal(item.url)}>
          <ExternalLink />
          {progress > 0 && !item.completed ? "Resume" : "Play"}
        </button>
        <button className="btn sm icon" title="Watch together" aria-label="Start a watch party" onClick={() => startPartyWith({ url: item.url, title, service: item.service, poster: item.artwork, position: item.position })}>
          <PartyPopper />
        </button>
        <PlayOnButton title={title} url={item.url} compact />
        <button
          className="btn sm icon"
          title={saved ? "In your watchlist" : "Add to watchlist"}
          aria-label={saved ? "In your watchlist" : "Add to watchlist"}
          disabled={!!saved}
          onClick={() => addToWatchlist({ title, service: item.service, url: item.url, artwork: item.artwork }) && toast(`Saved “${title}”.`, "success")}
        >
          {saved ? <BookmarkCheck /> : <Bookmark />}
        </button>
        <button className="btn sm icon danger" title="Remove from history" aria-label={`Remove ${title} from history`} onClick={() => removeFromHistory(item)}>
          <Trash2 />
        </button>
      </div>
    </div>
  );
}

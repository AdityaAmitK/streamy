import { useState } from "react";
import { Play, RotateCw } from "lucide-react";
import { openExternal } from "../lib/actions";
import { session } from "../lib/auth";
import { useLiveMatches, type LiveMatch } from "../lib/liveSports";
import { favoriteTeams, liveSportsEnabled } from "../lib/prefs";
import { useStore } from "../lib/store";
import { ServiceBadge, Shelf, serviceName } from "./ui";

/** Live and upcoming matches for favorite teams. Renders nothing when signed out, disabled, unconfigured or empty. */
export function LiveSportsTray() {
  const user = useStore(session)?.user;
  const enabled = useStore(liveSportsEnabled);
  const teams = useStore(favoriteTeams);
  if (!user || !enabled || !teams.length) return null;
  return <Tray teams={teams} />;
}

function Tray({ teams }: { teams: string[] }) {
  const { matches, loading, loaded, refresh } = useLiveMatches(teams, true);
  if (!matches.length && (loaded || !loading)) return null;
  const live = matches.filter((m) => m.state === "live").length;

  return (
    <section className="section live-sports" aria-labelledby="live-sports-title">
      <div className="section-head">
        <h2 id="live-sports-title">Live Sports</h2>
        {live > 0 && (
          <span className="live-count" aria-label={`${live} live now`}>
            <span className="live-dot" aria-hidden="true" />
            {live} live
          </span>
        )}
        <button onClick={refresh} disabled={loading} aria-label="Refresh scores" title="Refresh scores">
          <RotateCw className={loading ? "spinning" : undefined} aria-hidden="true" />
          Refresh
        </button>
      </div>
      <Shelf className="live">
        {matches.length ? matches.map((m) => <MatchCard key={m.id} match={m} />) : [0, 1, 2].map((i) => <div key={i} className="match-card skeleton" aria-hidden="true" />)}
      </Shelf>
    </section>
  );
}

function MatchCard({ match }: { match: LiveMatch }) {
  const isLive = match.state === "live";
  const service = serviceName(match.service);
  return (
    <article className={`match-card${isLive ? " is-live" : ""}`} aria-label={`${match.homeTeam} vs ${match.awayTeam}, ${isLive ? "live, " : ""}${match.statusText}`}>
      <header className="match-top">
        {isLive ? (
          <span className="live-pill">
            <span className="live-dot" aria-hidden="true" />
            LIVE
          </span>
        ) : null}
        <span className={`match-status${isLive ? " live" : ""}`}>{isLive && match.statusText === "LIVE" ? "" : match.statusText}</span>
        <span className="match-comp" title={match.competition}>
          {match.competition}
        </span>
      </header>
      <div className="match-teams">
        <TeamRow name={match.homeTeam} short={match.homeShort} logo={match.homeLogo} score={match.homeScore} />
        <TeamRow name={match.awayTeam} short={match.awayShort} logo={match.awayLogo} score={match.awayScore} />
      </div>
      <button className="match-watch" onClick={() => openExternal(match.watchUrl)} aria-label={`Watch on ${service}`}>
        <ServiceBadge service={match.service} size={18} />
        <span>Watch on {service}</span>
        <Play aria-hidden="true" />
      </button>
    </article>
  );
}

function TeamRow({ name, short, logo, score }: { name: string; short: string; logo?: string; score?: string }) {
  const [broken, setBroken] = useState(false);
  return (
    <div className="team-row">
      {logo && !broken ? (
        <img className="team-logo" src={logo} alt="" width={22} height={22} loading="lazy" onError={() => setBroken(true)} />
      ) : (
        <span className="team-logo fallback" aria-hidden="true">
          {short.slice(0, 3)}
        </span>
      )}
      <span className="team-name">{name}</span>
      {score ? <span className="team-score">{score}</span> : null}
    </div>
  );
}

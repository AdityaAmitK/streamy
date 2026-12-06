// Live football for favorite teams. Mirrors `LiveSportsStore` in Sources/Streamy/Models/LiveSports.swift
// (ESPN public scoreboard, same team matching, Indian OTT mapping and ordering).
import { useCallback, useEffect, useRef, useState } from "react";
import type { ServiceId } from "./services";
import { teamById, type FavoriteTeam, type Sport } from "./sports";

export type MatchState = "live" | "upcoming" | "finished";

export interface LiveMatch {
  id: string;
  sport: Sport;
  competition: string;
  competitionSlug: string;
  homeTeam: string;
  homeShort: string;
  homeScore?: string;
  homeLogo?: string;
  awayTeam: string;
  awayShort: string;
  awayScore?: string;
  awayLogo?: string;
  state: MatchState;
  statusText: string;
  startDate?: number;
  matchedTeamIds: string[];
  service: ServiceId;
  watchUrl: string;
}

/** Aliases from `FavoriteTeam.catalog` (Swift); the web catalog keeps only display fields. */
const ALIASES: Record<string, string[]> = {
  arsenal: ["Arsenal FC"],
  chelsea: ["Chelsea FC"],
  liverpool: ["Liverpool FC"],
  "man-city": ["Man City", "Manchester City FC"],
  "man-utd": ["Man United", "Man Utd", "Manchester Utd"],
  tottenham: ["Tottenham", "Spurs"],
  newcastle: ["Newcastle"],
  "real-madrid": ["Real Madrid CF"],
  barcelona: ["FC Barcelona", "Barca"],
  atletico: ["Atletico Madrid", "Atletico de Madrid"],
  bayern: ["FC Bayern Munich", "Bayern München", "FC Bayern München"],
  dortmund: ["Dortmund"],
  leverkusen: ["Leverkusen"],
  psg: ["PSG", "Paris SG"],
  "inter-milan": ["Internazionale", "FC Internazionale Milano", "Inter"],
  "ac-milan": ["Milan"],
  napoli: ["SSC Napoli"],
  "inter-miami": ["Inter Miami CF"],
  "al-nassr": ["Al-Nassr"],
  "mohun-bagan": ["Mohun Bagan", "Mohun Bagan Super Giant"],
  "mumbai-city": ["Mumbai City FC"],
  "bengaluru-fc": ["Bengaluru"],
};

function normalize(value: string): string {
  return value
    .toLowerCase()
    .replaceAll("&", "and")
    .replaceAll("fc ", "")
    .replaceAll(" fc", "")
    .replaceAll("cf ", "")
    .replaceAll(" cf", "")
    .replaceAll("afc ", "")
    .replaceAll(" afc", "")
    .replace(/[^\p{L}\p{N} ]/gu, "")
    .trim();
}

/** Same rule as `FavoriteTeam.matches(teamName:)`: exact, or containment for terms of 5+ characters. */
export function teamMatches(team: FavoriteTeam, teamName: string): boolean {
  const candidate = normalize(teamName);
  if (!candidate) return false;
  const custom = team.id.startsWith("custom:") ? [team.name] : [];
  const terms = [team.name, ...(ALIASES[team.id] ?? []), ...custom].map(normalize).filter(Boolean);
  return terms.some((term) => candidate === term || (term.length >= 5 && (candidate.includes(term) || term.includes(candidate))));
}

/** Maps a competition to the Indian OTT service that carries its broadcast rights (`suggestedService`). */
export function suggestedService(sport: Sport, competition: string, competitionSlug: string): ServiceId {
  const slug = competitionSlug.toLowerCase();
  const comp = competition.toLowerCase();
  const has = (s: string, ...needles: string[]) => needles.some((n) => s.includes(n));

  if (has(slug, "premier-league") || slug.startsWith("eng.1") || has(comp, "premier league")) return "jiohotstar";
  if (has(slug, "uefa", "champions-league", "europa-league", "conference-league") || has(comp, "champions league", "europa league", "conference league")) return "sonyliv";
  if (has(slug, "bundesliga") || slug.startsWith("ger.") || has(comp, "bundesliga")) return "sonyliv";
  if (has(slug, "fa-cup") || slug.startsWith("eng.fa") || has(comp, "fa cup")) return "sonyliv";
  if (has(slug, "laliga", "la-liga", "copa-del-rey") || slug.startsWith("esp.") || has(comp, "la liga", "laliga", "copa del rey")) return "fancode";
  if (has(slug, "carabao", "efl") || slug.startsWith("eng.league_cup") || slug.startsWith("eng.2") || has(comp, "carabao", "efl")) return "fancode";
  if (has(slug, "indian-super-league") || slug.startsWith("ind.") || has(comp, "indian super league", "isl")) return "jiohotstar";
  if (has(slug, "serie-a") || slug.startsWith("ita.") || has(comp, "serie a")) return "fancode";
  if (has(slug, "ligue-1") || slug.startsWith("fra.") || has(comp, "ligue 1")) return "fancode";
  if (has(slug, "nations-league", "euro", "friendly", "friendlies") || has(comp, "nations league", "friendly")) return "sonyliv";
  if (has(slug, "saudi") || has(comp, "saudi")) return "sonyliv";
  if (has(slug, "mls") || has(comp, "mls")) return "fancode";

  if (sport === "cricket") {
    if (has(comp, "ipl", "indian premier", "icc", "world cup", "champions trophy", "wpl")) return "jiohotstar";
    if (has(comp, "ilt20")) return "zee5";
    if (has(comp, "big bash", "bbl", "cpl", "sa20", "super smash", "the hundred")) return "fancode";
    if (has(comp, "england", "australia", "sri lanka", "asia cup")) return "sonyliv";
  }
  return "jiohotstar";
}

export function sportsURL(service: ServiceId): string {
  switch (service) {
    case "jiohotstar":
      return "https://www.hotstar.com/in/sports";
    case "sonyliv":
      return "https://www.sonyliv.com/custompage/sports-2245";
    case "fancode":
      return "https://www.fancode.com";
    case "zee5":
      return "https://www.zee5.com/sports";
    default:
      return "https://www.hotstar.com/in/sports";
  }
}

function competitionFromSlug(slug: string): string | undefined {
  const lower = slug.toLowerCase();
  if (!lower) return undefined;
  const known: [string[], string][] = [
    [["premier-league"], "Premier League"],
    [["laliga", "la-liga"], "La Liga"],
    [["champions-league"], "UEFA Champions League"],
    [["europa-league"], "UEFA Europa League"],
    [["conference-league"], "UEFA Conference League"],
    [["bundesliga"], "Bundesliga"],
    [["serie-a"], "Serie A"],
    [["ligue-1"], "Ligue 1"],
    [["fa-cup"], "FA Cup"],
    [["carabao"], "Carabao Cup"],
    [["indian-super-league"], "ISL"],
    [["friendly", "friendlies"], "International Friendly"],
  ];
  for (const [needles, name] of known) if (needles.some((n) => lower.includes(n))) return name;
  const cleaned = slug.replace(/^\d{4}(-\d{2,4})?-/, "").replaceAll("-", " ").trim();
  return cleaned ? cleaned.replace(/\b\w/g, (c) => c.toUpperCase()) : undefined;
}

/** ESPN's scoreboard JSON is untyped. */
type Json = Record<string, any>;

const timeFormat = new Intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit" });
const sameDay = (a: Date, b: Date) => a.getFullYear() === b.getFullYear() && a.getMonth() === b.getMonth() && a.getDate() === b.getDate();

function parseESPN(root: Json, favorites: FavoriteTeam[], now: number): LiveMatch[] {
  const events: Json[] = Array.isArray(root?.events) ? root.events : [];
  const results: LiveMatch[] = [];
  for (const event of events) {
    const comp: Json | undefined = event?.competitions?.[0];
    const competitors: Json[] = comp?.competitors ?? [];
    if (typeof event?.id !== "string" || competitors.length < 2) continue;
    const home = competitors.find((c) => c.homeAway === "home") ?? competitors[0];
    const away = competitors.find((c) => c.homeAway === "away") ?? competitors[1];
    const homeTeam: Json = home.team ?? {};
    const awayTeam: Json = away.team ?? {};
    const homeName: string = homeTeam.displayName ?? homeTeam.name ?? "Home";
    const awayName: string = awayTeam.displayName ?? awayTeam.name ?? "Away";

    const matched = favorites.filter((t) => teamMatches(t, homeName) || teamMatches(t, awayName));
    if (!matched.length) continue;

    const status: Json = comp?.status ?? event.status ?? {};
    const type: Json = status.type ?? {};
    const raw = String(type.state ?? "pre").toLowerCase();
    const state: MatchState = raw === "in" ? "live" : raw === "post" ? "finished" : "upcoming";

    const parsed = Date.parse(event.date ?? "");
    const startDate = Number.isNaN(parsed) ? undefined : parsed;
    // Keep finished matches only if they ended recently (within 6 hours).
    if (state === "finished" && startDate != null && now - startDate > 6 * 3600_000) continue;

    const shortDetail: string = type.shortDetail ?? "";
    const clock: string = status.displayClock ?? "";
    let statusText: string;
    if (state === "live") statusText = shortDetail || clock || "LIVE";
    else if (state === "finished") statusText = shortDetail || "FT";
    else if (startDate != null) statusText = `${sameDay(new Date(startDate), new Date(now)) ? "Today" : "Tomorrow"} · ${timeFormat.format(startDate)}`;
    else statusText = shortDetail || "Upcoming";

    const league: Json = event.league ?? {};
    const competitionSlug: string = league.slug ?? comp?.league?.slug ?? event.season?.slug ?? "";
    const competition: string = league.name ?? league.abbreviation ?? competitionFromSlug(competitionSlug) ?? "Football";
    const service = suggestedService("football", competition, competitionSlug);

    results.push({
      id: `espn-${event.id}`,
      sport: "football",
      competition,
      competitionSlug,
      homeTeam: homeName,
      homeShort: homeTeam.abbreviation ?? homeName.slice(0, 3).toUpperCase(),
      homeScore: state === "upcoming" ? undefined : home.score,
      homeLogo: homeTeam.logo,
      awayTeam: awayName,
      awayShort: awayTeam.abbreviation ?? awayName.slice(0, 3).toUpperCase(),
      awayScore: state === "upcoming" ? undefined : away.score,
      awayLogo: awayTeam.logo,
      state,
      statusText,
      startDate,
      matchedTeamIds: matched.map((t) => t.id),
      service,
      watchUrl: sportsURL(service),
    });
  }
  return results;
}

const ymd = (d: Date) => `${d.getFullYear()}${String(d.getMonth() + 1).padStart(2, "0")}${String(d.getDate()).padStart(2, "0")}`;
const RANK: Record<MatchState, number> = { live: 0, upcoming: 1, finished: 2 };

/** Football matches today and tomorrow for the given favorite team ids. Throws if every request fails. */
export async function fetchLiveMatches(teamIds: readonly string[], signal?: AbortSignal): Promise<LiveMatch[]> {
  const favorites = teamIds.map(teamById).filter((t): t is FavoriteTeam => t?.sport === "football");
  if (!favorites.length) return [];
  const now = new Date();
  const tomorrow = new Date(now);
  tomorrow.setDate(now.getDate() + 1);
  const settled = await Promise.allSettled(
    [now, tomorrow].map(async (day) => {
      const res = await fetch(`https://site.api.espn.com/apis/site/v2/sports/soccer/all/scoreboard?dates=${ymd(day)}`, { signal });
      if (!res.ok) throw new Error(`ESPN ${res.status}`);
      return parseESPN(await res.json(), favorites, now.getTime());
    }),
  );
  const ok = settled.filter((r): r is PromiseFulfilledResult<LiveMatch[]> => r.status === "fulfilled");
  if (!ok.length) throw new Error("Couldn’t reach ESPN football scores.");
  const byId = new Map<string, LiveMatch>();
  for (const match of ok.flatMap((r) => r.value)) byId.set(match.id, match);
  return [...byId.values()].sort((a, b) => RANK[a.state] - RANK[b.state] || (a.startDate ?? Infinity) - (b.startDate ?? Infinity));
}

/**
 * Polls while `active`: every 60 s when a match is live, otherwise every 5 min.
 * Pauses while the tab is hidden and refreshes on return. Failures keep the last good result.
 */
export function useLiveMatches(teamIds: readonly string[], active: boolean) {
  const [matches, setMatches] = useState<LiveMatch[]>([]);
  const [loading, setLoading] = useState(false);
  const [loaded, setLoaded] = useState(false);
  const key = teamIds.join(",");
  const run = useRef<() => void>(() => {});

  useEffect(() => {
    setMatches([]);
    setLoaded(false);
    if (!active || !key) return;
    let timer: number | undefined;
    let controller: AbortController | undefined;
    let cancelled = false;
    let anyLive = false;

    const schedule = () => {
      window.clearTimeout(timer);
      if (!cancelled && !document.hidden) timer = window.setTimeout(load, anyLive ? 60_000 : 300_000);
    };
    const load = async () => {
      window.clearTimeout(timer);
      controller?.abort();
      controller = new AbortController();
      setLoading(true);
      try {
        const next = await fetchLiveMatches(key.split(","), controller.signal);
        if (cancelled) return;
        anyLive = next.some((m) => m.state === "live");
        setMatches(next);
      } catch {
        // Silent: the tray simply keeps the last result (or stays hidden).
      } finally {
        if (!cancelled) {
          setLoading(false);
          setLoaded(true);
          schedule();
        }
      }
    };
    const onVisibility = () => (document.hidden ? window.clearTimeout(timer) : void load());

    run.current = () => void load();
    document.addEventListener("visibilitychange", onVisibility);
    void load();
    return () => {
      cancelled = true;
      window.clearTimeout(timer);
      controller?.abort();
      document.removeEventListener("visibilitychange", onVisibility);
      run.current = () => {};
    };
  }, [key, active]);

  const refresh = useCallback(() => run.current(), []);
  return { matches, loading, loaded, refresh };
}

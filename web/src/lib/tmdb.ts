import { accessToken, requirePhoneVerification } from "./auth";
import { API_URL, TMDB_IMAGE } from "./config";

export type MediaType = "movie" | "tv";

export interface TitleSummary {
  id: number;
  mediaType: MediaType;
  title: string;
  overview: string;
  poster?: string;
  backdrop?: string;
  year?: string;
  rating?: number;
  popularity?: number;
}

export interface TitleDetail extends TitleSummary {
  genres: string[];
  runtime?: number;
  seasons?: number;
  tagline?: string;
  status?: string;
  languages: string[];
}

export interface Provider {
  id: number;
  name: string;
  logo?: string;
  kind: "flatrate" | "free" | "ads" | "rent" | "buy";
}

export interface ProviderResult {
  link?: string;
  providers: Provider[];
}

export interface MotnOption {
  service: { id: string; name: string };
  type: string;
  link: string;
  quality?: string;
  addon?: { id: string; name: string };
  price?: { formatted: string };
}

export const image = (path: string | null | undefined, size: "w185" | "w342" | "w500" | "w780" | "w1280" | "original" = "w342") =>
  path ? `${TMDB_IMAGE}/${size}${path}` : undefined;

const cache = new Map<string, Promise<unknown>>();

async function tmdb<T>(path: string, params: Record<string, string> = {}): Promise<T> {
  const query = new URLSearchParams(params).toString();
  const url = `${API_URL}/tmdb/3/${path}${query ? `?${query}` : ""}`;
  const hit = cache.get(url);
  if (hit) return hit as Promise<T>;
  const request = fetch(url).then(async (response) => {
    if (!response.ok) throw new Error(response.status === 404 ? "Title not found." : `Catalog request failed (${response.status}).`);
    return (await response.json()) as T;
  });
  cache.set(url, request);
  request.catch(() => cache.delete(url));
  return request;
}

interface RawTitle {
  id: number;
  media_type?: string;
  title?: string;
  name?: string;
  overview?: string;
  poster_path?: string | null;
  backdrop_path?: string | null;
  release_date?: string;
  first_air_date?: string;
  vote_average?: number;
  popularity?: number;
}

function summary(raw: RawTitle, mediaType: MediaType): TitleSummary {
  const date = raw.release_date || raw.first_air_date;
  return {
    id: raw.id,
    mediaType,
    title: raw.title ?? raw.name ?? "Untitled",
    overview: raw.overview ?? "",
    poster: raw.poster_path ?? undefined,
    backdrop: raw.backdrop_path ?? undefined,
    year: date ? date.slice(0, 4) : undefined,
    rating: raw.vote_average || undefined,
    popularity: raw.popularity,
  };
}

/** Popular titles in a country, optionally limited to TMDB watch-provider ids ("8|119"). */
export async function discover(mediaType: MediaType, country: string, providers?: string): Promise<TitleSummary[]> {
  const params: Record<string, string> = {
    sort_by: "popularity.desc",
    include_adult: "false",
    watch_region: country,
    with_watch_monetization_types: "flatrate|free|ads",
    page: "1",
  };
  if (providers) params.with_watch_providers = providers;
  if (mediaType === "movie") params.region = country;
  // Daily news and talk shows dominate series popularity without being series people binge.
  else params.without_genres = "10763,10767";
  const result = await tmdb<{ results: RawTitle[] }>(`discover/${mediaType}`, params);
  return result.results.map((raw) => summary(raw, mediaType));
}

export async function searchMulti(query: string): Promise<TitleSummary[]> {
  const result = await tmdb<{ results: RawTitle[] }>("search/multi", { query, include_adult: "false", page: "1" });
  return result.results
    .filter((raw) => raw.media_type === "movie" || raw.media_type === "tv")
    .map((raw) => summary(raw, raw.media_type as MediaType));
}

export async function titleDetail(mediaType: MediaType, id: number): Promise<TitleDetail> {
  const raw = await tmdb<
    RawTitle & {
      genres?: { name: string }[];
      runtime?: number;
      episode_run_time?: number[];
      number_of_seasons?: number;
      tagline?: string;
      status?: string;
      spoken_languages?: { english_name: string }[];
    }
  >(`${mediaType}/${id}`);
  return {
    ...summary(raw, mediaType),
    genres: raw.genres?.map((g) => g.name) ?? [],
    runtime: raw.runtime || raw.episode_run_time?.[0] || undefined,
    seasons: raw.number_of_seasons,
    tagline: raw.tagline || undefined,
    status: raw.status,
    languages: raw.spoken_languages?.map((l) => l.english_name) ?? [],
  };
}

export async function watchProviders(mediaType: MediaType, id: number, country: string): Promise<ProviderResult> {
  type Raw = { provider_id: number; provider_name: string; logo_path?: string };
  const result = await tmdb<{ results: Record<string, { link?: string } & Partial<Record<Provider["kind"], Raw[]>>> }>(
    `${mediaType}/${id}/watch/providers`,
  );
  const entry = result.results?.[country];
  if (!entry) return { providers: [] };
  const seen = new Set<string>();
  const providers: Provider[] = [];
  for (const kind of ["flatrate", "free", "ads", "rent", "buy"] as const) {
    for (const raw of entry[kind] ?? []) {
      const k = `${raw.provider_id}:${kind === "rent" || kind === "buy" ? "paid" : "plan"}`;
      if (seen.has(k)) continue;
      seen.add(k);
      providers.push({ id: raw.provider_id, name: raw.provider_name, logo: image(raw.logo_path, "w185"), kind });
    }
  }
  return { link: entry.link, providers };
}

/** Exact links from Movie of the Night. Each lookup is paid and requires sign-in, so call only on an explicit action. */
export async function exactLinks(mediaType: MediaType, id: number, country: string): Promise<MotnOption[]> {
  let token = await accessToken();
  if (!token) throw new Error("Sign in to get direct links to this title.");
  const url = `${API_URL}/motn/shows/${encodeURIComponent(`${mediaType}/${id}`)}`;
  let response = await fetch(url, { headers: { Authorization: `Bearer ${token}` } });
  if (response.status === 401) {
    token = await accessToken(true);
    if (!token) throw new Error("Sign in to get direct links to this title.");
    response = await fetch(url, { headers: { Authorization: `Bearer ${token}` } });
  }
  if (response.status === 401) throw new Error("Sign in to get direct links to this title.");
  if (response.status === 403) {
    const body = (await response.json().catch(() => ({}))) as { code?: string; error?: string };
    if (body.code === "phone_verification_required") {
      requirePhoneVerification();
      throw new Error("Verify your phone number to get direct links.");
    }
    throw new Error(body.error ?? "Direct link lookups aren’t available for this account.");
  }
  if (response.status === 404) return [];
  if (response.status === 429) throw new Error("Direct link lookups are used up for this month. Service search still works.");
  if (!response.ok) throw new Error(`Link lookup failed (${response.status}).`);
  const body = (await response.json()) as { streamingOptions?: Record<string, MotnOption[]> };
  return (body.streamingOptions?.[country.toLowerCase()] ?? []).filter((o) => /^https:\/\//.test(o.link));
}

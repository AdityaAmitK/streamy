export type ServiceId = "netflix" | "youtube" | "sonyliv" | "primevideo" | "zee5" | "jiohotstar" | "fancode";

export interface StreamingService {
  id: ServiceId;
  name: string;
  home: string;
  hosts: string[];
  /** Accent used for the service's badge glow. */
  tint: string;
  /** TMDB / Movie of the Night provider names that mean this service. */
  aliases: string[];
  search?: { base: string; key: string };
}

export const SERVICES: StreamingService[] = [
  { id: "netflix", name: "Netflix", home: "https://www.netflix.com/browse", hosts: ["netflix.com"], tint: "#e50914", aliases: ["Netflix", "Netflix basic with Ads", "Netflix Standard with Ads"], search: { base: "https://www.netflix.com/search", key: "q" } },
  { id: "youtube", name: "YouTube", home: "https://www.youtube.com", hosts: ["youtube.com", "youtu.be", "youtube-nocookie.com"], tint: "#ff3131", aliases: ["YouTube", "YouTube Premium", "YouTube Free"], search: { base: "https://www.youtube.com/results", key: "search_query" } },
  { id: "sonyliv", name: "SonyLIV", home: "https://www.sonyliv.com", hosts: ["sonyliv.com"], tint: "#f5a524", aliases: ["SonyLIV", "Sony LIV"], search: { base: "https://www.sonyliv.com/search", key: "query" } },
  { id: "primevideo", name: "Prime Video", home: "https://www.primevideo.com", hosts: ["primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"], tint: "#1fa8ff", aliases: ["Amazon Prime Video", "Prime Video", "Amazon Prime Video with Ads", "Amazon Video"], search: { base: "https://www.primevideo.com/search/ref=atv_nb_sr", key: "phrase" } },
  { id: "zee5", name: "ZEE5", home: "https://www.zee5.com", hosts: ["zee5.com"], tint: "#a855f7", aliases: ["ZEE5", "Zee5"], search: { base: "https://www.zee5.com/search", key: "q" } },
  { id: "jiohotstar", name: "JioHotstar", home: "https://www.hotstar.com/in", hosts: ["hotstar.com", "jiohotstar.com"], tint: "#5b6cff", aliases: ["JioHotstar", "Hotstar", "Disney+ Hotstar", "Jio Hotstar"], search: { base: "https://www.hotstar.com/in/search", key: "q" } },
  { id: "fancode", name: "FanCode", home: "https://www.fancode.com", hosts: ["fancode.com"], tint: "#ff6a2b", aliases: ["FanCode"] },
];

const byId = new Map(SERVICES.map((s) => [s.id, s]));

export function serviceById(id: string | null | undefined): StreamingService | undefined {
  return id ? byId.get(id as ServiceId) : undefined;
}

export function serviceIcon(id: string): string {
  return `/services/${id}.png`;
}

export function serviceForURL(raw: string): StreamingService | undefined {
  let host: string;
  try {
    host = new URL(raw).hostname.toLowerCase();
  } catch {
    return undefined;
  }
  return SERVICES.find((s) => s.hosts.some((h) => host === h || host.endsWith("." + h)));
}

const normalize = (text: string) => text.toLowerCase().replace(/[^a-z0-9]/g, "");

export function serviceForProvider(name: string): StreamingService | undefined {
  const key = normalize(name);
  return SERVICES.find((s) => s.aliases.some((a) => normalize(a) === key));
}

/** The MOTN service ids that map onto Streamy services. */
export function serviceForMotnId(id: string): StreamingService | undefined {
  const map: Record<string, ServiceId> = { netflix: "netflix", prime: "primevideo", hotstar: "jiohotstar", zee5: "zee5", sonyliv: "sonyliv", youtube: "youtube" };
  return serviceById(map[id]) ?? serviceById(id);
}

export function searchURL(service: StreamingService, query: string): string {
  if (!service.search) return service.home;
  const url = new URL(service.search.base);
  url.searchParams.set(service.search.key, query);
  return url.toString();
}

// Source catalog and routing rules, ported from the Swift app so both engines agree on ownership:
// Sources/Streamy/Models/StreamingService.swift, Web/NavigationPolicy.swift, Models/SessionStore.swift.

export interface SourceDefinition {
  /** Stable identity shared with the Swift app (`StreamingService.rawValue`). */
  id: string;
  name: string;
  homeURL: string;
  /** Host suffixes the source owns (`allowedHostSuffixes`). */
  domains: string[];
}

export const BUILT_IN_SOURCES: readonly SourceDefinition[] = [
  { id: 'netflix', name: 'Netflix', homeURL: 'https://www.netflix.com/browse', domains: ['netflix.com'] },
  { id: 'youtube', name: 'YouTube', homeURL: 'https://www.youtube.com', domains: ['youtube.com', 'youtu.be', 'accounts.google.com'] },
  { id: 'sonyliv', name: 'SonyLIV', homeURL: 'https://www.sonyliv.com', domains: ['sonyliv.com'] },
  { id: 'primevideo', name: 'Prime Video', homeURL: 'https://www.primevideo.com', domains: ['primevideo.com', 'amazon.com', 'amazon.in', 'amazon.co.uk'] },
  { id: 'zee5', name: 'ZEE5', homeURL: 'https://www.zee5.com', domains: ['zee5.com'] },
  { id: 'jiohotstar', name: 'JioHotstar', homeURL: 'https://www.hotstar.com/in', domains: ['hotstar.com', 'jiohotstar.com'] },
  { id: 'fancode', name: 'FanCode', homeURL: 'https://www.fancode.com', domains: ['fancode.com'] },
];

const SOURCE_ID = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const DOMAIN = /^(?=.{1,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/;

/** Validates a definition received over the control channel. Returns null when anything is unsafe. */
export function parseSourceDefinition(value: unknown): SourceDefinition | null {
  if (typeof value !== 'object' || value === null) return null;
  const record = value as Record<string, unknown>;
  const { id, name, homeURL, domains } = record;
  if (typeof id !== 'string' || !SOURCE_ID.test(id)) return null;
  if (typeof name !== 'string' || name.length === 0 || name.length > 80) return null;
  if (!Array.isArray(domains) || domains.length === 0 || domains.length > 16) return null;
  const cleaned = domains.map((domain) => (typeof domain === 'string' ? domain.toLowerCase() : ''));
  if (!cleaned.every((domain) => DOMAIN.test(domain))) return null;
  if (typeof homeURL !== 'string') return null;
  const home = safeURL(homeURL);
  if (!home || home.protocol !== 'https:' || !ownsHost(cleaned, home.hostname)) return null;
  return { id, name, homeURL: home.href, domains: cleaned };
}

export function safeURL(value: string): URL | null {
  try {
    return new URL(value);
  } catch {
    return null;
  }
}

export function ownsHost(domains: readonly string[], host: string): boolean {
  const lower = host.toLowerCase();
  return domains.some((domain) => lower === domain || lower.endsWith('.' + domain));
}

export function owns(source: SourceDefinition, url: URL): boolean {
  return (url.protocol === 'https:' || url.protocol === 'http:') && ownsHost(source.domains, url.hostname);
}

export type RouteDecision = { kind: 'stay' } | { kind: 'switch'; source: SourceDefinition } | { kind: 'external' };

/** `NavigationPolicy.decide`: internal schemes stay, owned hosts stay, other sources switch, the rest go out. */
export function decideRoute(url: URL, current: SourceDefinition, sources: readonly SourceDefinition[]): RouteDecision {
  const scheme = url.protocol.replace(/:$/, '').toLowerCase();
  if (scheme !== 'http' && scheme !== 'https') {
    return ['about', 'blob', 'data'].includes(scheme) ? { kind: 'stay' } : { kind: 'external' };
  }
  if (!url.hostname) return { kind: 'external' };
  if (ownsHost(current.domains, url.hostname)) return { kind: 'stay' };
  const other = sources.find((source) => source.id !== current.id && ownsHost(source.domains, url.hostname));
  return other ? { kind: 'switch', source: other } : { kind: 'external' };
}

const SENSITIVE_QUERY = ['code', 'token', 'access_token', 'id_token', 'refresh_token', 'samlresponse', 'password', 'session', 'sessionid', 'authorization'];
const SENSITIVE_FRAGMENT = ['access_token=', 'id_token=', 'refresh_token=', 'token=', 'code=', 'samlresponse='];
const SENSITIVE_PATH = ['login', 'signin', 'sign-in', 'oauth', 'authorize', 'callback', 'logout'];

/** `SessionStore.canSave`: only plain provider pages are persisted; auth callbacks and credential-bearing URLs never are. */
export function canPersist(url: URL, source: SourceDefinition): boolean {
  if (url.protocol !== 'https:' || url.username || url.password || !ownsHost(source.domains, url.hostname)) return false;
  for (const key of url.searchParams.keys()) if (SENSITIVE_QUERY.includes(key.toLowerCase())) return false;
  const fragment = url.hash.toLowerCase();
  if (SENSITIVE_FRAGMENT.some((marker) => fragment.includes(marker))) return false;
  const path = url.pathname.toLowerCase();
  return !SENSITIVE_PATH.some((marker) => path.includes(marker));
}

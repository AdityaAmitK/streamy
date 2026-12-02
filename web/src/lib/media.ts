import { serviceForURL, type StreamingService } from "./services";

export type MediaKind =
  | { kind: "youtube"; videoId: string; start?: number }
  | { kind: "video"; url: string; hls: boolean }
  | { kind: "service"; service: StreamingService; url: string }
  | { kind: "link"; url: string };

export function normalizeURL(input: string): string | null {
  const text = input.trim();
  if (!text) return null;
  const candidate = /^[a-z][a-z0-9+.-]*:\/\//i.test(text) ? text : /^[\w-]+(\.[\w-]+)+(\/|$)/.test(text) ? `https://${text}` : null;
  if (!candidate) return null;
  try {
    const url = new URL(candidate);
    return url.protocol === "https:" || url.protocol === "http:" ? url.toString() : null;
  } catch {
    return null;
  }
}

export function youtubeId(raw: string): string | null {
  try {
    const url = new URL(raw);
    const host = url.hostname.replace(/^www\.|^m\.|^music\./, "");
    if (host === "youtu.be") return url.pathname.slice(1).split("/")[0] || null;
    if (host === "youtube.com" || host === "youtube-nocookie.com") {
      if (url.pathname === "/watch") return url.searchParams.get("v");
      const match = url.pathname.match(/^\/(embed|shorts|live|v)\/([\w-]{6,})/);
      if (match) return match[2];
    }
  } catch {
    /* not a URL */
  }
  return null;
}

export function detectMedia(raw: string): MediaKind {
  const id = youtubeId(raw);
  if (id) {
    let start: number | undefined;
    try {
      const t = new URL(raw).searchParams.get("t");
      if (t) start = parseInt(t, 10) || undefined;
    } catch {
      /* ignore */
    }
    return { kind: "youtube", videoId: id, start };
  }
  let path = "";
  try {
    path = new URL(raw).pathname.toLowerCase();
  } catch {
    /* ignore */
  }
  if (/\.(mp4|m4v|webm|mov|ogv|ogg)$/.test(path)) return { kind: "video", url: raw, hls: false };
  if (/\.m3u8$/.test(path)) return { kind: "video", url: raw, hls: true };
  const service = serviceForURL(raw);
  if (service) return { kind: "service", service, url: raw };
  return { kind: "link", url: raw };
}

export function formatClock(totalSeconds: number): string {
  const s = Math.max(0, Math.floor(totalSeconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  const mm = String(m).padStart(h ? 2 : 1, "0");
  return h ? `${h}:${mm}:${String(sec).padStart(2, "0")}` : `${mm}:${String(sec).padStart(2, "0")}`;
}

/** Parses "1:02:03", "62:03", "90" or "1h2m3s" into seconds. */
export function parseClock(text: string): number | null {
  const value = text.trim().toLowerCase();
  if (!value) return null;
  const units = value.match(/^(?:(\d+)h)?\s*(?:(\d+)m)?\s*(?:(\d+)s)?$/);
  if (units && (units[1] || units[2] || units[3])) return (+(units[1] ?? 0)) * 3600 + (+(units[2] ?? 0)) * 60 + +(units[3] ?? 0);
  const parts = value.split(":").map((p) => Number(p));
  if (parts.some((p) => Number.isNaN(p) || p < 0) || parts.length > 3) return null;
  return parts.reduce((total, part) => total * 60 + part, 0);
}

export function relativeTime(ms: number): string {
  const diff = Date.now() - ms;
  const minute = 60_000, hour = 60 * minute, day = 24 * hour;
  if (diff < minute) return "just now";
  if (diff < hour) return `${Math.floor(diff / minute)}m ago`;
  if (diff < day) return `${Math.floor(diff / hour)}h ago`;
  if (diff < 7 * day) return `${Math.floor(diff / day)}d ago`;
  return new Date(ms).toLocaleDateString(undefined, { day: "numeric", month: "short" });
}

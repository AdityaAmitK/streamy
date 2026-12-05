import { API_URL } from "./config";

export type TrackEventName = "pageview" | "download_mac" | "download_windows";

export function trackEvent(event: TrackEventName, path?: string) {
  try {
    const body = JSON.stringify(path ? { event, path } : { event });
    void fetch(`${API_URL}/v1/track`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body,
      keepalive: true,
    }).catch(() => {});
  } catch {
    // Never interrupt navigation or downloads.
  }
}

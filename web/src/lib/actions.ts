import { navigate } from "./router";

/** Opens a streaming link in a new tab (the service's own site handles playback and DRM). */
export function openExternal(url: string) {
  window.open(url, "_blank", "noopener,noreferrer");
}

export interface PartySeed {
  title?: string;
  url: string;
  service?: string;
  poster?: string;
  position?: number;
}

/** Goes to the party lobby with the create form filled in. */
export function startPartyWith(seed: PartySeed) {
  const params = new URLSearchParams();
  if (seed.url) params.set("url", seed.url);
  if (seed.title) params.set("title", seed.title);
  if (seed.service) params.set("service", seed.service);
  if (seed.poster) params.set("poster", seed.poster);
  if (seed.position) params.set("t", String(Math.floor(seed.position)));
  navigate(`/party?${params}`);
}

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

/** Opens the Watch Party app download prompt. */
export function startPartyWith(_seed?: PartySeed) {
  navigate("/party");
}

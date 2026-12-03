export const SITE_URL = "https://streamy.adityakinjawadekar.com";
/** Streamy's Go backend: auth config, RPC, the live WebSocket and the catalog relays. */
export const API_URL = "https://streamy-api.adityakinjawadekar.com";
export const WS_URL = API_URL.replace(/^http/, "ws") + "/v1/ws";
export const TMDB_IMAGE = "https://image.tmdb.org/t/p";

export const isLocalhost = typeof location !== "undefined" && /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);

/** Origin used for links people share (invites). Local dev still shares the public address. */
export const shareOrigin = isLocalhost ? location.origin : SITE_URL;

export const DEFAULT_ICE_SERVERS: RTCIceServer[] = [
  { urls: ["stun:stun.l.google.com:19302", "stun:stun1.l.google.com:19302"] },
  { urls: "stun:stun.cloudflare.com:3478" },
];

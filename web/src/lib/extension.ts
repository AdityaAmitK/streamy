import { Store } from "./store";
import type { LocalEvent, PlayerAdapter } from "./party";

export const EXTENSION_DOWNLOAD_URL = "/streamy-extension.zip";
export const LATEST_EXTENSION_VERSION = "1.1.0";

function compareVersions(a: string, b: string): number {
  const pa = a.split(".").map((n) => Number.parseInt(n, 10) || 0);
  const pb = b.split(".").map((n) => Number.parseInt(n, 10) || 0);
  const len = Math.max(pa.length, pb.length);
  for (let i = 0; i < len; i++) {
    const diff = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (diff !== 0) return diff;
  }
  return 0;
}

export function isExtensionOutdated(installed: string | null): boolean {
  if (!installed) return false;
  return compareVersions(installed, LATEST_EXTENSION_VERSION) < 0;
}

export const extensionVersion = new Store<string | null>(
  typeof document !== "undefined" ? document.documentElement.dataset.streamyExtension ?? null : null,
);

let listenersInstalled = false;

function ensureGlobalListener() {
  if (listenersInstalled || typeof window === "undefined") return;
  listenersInstalled = true;
  window.addEventListener("message", (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.source !== "streamy-extension") return;
    if ((data.type === "READY" || data.type === "PONG") && typeof data.version === "string") {
      extensionVersion.set(data.version);
    }
  });
}

export function pingExtension(): Promise<boolean> {
  ensureGlobalListener();
  if (typeof window === "undefined") return Promise.resolve(false);
  const existing = document.documentElement.dataset.streamyExtension;
  if (existing) {
    extensionVersion.set(existing);
    return Promise.resolve(true);
  }
  return new Promise((resolve) => {
    let settled = false;
    const onMsg = (event: MessageEvent) => {
      if (event.source !== window) return;
      const data = event.data;
      if (data?.source === "streamy-extension" && (data.type === "PONG" || data.type === "READY")) {
        settled = true;
        window.removeEventListener("message", onMsg);
        if (typeof data.version === "string") extensionVersion.set(data.version);
        resolve(true);
      }
    };
    window.addEventListener("message", onMsg);
    window.postMessage({ source: "streamy-web", type: "PING" }, "*");
    setTimeout(() => {
      if (settled) return;
      window.removeEventListener("message", onMsg);
      const found = document.documentElement.dataset.streamyExtension ?? null;
      if (found) extensionVersion.set(found);
      resolve(!!found);
    }, 450);
  });
}

if (typeof window !== "undefined") {
  ensureGlobalListener();
  void pingExtension();
}

interface RemotePlayerState {
  hasVideo: boolean;
  currentTime: number;
  duration: number;
  paused: boolean;
  playbackRate: number;
  buffering: boolean;
  updatedAt: number;
}

export interface ExtensionBridgeStatus {
  attached: boolean;
  hasVideo: boolean;
}

export interface PartyOverlayMessage {
  id: string;
  sender: string;
  body: string;
  kind: string;
  createdAt: number;
}

export interface PartyOverlayState {
  code: string;
  title: string;
  isPlaying: boolean;
  canControl: boolean;
  memberCount: number;
  voiceCount: number;
  voice: {
    joined: boolean;
    joining: boolean;
    muted: boolean;
    deafened: boolean;
  };
  messages: PartyOverlayMessage[];
}

export type OverlayAction =
  | { action: "toggle_play" }
  | { action: "seek_rel"; delta: number }
  | { action: "send_chat"; body: string }
  | { action: "send_reaction"; emoji: string }
  | { action: "voice_join" }
  | { action: "voice_leave" }
  | { action: "voice_mute"; muted: boolean }
  | { action: "voice_deafen"; deafened: boolean };

/**
 * Bridges a Watch Party room on streamy.adityakinjawadekar.com with an OTT tab
 * controlled by the Streamy Watch Party Sync MV3 extension.
 */
export class ExtensionBridge {
  readonly status = new Store<ExtensionBridgeStatus>({ attached: false, hasVideo: false });
  private state: RemotePlayerState = {
    hasVideo: false,
    currentTime: 0,
    duration: 0,
    paused: true,
    playbackRate: 1,
    buffering: false,
    updatedAt: 0,
  };
  private code: string;
  private mediaUrl: string;
  private onLocal: (event: LocalEvent) => void;
  private onAdapterChange: (adapter: PlayerAdapter | null) => void;
  private onOverlayAction?: (action: OverlayAction) => void;
  private lastOverlayState: PartyOverlayState | null = null;
  private adapterAttached = false;
  private handleMessage: (event: MessageEvent) => void;

  readonly adapter: PlayerAdapter = {
    currentTime: () => {
      if (!this.state.hasVideo) return 0;
      if (this.state.paused || !this.state.updatedAt) return this.state.currentTime;
      const elapsed = Math.max(0, (Date.now() - this.state.updatedAt) / 1000);
      return this.state.currentTime + elapsed * this.state.playbackRate;
    },
    duration: () => this.state.duration,
    paused: () => this.state.paused,
    rate: () => this.state.playbackRate,
    buffering: () => this.state.buffering,
    play: async () => {
      this.state.paused = false;
      this.state.updatedAt = Date.now();
      this.post({ type: "SYNC_COMMAND", action: "play" });
    },
    pause: () => {
      this.state.currentTime = this.adapter.currentTime();
      this.state.paused = true;
      this.state.updatedAt = Date.now();
      this.post({ type: "SYNC_COMMAND", action: "pause" });
    },
    seek: (seconds: number) => {
      this.state.currentTime = Math.max(0, seconds);
      this.state.updatedAt = Date.now();
      this.post({ type: "SYNC_COMMAND", action: "seek", value: this.state.currentTime });
    },
    setRate: (rate: number) => {
      this.state.playbackRate = rate;
      this.post({ type: "SYNC_COMMAND", action: "rate", value: rate });
    },
  };

  constructor(
    code: string,
    mediaUrl: string,
    onLocal: (event: LocalEvent) => void,
    onAdapterChange: (adapter: PlayerAdapter | null) => void,
    onOverlayAction?: (action: OverlayAction) => void,
  ) {
    this.code = code;
    this.mediaUrl = mediaUrl;
    this.onLocal = onLocal;
    this.onAdapterChange = onAdapterChange;
    this.onOverlayAction = onOverlayAction;

    this.handleMessage = (event: MessageEvent) => {
      if (event.source !== window) return;
      const data = event.data;
      if (!data || data.source !== "streamy-extension") return;

      if (data.type === "TAB_ATTACHED") {
        this.status.set({ ...this.status.get(), attached: true });
        if (this.lastOverlayState) this.sendOverlayState(this.lastOverlayState);
        return;
      }
      if (data.type === "OVERLAY_ACTION" && data.payload && this.onOverlayAction) {
        this.onOverlayAction(data.payload as OverlayAction);
        return;
      }
      if (data.type === "TAB_DETACHED") {
        this.state.hasVideo = false;
        this.status.set({ attached: false, hasVideo: false });
        if (this.adapterAttached) {
          this.adapterAttached = false;
          this.onAdapterChange(null);
        }
        return;
      }
      if (data.type === "PLAYER_STATE" || data.type === "MEDIA_EVENT") {
        const hasVideo = !!data.hasVideo;
        this.state = {
          hasVideo,
          currentTime: Number.isFinite(data.currentTime) ? Number(data.currentTime) : 0,
          duration: Number.isFinite(data.duration) ? Number(data.duration) : 0,
          paused: data.paused !== false,
          playbackRate: Number.isFinite(data.playbackRate) && Number(data.playbackRate) > 0 ? Number(data.playbackRate) : 1,
          buffering: !!data.buffering,
          updatedAt: Date.now(),
        };
        this.status.set({ attached: true, hasVideo });
        if (hasVideo && !this.adapterAttached) {
          this.adapterAttached = true;
          this.onAdapterChange(this.adapter);
        } else if (!hasVideo && this.adapterAttached) {
          this.adapterAttached = false;
          this.onAdapterChange(null);
        }
        if (data.type === "MEDIA_EVENT" && hasVideo && (data.event === "play" || data.event === "pause" || data.event === "seek" || data.event === "rate")) {
          this.onLocal(data.event);
        }
      }
    };

    window.addEventListener("message", this.handleMessage);
    this.register();
  }

  private post(payload: Record<string, unknown>) {
    window.postMessage({ source: "streamy-web", ...payload }, "*");
  }

  register() {
    this.post({ type: "PARTY_REGISTER", code: this.code, mediaUrl: this.mediaUrl });
  }

  updateMedia(mediaUrl: string) {
    if (this.mediaUrl === mediaUrl) return;
    this.mediaUrl = mediaUrl;
    this.register();
  }

  openMedia(url?: string) {
    this.post({ type: "OPEN_MEDIA", code: this.code, url: url || this.mediaUrl });
  }

  sendOverlayState(state: PartyOverlayState) {
    this.lastOverlayState = state;
    this.post({ type: "PARTY_UI_STATE", code: this.code, state });
  }

  destroy() {
    window.removeEventListener("message", this.handleMessage);
    if (this.adapterAttached) {
      this.adapterAttached = false;
      this.onAdapterChange(null);
    }
    this.post({ type: "LEAVE_PARTY", code: this.code });
  }
}

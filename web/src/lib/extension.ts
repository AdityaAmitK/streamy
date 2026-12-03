import { Store } from "./store";
import type { LocalEvent, PlayerAdapter } from "./party";
import { SERVICES } from "./services";

export const EXTENSION_DOWNLOAD_URL = "/streamy-extension.zip";
export const LATEST_EXTENSION_VERSION = "1.4.0";

const normalizeName = (text: string) => text.toLowerCase().replace(/[^a-z0-9]/g, "");
const SERVICE_NAMES = new Set(SERVICES.flatMap((s) => [s.name, ...s.aliases]).map(normalizeName));
const TITLE_SUFFIX = /\s*[-|–—:·]\s*([^-|–—:·]+)$/;

/**
 * A tab's document title without the streaming service's suffix ("Dark - Netflix", "Watch Dark | Prime Video"), or
 * undefined when nothing but a service name is left, so a room is never renamed "Netflix".
 */
function cleanTabTitle(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  let title = raw.trim();
  for (let match = TITLE_SUFFIX.exec(title); match && SERVICE_NAMES.has(normalizeName(match[1])); match = TITLE_SUFFIX.exec(title)) {
    title = title.slice(0, match.index).trim();
  }
  title = title.replace(/^watch\s+/i, "").trim();
  const key = normalizeName(title);
  return key && !SERVICE_NAMES.has(key) ? title : undefined;
}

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

/**
 * The bridge is the native Windows app's preload (it answers with `native: true`), not the Chrome extension. Its
 * version tracks the desktop app, so the Chrome extension update prompt must never show for it.
 */
export const extensionNative = new Store<boolean>(false);

function noteBridge(data: { version?: unknown; native?: unknown }) {
  if (typeof data.version !== "string") return;
  extensionNative.set(data.native === true);
  extensionVersion.set(data.version);
}

let listenersInstalled = false;

function ensureGlobalListener() {
  if (listenersInstalled || typeof window === "undefined") return;
  listenersInstalled = true;
  window.addEventListener("message", (event) => {
    if (event.source !== window) return;
    const data = event.data;
    if (!data || data.source !== "streamy-extension") return;
    if (data.type === "READY" || data.type === "PONG") noteBridge(data);
  });
}

const HANDSHAKE_TIMEOUT_MS = 800;
let handshake: Promise<boolean> | null = null;

/**
 * Asks the extension's bridge for its version with a fresh PING → PONG handshake. The `data-streamy-extension` marker
 * on the page is never trusted on its own: it outlives an extension that was removed, updated or reloaded. No answer
 * means no working extension.
 */
export function checkExtension(): Promise<boolean> {
  ensureGlobalListener();
  if (typeof window === "undefined") return Promise.resolve(false);
  if (handshake) return handshake;
  handshake = new Promise<boolean>((resolve) => {
    const finish = (ok: boolean) => {
      window.removeEventListener("message", onMsg);
      clearTimeout(timer);
      handshake = null;
      resolve(ok);
    };
    const onMsg = (event: MessageEvent) => {
      if (event.source !== window) return;
      const data = event.data;
      if (data?.source === "streamy-extension" && data.type === "PONG") {
        noteBridge(data);
        finish(true);
      }
    };
    const timer = setTimeout(() => {
      extensionNative.set(false);
      extensionVersion.set(null);
      finish(false);
    }, HANDSHAKE_TIMEOUT_MS);
    window.addEventListener("message", onMsg);
    window.postMessage({ source: "streamy-web", type: "PING" }, "*");
  });
  return handshake;
}

if (typeof window !== "undefined") {
  ensureGlobalListener();
  void checkExtension();
}

interface RemotePlayerState {
  hasVideo: boolean;
  currentTime: number;
  duration: number;
  paused: boolean;
  playbackRate: number;
  buffering: boolean;
  adPlaying: boolean;
  updatedAt: number;
}

/** How long a `play` command waits for the extension's SYNC_RESULT before assuming it worked (older extensions never answer). */
const PLAY_RESULT_TIMEOUT_MS = 2500;

/** A play() the page refused (autoplay policy), reported back by the extension. */
class ExtensionPlayError extends Error {
  constructor(readonly name: string, message: string) {
    super(message);
  }
}

export interface ExtensionBridgeStatus {
  attached: boolean;
  hasVideo: boolean;
  /** Why the media tab was let go, e.g. another party tab took over the extension. */
  detachedReason?: string;
  /**
   * The streaming tab is on a different title or episode than the party: the extension blocks sync until it matches.
   * `actualUrl` is what the tab is on now (when the extension knows it).
   */
  mismatch?: {
    expectedUrl: string;
    actualUrl?: string;
    actualTitle?: string;
    /**
     * The tab moved on from the room's playback page to another right after reaching its end (the next episode
     * played): the host may follow it. A jump made mid-episode is never `advanced`.
     */
    advanced?: boolean;
    /** Where the off-title tab is playing (from its own report), when the extension knows it. */
    currentTime?: number;
    paused?: boolean;
    /** When this notice arrived (ms since epoch), to extrapolate `currentTime` while playing. */
    receivedAt: number;
  };
  /**
   * The party switched titles but the extension didn't switch with it (`not_owner`: another party tab controls it;
   * otherwise an outdated or unreachable extension). The player stays detached so the previous title never takes the
   * new title's playback, until "Open party title" or "Control it here" succeeds.
   */
  mediaUpdateFailed?: string;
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
    adPlaying: false,
    updatedAt: 0,
  };
  /** Runs on every PLAYER_STATE (about every 500ms): a sync tick that background-tab timer throttling can't delay. */
  onPlayerState?: () => void;
  private pendingPlays = new Map<string, { resolve: () => void; reject: (error: Error) => void; timer: ReturnType<typeof setTimeout> }>();
  private commandSeq = 0;
  /**
   * Seeks awaiting their SYNC_RESULT, by commandId: where the player was before, and `state.updatedAt` right after the
   * seek was sent. A failed seek only rolls back when no newer state (PLAYER_STATE, another seek…) arrived since.
   */
  private pendingSeeks = new Map<string, { currentTime: number; at: number; stateUpdatedAt: number; sentAt: number }>();
  private code: string;
  private mediaUrl: string;
  private onLocal: (event: LocalEvent) => void;
  private onAdapterChange: (adapter: PlayerAdapter | null) => void;
  private onOverlayAction?: (action: OverlayAction) => void;
  private lastOverlayState: PartyOverlayState | null = null;
  private adapterAttached = false;
  /**
   * Set from updateMedia() until the extension confirms the new title (PARTY_UPDATE_MEDIA, or a later PARTY_REGISTER /
   * OPEN_MEDIA, answering ok). Until then player reports may come from the previous title, so they never re-attach the
   * adapter (and get the new title's state applied to them). A failed or unanswered update keeps it set.
   */
  private pendingMediaUpdate = false;
  /** The latest PARTY_UPDATE_MEDIA / PARTY_REGISTER / OPEN_MEDIA request: only its answer settles the title. */
  private mediaRequestId: string | null = null;
  private mediaUpdateTimer: ReturnType<typeof setTimeout> | null = null;
  /** The room's title as the extension keys it (from its last ok answer): reports tagged with another key are dropped. */
  private expectedMediaKey: string | null = null;
  private mediaUpdateFailed: string | undefined;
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
    adPlaying: () => this.state.adPlaying,
    play: () => {
      this.state.paused = false;
      this.state.updatedAt = Date.now();
      const commandId = `c${Date.now().toString(36)}${++this.commandSeq}`;
      return new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          this.pendingPlays.delete(commandId);
          resolve();
        }, PLAY_RESULT_TIMEOUT_MS);
        this.pendingPlays.set(commandId, { resolve, reject, timer });
        this.post({ type: "SYNC_COMMAND", action: "play", commandId, mediaKey: this.expectedMediaKey });
      });
    },
    pause: () => {
      this.state.currentTime = this.adapter.currentTime();
      this.state.paused = true;
      this.state.updatedAt = Date.now();
      this.post({ type: "SYNC_COMMAND", action: "pause", mediaKey: this.expectedMediaKey });
    },
    seek: (seconds: number) => {
      const before = { currentTime: this.adapter.currentTime(), at: this.state.updatedAt };
      this.state.currentTime = Math.max(0, seconds);
      this.state.updatedAt = Date.now();
      const commandId = `c${Date.now().toString(36)}${++this.commandSeq}`;
      this.prunePendingSeeks();
      this.pendingSeeks.set(commandId, { ...before, stateUpdatedAt: this.state.updatedAt, sentAt: Date.now() });
      this.post({ type: "SYNC_COMMAND", action: "seek", value: this.state.currentTime, commandId, mediaKey: this.expectedMediaKey });
    },
    setRate: (rate: number) => {
      this.state.playbackRate = rate;
      this.post({ type: "SYNC_COMMAND", action: "rate", value: rate, mediaKey: this.expectedMediaKey });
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
        this.status.set({ ...this.status.get(), attached: true, detachedReason: undefined, mediaUpdateFailed: this.mediaUpdateFailed });
        if (this.lastOverlayState) this.sendOverlayState(this.lastOverlayState);
        return;
      }
      if (data.type === "OVERLAY_ACTION" && data.payload && this.onOverlayAction) {
        this.onOverlayAction(data.payload as OverlayAction);
        return;
      }
      if (data.type === "OPEN_MEDIA") {
        // The extension pointed the tab at the party's title: any mismatch notice is stale.
        this.clearMismatch();
        return;
      }
      if (data.type === "MEDIA_MISMATCH") {
        // The extension blocks commands and events until the tab is back on the party's title: stop driving it.
        this.state.hasVideo = false;
        this.pendingSeeks.clear();
        this.status.set({
          attached: this.status.get().attached,
          hasVideo: false,
          mismatch: {
            expectedUrl: typeof data.expectedUrl === "string" && data.expectedUrl ? data.expectedUrl : this.mediaUrl,
            actualUrl: typeof data.actualUrl === "string" && data.actualUrl ? data.actualUrl : undefined,
            actualTitle: cleanTabTitle(data.actualTitle),
            advanced: data.advanced === true,
            currentTime: Number.isFinite(data.currentTime) ? Math.max(0, Number(data.currentTime)) : undefined,
            paused: typeof data.paused === "boolean" ? data.paused : undefined,
            receivedAt: Date.now(),
          },
          mediaUpdateFailed: this.mediaUpdateFailed,
        });
        if (this.adapterAttached) {
          this.adapterAttached = false;
          this.onAdapterChange(null);
        }
        return;
      }
      if (data.type === "TAB_DETACHED" || data.type === "PARTY_REPLACED") {
        this.state.hasVideo = false;
        this.pendingSeeks.clear();
        this.status.set({
          attached: false,
          hasVideo: false,
          detachedReason: data.type === "PARTY_REPLACED" ? "Controlled in another tab" : undefined,
          mediaUpdateFailed: this.mediaUpdateFailed,
        });
        if (this.adapterAttached) {
          this.adapterAttached = false;
          this.onAdapterChange(null);
        }
        return;
      }
      if (data.type === "RESPONSE") {
        if (this.mediaRequestId && data.requestId === this.mediaRequestId) this.settleMediaRequest(data.response ?? data);
        return;
      }
      if (data.type === "SYNC_RESULT") {
        if (data.action === "seek") this.settleSeek(data);
        else this.settlePlay(data);
        return;
      }
      if (data.type === "PLAYER_STATE" || data.type === "MEDIA_EVENT") {
        // Until the extension confirmed the room's title, a report may still be the previous title's.
        if (this.pendingMediaUpdate) return;
        // Once confirmed, only reports tagged with the confirmed title count: untagged ones may be the old title's.
        if (this.expectedMediaKey && data.mediaKey !== this.expectedMediaKey) return;
        const hasVideo = !!data.hasVideo;
        this.state = {
          hasVideo,
          currentTime: Number.isFinite(data.currentTime) ? Number(data.currentTime) : 0,
          duration: Number.isFinite(data.duration) ? Number(data.duration) : 0,
          paused: data.paused !== false,
          playbackRate: Number.isFinite(data.playbackRate) && Number(data.playbackRate) > 0 ? Number(data.playbackRate) : 1,
          buffering: !!data.buffering,
          adPlaying: !!(data.adPlaying ?? data.ad),
          updatedAt: Date.now(),
        };
        // A PLAYER_STATE only arrives while the tab is on the party's title, so any mismatch notice is over.
        this.status.set({ attached: true, hasVideo, mediaUpdateFailed: this.mediaUpdateFailed });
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
        if (data.type === "PLAYER_STATE" && hasVideo) this.onPlayerState?.();
      }
    };

    window.addEventListener("message", this.handleMessage);
    this.register();
  }

  /**
   * SYNC_RESULT `{ action, ok, reason?, error?, commandId? }`: settles the matching play(). A result whose commandId
   * isn't pending (timed out, or meant for another bridge) is ignored; only legacy extensions that send no commandId
   * settle the oldest pending play. Only an autoplay refusal (`reason: "autoplay_blocked"` / `error: "NotAllowedError"`)
   * rejects, so the page asks for a click; other failures (player not ready yet…) resolve and the regular drift check
   * simply tries again.
   */
  private settlePlay(data: { commandId?: unknown; action?: unknown; ok?: unknown; reason?: unknown; error?: unknown; message?: unknown }) {
    if (data.action !== undefined && data.action !== "play") return;
    const hasId = typeof data.commandId === "string" && data.commandId !== "";
    const id = hasId ? (data.commandId as string) : this.pendingPlays.keys().next().value;
    if (id === undefined || !this.pendingPlays.has(id)) return;
    const pending = this.pendingPlays.get(id)!;
    this.pendingPlays.delete(id);
    clearTimeout(pending.timer);
    const blocked = data.ok === false && (data.reason === "autoplay_blocked" || data.error === "NotAllowedError");
    if (!blocked) {
      pending.resolve();
      return;
    }
    this.state.paused = true;
    pending.reject(new ExtensionPlayError("NotAllowedError", typeof data.message === "string" ? data.message : "The tab blocked playback until it gets a click."));
  }

  /**
   * SYNC_RESULT for a seek. Matched by commandId (unknown ids are ignored); legacy extensions without one settle the
   * latest pending seek. A failed seek rolls back via rollbackSeek().
   */
  private settleSeek(data: { commandId?: unknown; ok?: unknown }) {
    const hasId = typeof data.commandId === "string" && data.commandId !== "";
    const id = hasId ? (data.commandId as string) : [...this.pendingSeeks.keys()].pop();
    if (id === undefined) return;
    const pending = this.pendingSeeks.get(id);
    if (!pending) return;
    this.pendingSeeks.delete(id);
    if (data.ok === false) this.rollbackSeek(pending);
  }

  /**
   * The extension couldn't seek: forget the optimistic position we cached for it, so the drift check compares against
   * where the player really is (extrapolated from before the seek) and the next PLAYER_STATE re-syncs cleanly. Skipped
   * when the state moved on since the seek went out (a PLAYER_STATE or a newer seek already says where the player is).
   */
  private rollbackSeek(pending: { currentTime: number; at: number; stateUpdatedAt: number }) {
    if (this.state.updatedAt !== pending.stateUpdatedAt) return;
    this.state.currentTime = pending.currentTime;
    this.state.updatedAt = pending.at;
  }

  /** Seeks the extension never answered (older versions, a closed tab) don't pile up. */
  private prunePendingSeeks() {
    const cutoff = Date.now() - 10_000;
    for (const [id, pending] of this.pendingSeeks) if (pending.sentAt < cutoff) this.pendingSeeks.delete(id);
  }

  private post(payload: Record<string, unknown>) {
    window.postMessage({ source: "streamy-web", ...payload }, "*");
  }

  register() {
    this.post({ type: "PARTY_REGISTER", code: this.code, mediaUrl: this.mediaUrl, requestId: this.nextMediaRequest() });
  }

  private nextMediaRequest() {
    const requestId = `media-${Date.now()}-${Math.random().toString(36).slice(2)}`;
    this.mediaRequestId = requestId;
    return requestId;
  }

  /**
   * The answer to the latest PARTY_UPDATE_MEDIA / PARTY_REGISTER / OPEN_MEDIA. Only `ok: true` means the extension now
   * validates reports against the room's title; anything else keeps a pending title change blocked.
   */
  private settleMediaRequest(response: unknown) {
    const res = (response && typeof response === "object" ? response : {}) as { ok?: unknown; reason?: unknown; mediaKey?: unknown };
    if (res.ok === true) {
      this.mediaRequestId = null;
      this.pendingMediaUpdate = false;
      this.expectedMediaKey = typeof res.mediaKey === "string" && res.mediaKey ? res.mediaKey : null;
      this.clearMediaUpdateTimer();
      this.setMediaUpdateFailed(undefined);
      return;
    }
    if (this.pendingMediaUpdate) this.setMediaUpdateFailed(typeof res.reason === "string" && res.reason ? res.reason : "unsupported");
  }

  private setMediaUpdateFailed(reason: string | undefined) {
    this.mediaUpdateFailed = reason;
    if (this.status.get().mediaUpdateFailed === reason) return;
    this.status.set({ ...this.status.get(), mediaUpdateFailed: reason });
  }

  private clearMediaUpdateTimer() {
    if (this.mediaUpdateTimer) clearTimeout(this.mediaUpdateTimer);
    this.mediaUpdateTimer = null;
  }

  /**
   * The party switched titles: PARTY_UPDATE_MEDIA on the same bridge, without LEAVE_PARTY, so the extension keeps its
   * session and attached tab (which follows the new title). Unlike PARTY_REGISTER it never claims the session, so a
   * tab that was displaced ("Controlled in another tab") can't take it back. The Windows app's built-in bridge takes the
   * same guarded path.
   */
  updateMedia(mediaUrl: string) {
    if (!mediaUrl || this.mediaUrl === mediaUrl) return;
    this.mediaUrl = mediaUrl;
    this.pendingSeeks.clear();
    this.clearMismatch();
    this.detachAdapter();
    this.pendingMediaUpdate = true;
    this.expectedMediaKey = null;
    this.setMediaUpdateFailed(undefined);
    const requestId = this.nextMediaRequest();
    this.clearMediaUpdateTimer();
    // No answer at all (an extension too old to forward it): flag it, but stay detached.
    this.mediaUpdateTimer = setTimeout(() => {
      this.mediaUpdateTimer = null;
      if (this.pendingMediaUpdate && this.mediaRequestId === requestId) this.setMediaUpdateFailed("outdated");
    }, 3000);
    this.post({ type: "PARTY_UPDATE_MEDIA", code: this.code, mediaUrl, requestId });
  }

  /** Stops driving the player right away (the room's title changed); the next valid report re-attaches it. */
  detachAdapter() {
    this.state.hasVideo = false;
    if (!this.adapterAttached) return;
    this.adapterAttached = false;
    this.onAdapterChange(null);
  }

  openMedia(url?: string) {
    this.clearMismatch();
    this.post({ type: "OPEN_MEDIA", code: this.code, url: url || this.mediaUrl, requestId: this.nextMediaRequest() });
  }

  private clearMismatch() {
    const status = this.status.get();
    if (!status.mismatch) return;
    this.status.set({
      attached: status.attached,
      hasVideo: status.hasVideo,
      detachedReason: status.detachedReason,
      mediaUpdateFailed: status.mediaUpdateFailed,
    });
  }

  sendOverlayState(state: PartyOverlayState) {
    this.lastOverlayState = state;
    this.post({ type: "PARTY_UI_STATE", code: this.code, state });
  }

  destroy() {
    window.removeEventListener("message", this.handleMessage);
    this.clearMediaUpdateTimer();
    for (const pending of this.pendingPlays.values()) {
      clearTimeout(pending.timer);
      pending.resolve();
    }
    this.pendingPlays.clear();
    this.pendingSeeks.clear();
    this.onPlayerState = undefined;
    if (this.adapterAttached) {
      this.adapterAttached = false;
      this.onAdapterChange(null);
    }
    this.post({ type: "LEAVE_PARTY", code: this.code });
  }
}

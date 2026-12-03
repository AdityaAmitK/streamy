import { DEFAULT_ICE_SERVERS, shareOrigin } from "./config";
import { api, client, errorMessage } from "./client";
import { Store } from "./store";
import { randomId } from "./storage";

export type Platform = "web" | "macos" | "ios" | "ipados" | "android" | string;

export interface Party {
  code: string;
  title: string;
  mediaUrl: string;
  service?: string | null;
  posterUrl?: string | null;
  positionSec: number;
  isPlaying: boolean;
  playbackRate?: number;
  updatedAt: number;
  /** Bumped by every playback change; sent back as `baseVersion` so stale writes are rejected. */
  stateVersion: number;
  /** The peer (not the account) that made the last playback change, so one account on two devices still syncs. */
  updatedByPeerId: string;
  allowParticipantControl?: boolean;
  hostSubject?: string | null;
  hostPeerId: string;
  hostName?: string | null;
  endedAt?: number | null;
  ended?: boolean;
  status?: string;
}

export interface Member {
  peerId: string;
  subject?: string | null;
  displayName: string;
  platform: Platform;
  role?: "host" | "participant";
  isHost?: boolean;
  voiceJoined?: boolean;
  voiceMuted?: boolean;
  reportedPositionSec?: number | null;
  reportedPlaying?: boolean | null;
  lastSeenAt?: number;
  lastSeen?: number;
  heartbeatAt?: number;
  joinedAt?: number;
}

export interface PartyState {
  party: Party;
  members: Member[];
  serverNow: number;
}

export interface ChatMessage {
  id: string;
  subject?: string | null;
  displayName: string;
  platform: Platform;
  kind: string;
  body: string;
  createdAt: number;
}

export interface Signal {
  id: string;
  fromPeerId: string;
  toPeerId: string;
  kind: string;
  payload: unknown;
  createdAt: number;
}

export interface Playback {
  isPlaying: boolean;
  positionSec: number;
  playbackRate: number;
  updatedAt: number;
}

export const inviteLink = (code: string) => `${shareOrigin}/party/${code}`;
export const appLink = (code: string) => `streamy://party/${code}`;
export const normalizeCode = (text: string) => {
  const trimmed = text.trim();
  const fromLink = trimmed.match(/party\/([A-Za-z0-9]+)/);
  return (fromLink ? fromLink[1] : trimmed).replace(/[^A-Za-z0-9-]/g, "").toUpperCase();
};

export const memberSeenAt = (m: Member) => m.heartbeatAt ?? m.lastSeenAt ?? m.lastSeen ?? m.joinedAt;

export function isHost(state: PartyState | null, peerId: string): boolean {
  const myMember = state?.members.find((m) => m.peerId === peerId);
  return myMember?.role === "host";
}

export function memberIsHost(_state: PartyState, member: Member): boolean {
  return member.role === "host";
}

export function playbackOf(party: Party): Playback {
  return { isPlaying: party.isPlaying, positionSec: party.positionSec, playbackRate: party.playbackRate || 1, updatedAt: party.updatedAt };
}

/** Where playback should be right now, given the server clock offset. */
export function targetPosition(playback: Playback, clockOffsetMs: number, at = Date.now()): number {
  const elapsed = playback.isPlaying ? Math.max(0, (at + clockOffsetMs - playback.updatedAt) / 1000) * playback.playbackRate : 0;
  return playback.positionSec + elapsed;
}

// MARK: Server clock

/**
 * Query results can be served from cache, so `serverNow` is sometimes older than the moment it arrives. A stale
 * sample only ever underestimates the offset, so the largest recent sample is the best estimate.
 */
export class ServerClock {
  private samples: { offset: number; at: number }[] = [];
  private fallback = 0;
  /** Server minus local clock (ms): the socket's RTT-compensated estimate once calibrated, else query samples. */
  get offset(): number {
    return client.clockCalibrated ? client.clockOffsetMs : this.fallback;
  }
  sample(serverNow: number) {
    const now = Date.now();
    this.samples = [...this.samples.filter((s) => now - s.at < 60_000), { offset: serverNow - now, at: now }].slice(-12);
    this.fallback = Math.max(...this.samples.map((s) => s.offset));
  }
}

// MARK: Player adapter + sync engine

export interface PlayerAdapter {
  currentTime(): number;
  duration(): number;
  paused(): boolean;
  rate(): number;
  play(): Promise<void>;
  pause(): void;
  seek(seconds: number): void;
  setRate(rate: number): void;
  /** True while the player is stalled loading data; hard seeks wait until it recovers. */
  buffering?(): boolean;
  /** True while the service plays an ad (extension players); hard seeks wait until it ends. */
  adPlaying?(): boolean;
}

/** A `play()` rejection that means the browser wants a user gesture (not an interrupted or superseded play). */
export function isGestureError(error: unknown): boolean {
  const name = (error as { name?: string } | null)?.name;
  return name !== "AbortError";
}

export type LocalEvent = "play" | "pause" | "seek" | "rate";

export const DRIFT_LIMIT_SEC = 1.5;
/**
 * While the party is paused, everyone lands much closer: a paused player can't close a small gap with playbackRate
 * nudges, so everyone would otherwise sit up to 1.5s apart until the next play. Used for every paused reconciliation
 * (forced or recurring) and for local seeks while paused, so small paused scrubs always sync and stay locked.
 */
const PAUSED_DRIFT_LIMIT_SEC = 0.25;
const SUPPRESS_MS = 1200;
/** Local-only drift check cadence (reads the player, no network). */
const TICK_MS = 250;
/** Drift above this is corrected by a gentle playbackRate nudge instead of a seek. */
const NUDGE_START_SEC = 0.08;
/** Hysteresis: once nudging, keep going until drift is back within this. */
const NUDGE_STOP_SEC = 0.04;
const NUDGE_MAX = 0.08;
const NUDGE_MIN = 0.03;
const NUDGE_GAIN = 0.25;
/** Rate events this soon after our own nudge are the player catching up with it, not the user. */
const NUDGE_ECHO_MS = 1500;

/**
 * Keeps a local player on the party's shared playback state. Remote state is applied with an echo guard: events the
 * player fires while we are applying remote state are ignored, and any local event that already matches the party
 * state is never sent back.
 */
export class PlaybackSync {
  readonly needsGesture = new Store(false);
  private adapter: PlayerAdapter | null = null;
  private playback: Playback | null = null;
  private optimistic: Playback | null = null;
  private suppressUntil = 0;
  private autoPlayAt = 0;
  /** True while the player runs at a nudged rate; such rate changes are ours and never shared. */
  private nudgingRate = false;
  private nudgeRate = 0;
  private nudgeAt = 0;
  /** `stateVersion` of the last applied server state; only a new version forces the player onto it. */
  private version: number | undefined;
  /** True while seeks are on hold for buffering or an ad; the first check after it clears re-syncs right away. */
  private holding = false;
  private timer: ReturnType<typeof setInterval>;

  constructor(
    private readonly clock: ServerClock,
    private readonly hooks: {
      canControl: () => boolean;
      send: (playback: Omit<Playback, "updatedAt">) => void;
      denied: () => void;
    },
  ) {
    this.timer = setInterval(() => this.apply(), TICK_MS);
  }

  destroy() {
    clearInterval(this.timer);
    this.adapter = null;
  }

  attach(adapter: PlayerAdapter | null) {
    this.adapter = adapter;
    this.nudgingRate = false;
    this.needsGesture.set(false);
    if (adapter) this.apply(true);
  }

  /**
   * New shared state from the server. `echo` marks a change this peer made itself: the player is already there, so it
   * isn't forced back (the regular drift check still runs). The player is only forced when `version` (the party's
   * `stateVersion`) actually changed, so presence-only updates such as heartbeats never yank it around.
   */
  update(playback: Playback, echo = false, version?: number) {
    const changed = version === undefined || version !== this.version;
    this.version = version;
    this.playback = playback;
    if (this.optimistic && playback.updatedAt >= this.optimistic.updatedAt - 250) this.optimistic = null;
    if (!echo && changed) this.apply(true);
  }

  /** The server refused our change (stale `baseVersion`): drop the optimistic state and follow the party again. */
  rejected() {
    this.optimistic = null;
    this.apply(true);
  }

  /** A fresh player report (e.g. the extension's PLAYER_STATE): run the drift check now, independent of timers. */
  tick() {
    this.apply();
  }

  authority(): Playback | null {
    if (this.optimistic && Date.now() + this.clock.offset - this.optimistic.updatedAt > 4000) this.optimistic = null;
    return this.optimistic ?? this.playback;
  }

  target(): number {
    const authority = this.authority();
    return authority ? targetPosition(authority, this.clock.offset) : 0;
  }

  drift(): number | null {
    if (!this.adapter) return null;
    return this.adapter.currentTime() - this.target();
  }

  /** Call from a click so the browser allows playback with sound. */
  async resume() {
    this.needsGesture.set(false);
    const adapter = this.adapter;
    if (!adapter) return;
    this.suppress();
    adapter.seek(this.target());
    try {
      await adapter.play();
    } catch (error) {
      if (isGestureError(error)) this.needsGesture.set(true);
    }
  }

  private suppress() {
    this.suppressUntil = Date.now() + SUPPRESS_MS;
  }

  /** Moves the player onto the shared state. `force` skips the echo-suppression window. */
  apply(force = false) {
    const adapter = this.adapter;
    const authority = this.authority();
    if (!adapter || !authority) return;
    const hold = !!adapter.buffering?.() || !!adapter.adPlaying?.();
    if (this.holding && !hold) {
      // Buffering or the ad just ended: re-sync now instead of waiting out a suppression window.
      this.holding = false;
      force = true;
    }
    if (!force && Date.now() < this.suppressUntil) return;
    const target = targetPosition(authority, this.clock.offset);
    const duration = adapter.duration();
    const clamped = duration > 0 ? Math.min(target, Math.max(0, duration - 0.25)) : target;
    const drift = clamped - adapter.currentTime();
    const absDrift = Math.abs(drift);
    const running = authority.isPlaying && !adapter.paused() && !hold;
    if (hold) {
      // Never hard-seek a stalled player or an ad: the seek only restarts loading (or skips into the ad). Run at the
      // shared rate meanwhile and pick up again as soon as it plays.
      this.holding = true;
      this.setNudge(adapter, null, authority.playbackRate);
    } else if (absDrift > (!authority.isPlaying ? PAUSED_DRIFT_LIMIT_SEC : DRIFT_LIMIT_SEC)) {
      this.suppress();
      adapter.seek(clamped);
      this.setNudge(adapter, null, authority.playbackRate);
    } else if (running && (absDrift > NUDGE_START_SEC || (this.nudgingRate && absDrift > NUDGE_STOP_SEC))) {
      // Smooth catch-up: speed up / slow down slightly instead of a visible seek.
      const sign = Math.sign(drift);
      const delta = sign * Math.max(NUDGE_MIN, Math.min(NUDGE_MAX, absDrift * NUDGE_GAIN));
      this.setNudge(adapter, Number((authority.playbackRate * (1 + delta)).toFixed(3)), authority.playbackRate);
    } else if (this.nudgingRate) {
      this.setNudge(adapter, null, authority.playbackRate);
    } else if (Date.now() - this.nudgeAt >= NUDGE_ECHO_MS && Math.abs(adapter.rate() - authority.playbackRate) > 0.01) {
      this.suppress();
      adapter.setRate(authority.playbackRate);
    }
    if (authority.isPlaying && adapter.paused() && !this.needsGesture.get()) {
      if (duration > 0 && clamped >= duration - 0.5) return;
      this.suppress();
      this.autoPlayAt = Date.now();
      adapter.play().catch((error) => {
        if (isGestureError(error)) this.needsGesture.set(true);
      });
    } else if (!authority.isPlaying && !adapter.paused()) {
      this.suppress();
      adapter.pause();
    }
  }

  /** Applies a nudged rate, or (`rate` null) restores the shared rate. Only touches the player when it changes. */
  private setNudge(adapter: PlayerAdapter, rate: number | null, base: number) {
    if (rate === null) {
      if (!this.nudgingRate) return;
      this.nudgingRate = false;
      this.nudgeAt = Date.now();
      adapter.setRate(base);
      return;
    }
    if (this.nudgingRate && this.nudgeRate === rate) return;
    this.nudgingRate = true;
    this.nudgeRate = rate;
    this.nudgeAt = Date.now();
    adapter.setRate(rate);
  }

  /** A player reported a change. Sends it if it really diverges from the party, or reverts it if not allowed. */
  local(event: LocalEvent) {
    const adapter = this.adapter;
    const authority = this.authority();
    if (!adapter || !authority || Date.now() < this.suppressUntil) return;
    // Ads jump the player around on their own; none of that is the viewer's doing.
    if (adapter.adPlaying?.() && event !== "play" && event !== "pause") return;
    // A browser that blocks autoplay pauses the player itself; that pause must never reach everyone else.
    if (event === "pause" && (this.needsGesture.get() || Date.now() - this.autoPlayAt < 3000)) return;
    // Our own micro-nudges (and the restore after one) must never be echoed as a user rate change.
    // A real user speed change (1.25×, 0.75×…) is far outside the nudge band, so it still goes through.
    if (
      event === "rate" &&
      (this.nudgingRate || Date.now() - this.nudgeAt < NUDGE_ECHO_MS) &&
      Math.abs(adapter.rate() / authority.playbackRate - 1) <= NUDGE_MAX + 0.005
    )
      return;
    const isPlaying = !adapter.paused();
    const positionSec = adapter.currentTime();
    // Only an explicit speed change shares the player's rate; otherwise it may be a temporary drift nudge, so the
    // authoritative shared rate goes out unchanged.
    const playbackRate = event === "rate" ? adapter.rate() : authority.playbackRate;
    // Playing again (e.g. the viewer clicked play in the service tab): the autoplay block is over.
    if (isPlaying) this.needsGesture.set(false);
    const diverged =
      event === "play" || event === "pause"
        ? isPlaying !== authority.isPlaying
        : event === "seek"
          ? Math.abs(positionSec - targetPosition(authority, this.clock.offset)) >
            (!isPlaying && !authority.isPlaying ? PAUSED_DRIFT_LIMIT_SEC : DRIFT_LIMIT_SEC)
          : Math.abs(playbackRate - authority.playbackRate) > 0.01;
    if (!diverged) return;
    if (!this.hooks.canControl()) {
      this.hooks.denied();
      this.apply(true);
      return;
    }
    const next = { isPlaying, positionSec, playbackRate };
    this.optimistic = { ...next, updatedAt: Date.now() + this.clock.offset };
    this.hooks.send(next);
  }

  /** Sets shared playback from companion controls (no local player). */
  control(next: Partial<Omit<Playback, "updatedAt">>) {
    const authority = this.authority();
    if (!authority) return;
    if (!this.hooks.canControl()) {
      this.hooks.denied();
      return;
    }
    const merged = {
      isPlaying: next.isPlaying ?? authority.isPlaying,
      positionSec: Math.max(0, next.positionSec ?? targetPosition(authority, this.clock.offset)),
      playbackRate: next.playbackRate ?? authority.playbackRate,
    };
    this.optimistic = { ...merged, updatedAt: Date.now() + this.clock.offset };
    this.hooks.send(merged);
    this.apply(true);
  }
}

// MARK: Identity in a party

export function partyPeerId(code: string): { peerId: string; joined: boolean } {
  const key = `streamy.party.${code}`;
  try {
    const stored = JSON.parse(sessionStorage.getItem(key) ?? "null") as { peerId: string; joined: boolean } | null;
    if (stored?.peerId) return stored;
  } catch {
    /* ignore */
  }
  const fresh = { peerId: `web-${randomId(10)}`, joined: false };
  rememberPeer(code, fresh.peerId, false);
  return fresh;
}

export function rememberPeer(code: string, peerId: string, joined: boolean) {
  try {
    sessionStorage.setItem(`streamy.party.${code}`, JSON.stringify({ peerId, joined }));
  } catch {
    /* ignore */
  }
}

export function newPeerId() {
  return `web-${randomId(10)}`;
}

/** TURN/STUN servers for voice from `watchParty:getIceServers`, falling back to public STUN. */
export async function fetchIceServers(): Promise<RTCIceServer[]> {
  try {
    const result = (await client.action(api.watchParty.getIceServers, {})) as RTCIceServer[] | { iceServers?: RTCIceServer[] } | null;
    const servers = Array.isArray(result) ? result : result?.iceServers;
    if (servers?.length) return servers;
  } catch (error) {
    console.warn("[party] couldn’t load ICE servers; using public STUN", error);
  }
  return DEFAULT_ICE_SERVERS;
}

export async function createParty(input: {
  peerId: string;
  displayName: string;
  title: string;
  mediaUrl: string;
  service?: string;
  posterUrl?: string;
  positionSec?: number;
  isPlaying?: boolean;
  allowParticipantControl?: boolean;
}): Promise<{ partyId: string; code: string; peerId: string }> {
  const args: Record<string, unknown> = { ...input, platform: "web" };
  for (const k of Object.keys(args)) if (args[k] === undefined || args[k] === "") delete args[k];
  args.title = input.title || "Watch party";
  args.mediaUrl = input.mediaUrl;
  const result = await client.mutation(api.watchParty.create, args);
  rememberPeer(result.code, result.peerId ?? input.peerId, true);
  return result;
}

export async function joinParty(code: string, peerId: string, displayName: string) {
  const result = await client.mutation(api.watchParty.join, { code, peerId, displayName, platform: "web" });
  rememberPeer(result.code ?? code, result.peerId ?? peerId, true);
  return result as { partyId: string; code: string; peerId: string };
}

export { errorMessage };

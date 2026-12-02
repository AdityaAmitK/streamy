import { session } from "./auth";
import { CONVEX_URL, shareOrigin } from "./config";
import { api, convex, errorMessage } from "./convex";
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
  allowParticipantControl?: boolean;
  hostSubject?: string | null;
  hostPeerId?: string | null;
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
  if (!state) return false;
  const me = state.members.find((m) => m.peerId === peerId);
  if (me?.role) return me.role === "host";
  if (me?.isHost !== undefined) return !!me.isHost;
  if (state.party.hostPeerId) return state.party.hostPeerId === peerId;
  return !!state.party.hostSubject && me?.subject === state.party.hostSubject;
}

export function memberIsHost(state: PartyState, member: Member): boolean {
  if (member.role) return member.role === "host";
  if (member.isHost !== undefined) return !!member.isHost;
  if (state.party.hostPeerId) return state.party.hostPeerId === member.peerId;
  return !!state.party.hostSubject && member.subject === state.party.hostSubject;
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
  offset = 0;
  sample(serverNow: number) {
    const now = Date.now();
    this.samples = [...this.samples.filter((s) => now - s.at < 60_000), { offset: serverNow - now, at: now }].slice(-12);
    this.offset = Math.max(...this.samples.map((s) => s.offset));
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
  /** True while the player is stalled loading data; small drift is left alone then. */
  buffering?(): boolean;
}

export type LocalEvent = "play" | "pause" | "seek" | "rate";

export const DRIFT_LIMIT_SEC = 1.5;
const SUPPRESS_MS = 1200;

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
  private timer: ReturnType<typeof setInterval>;

  constructor(
    private readonly clock: ServerClock,
    private readonly hooks: {
      canControl: () => boolean;
      send: (playback: Omit<Playback, "updatedAt">) => void;
      denied: () => void;
    },
  ) {
    this.timer = setInterval(() => this.apply(), 1000);
  }

  destroy() {
    clearInterval(this.timer);
    this.adapter = null;
  }

  attach(adapter: PlayerAdapter | null) {
    this.adapter = adapter;
    this.needsGesture.set(false);
    if (adapter) this.apply(true);
  }

  update(playback: Playback) {
    this.playback = playback;
    if (this.optimistic && playback.updatedAt >= this.optimistic.updatedAt - 250) this.optimistic = null;
    this.apply(true);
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
    } catch {
      this.needsGesture.set(true);
    }
  }

  private suppress() {
    this.suppressUntil = Date.now() + SUPPRESS_MS;
  }

  private apply(force = false) {
    const adapter = this.adapter;
    const authority = this.authority();
    if (!adapter || !authority) return;
    if (!force && Date.now() < this.suppressUntil) return;
    const target = targetPosition(authority, this.clock.offset);
    const duration = adapter.duration();
    const clamped = duration > 0 ? Math.min(target, Math.max(0, duration - 0.25)) : target;
    const limit = adapter.buffering?.() ? DRIFT_LIMIT_SEC * 4 : DRIFT_LIMIT_SEC;
    if (Math.abs(adapter.currentTime() - clamped) > limit) {
      this.suppress();
      adapter.seek(clamped);
    }
    if (Math.abs(adapter.rate() - authority.playbackRate) > 0.01) {
      this.suppress();
      adapter.setRate(authority.playbackRate);
    }
    if (authority.isPlaying && adapter.paused() && !this.needsGesture.get()) {
      if (duration > 0 && clamped >= duration - 0.5) return;
      this.suppress();
      this.autoPlayAt = Date.now();
      adapter.play().catch(() => this.needsGesture.set(true));
    } else if (!authority.isPlaying && !adapter.paused()) {
      this.suppress();
      adapter.pause();
    }
  }

  /** A player reported a change. Sends it if it really diverges from the party, or reverts it if not allowed. */
  local(event: LocalEvent) {
    const adapter = this.adapter;
    const authority = this.authority();
    if (!adapter || !authority || Date.now() < this.suppressUntil) return;
    // A browser that blocks autoplay pauses the player itself; that pause must never reach everyone else.
    if (event === "pause" && (this.needsGesture.get() || Date.now() - this.autoPlayAt < 3000)) return;
    const isPlaying = !adapter.paused();
    const positionSec = adapter.currentTime();
    const playbackRate = adapter.rate();
    const diverged =
      event === "play" || event === "pause"
        ? isPlaying !== authority.isPlaying
        : event === "seek"
          ? Math.abs(positionSec - targetPosition(authority, this.clock.offset)) > DRIFT_LIMIT_SEC
          : Math.abs(playbackRate - authority.playbackRate) > 0.01;
    if (!diverged) return;
    if (isPlaying) this.needsGesture.set(false);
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

/** Leaves even while the page unloads, when the WebSocket may already be gone. */
export function leaveOnUnload(code: string, peerId: string) {
  const token = session.get()?.accessToken;
  try {
    void fetch(`${CONVEX_URL}/api/mutation`, {
      method: "POST",
      keepalive: true,
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify({ path: "watchParty:leave", args: { code, peerId }, format: "json" }),
    });
  } catch {
    /* best effort */
  }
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
  const result = await convex.mutation(api.watchParty.create, args);
  rememberPeer(result.code, result.peerId ?? input.peerId, true);
  return result;
}

export async function joinParty(code: string, peerId: string, displayName: string) {
  const result = await convex.mutation(api.watchParty.join, { code, peerId, displayName, platform: "web" });
  rememberPeer(result.code ?? code, result.peerId ?? peerId, true);
  return result as { partyId: string; code: string; peerId: string };
}

export { errorMessage };

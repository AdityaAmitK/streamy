import { accessToken, authChanged, onBeforeSignOut, requirePhoneVerification, session } from "./auth";
import { API_URL, WS_URL } from "./config";
import { Store } from "./store";
import { readString, uuid, writeString } from "./storage";

/* eslint-disable @typescript-eslint/no-explicit-any */
type Args = Record<string, any>;
export type FnKind = "query" | "mutation" | "action";

/** A named backend function. `R` is the shape of its result (type-only). */
export interface FnRef<K extends FnKind, R> {
  readonly kind: K;
  readonly name: string;
  readonly __result?: R;
}

const q = <R = any>(name: string): FnRef<"query", R> => ({ kind: "query", name });
const m = <R = any>(name: string): FnRef<"mutation", R> => ({ kind: "mutation", name });
const a = <R = any>(name: string): FnRef<"action", R> => ({ kind: "action", name });

export interface Device {
  deviceId: string;
  name: string;
  model: string;
  platform: string;
  lastSeen: number;
}

export interface PlayRequest {
  id: string;
  title: string;
  url: string;
  createdAt: number;
}

export interface SyncChange {
  type: string;
  itemId: string;
  data: string;
  deleted: boolean;
  modified: number;
  seq: number;
}

export const api = {
  users: { store: m("users:store") },
  sync: { changes: q<SyncChange[]>("sync:changes"), push: m<null>("sync:push") },
  devices: { register: m("devices:register"), list: q<Device[]>("devices:list"), remove: m("devices:remove") },
  play: { send: m<null>("play:send"), pending: q<PlayRequest[]>("play:pending"), done: m("play:done") },
  watchParty: {
    create: m("watchParty:create"),
    join: m("watchParty:join"),
    leave: m("watchParty:leave"),
    end: m("watchParty:end"),
    preview: q("watchParty:preview"),
    state: q("watchParty:state"),
    syncPlayback: m("watchParty:syncPlayback"),
    updateSettings: m("watchParty:updateSettings"),
    heartbeat: m("watchParty:heartbeat"),
    messages: q("watchParty:messages"),
    sendMessage: m("watchParty:sendMessage"),
    setVoiceState: m("watchParty:setVoiceState"),
    sendSignal: m("watchParty:sendSignal"),
    signals: q("watchParty:signals"),
    ackSignals: m("watchParty:ackSignals"),
    getIceServers: a("watchParty:getIceServers"),
  },
};

export class ApiError extends Error {
  constructor(message: string, readonly status = 0, readonly code?: string) {
    super(message);
  }
}

const PHONE_REQUIRED = "phone_verification_required";
const PING_EVERY_MS = 25_000;
const PONG_TIMEOUT_MS = 10_000;
/** Rapid pings right after auth so the clock is calibrated before playback sync needs it. */
const CALIBRATION_PINGS = 5;
const CALIBRATION_GAP_MS = 150;
/** Clock samples older than this are dropped; the lowest-RTT survivor wins. */
const CLOCK_SAMPLE_WINDOW_MS = 60_000;
const RPC_TIMEOUT_MS = 3_000;
const MAX_BACKOFF_MS = 30_000;
/** Reconnect this long before the ID token expires, so the socket always runs on a fresh token. */
const TOKEN_REFRESH_LEAD_MS = 2 * 60_000;

interface Subscription {
  fn: string;
  args: Args;
  onValue: (value: any) => void;
  onError?: (error: Error) => void;
}

type ServerMessage =
  | { type: "auth_ok"; user?: unknown }
  | { type: "auth_error"; error?: string; code?: string }
  | { type: "update"; id: string; value: unknown }
  | { type: "sub_error"; id: string; error?: string; code?: string }
  | { type: "pong"; serverNow?: number; clientTs?: number }
  | { type: "rpc_ok"; id: string; value: unknown }
  | { type: "rpc_error"; id: string; error?: string; code?: string };

interface ClockSample {
  rtt: number;
  offset: number;
  at: number;
}

interface PendingRpc {
  resolve: (value: any) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

function tokenExpiry(token: string): number {
  try {
    const payload = JSON.parse(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/"))) as { exp?: number };
    return (payload.exp ?? 0) * 1000;
  } catch {
    return 0;
  }
}

/**
 * Streamy's backend client: HTTP RPC for calls, and one auto-reconnecting, authenticated WebSocket that carries
 * every live query subscription.
 */
export class StreamyClient {
  /** True once the live socket has accepted the current token. */
  readonly authenticated = new Store(false);
  /** Server clock minus local clock (ms), from the lowest-RTT ping of the last minute (NTP-style). */
  readonly clockOffset = new Store(0);
  /** True once at least one RTT-compensated clock sample exists. */
  clockCalibrated = false;

  get clockOffsetMs(): number {
    return this.clockOffset.get();
  }

  /** Current time on the server's clock (ms). */
  serverNow(): number {
    return Date.now() + this.clockOffset.get();
  }

  private clockSamples: ClockSample[] = [];
  private pendingRpcs = new Map<string, PendingRpc>();
  private calibrationTimers: ReturnType<typeof setTimeout>[] = [];

  private ws: WebSocket | null = null;
  private generation = 0;
  private attempt = 0;
  private forceRefresh = false;
  private blocked = false;
  private nextId = 0;
  private subs = new Map<string, Subscription>();
  private reconnectTimer: ReturnType<typeof setTimeout> | undefined;
  private pingTimer: ReturnType<typeof setInterval> | undefined;
  private pongTimer: ReturnType<typeof setTimeout> | undefined;
  private expiryTimer: ReturnType<typeof setTimeout> | undefined;

  constructor(private readonly baseUrl: string, private readonly wsUrl: string) {}

  // MARK: RPC

  private async post(fn: string, args: Args, force: boolean): Promise<{ response: Response; hadToken: boolean }> {
    const token = await accessToken(force);
    const response = await fetch(`${this.baseUrl}/v1/rpc`, {
      method: "POST",
      headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
      body: JSON.stringify({ fn, args }),
    });
    return { response, hadToken: !!token };
  }

  async call<R>(ref: FnRef<FnKind, R>, args: Args = {}): Promise<R> {
    let { response, hadToken } = await this.post(ref.name, args, false);
    // A token that expired in flight: retry once with a fresh one.
    if (response.status === 401 && hadToken) ({ response } = await this.post(ref.name, args, true));
    const body = (await response.json().catch(() => ({}))) as { value?: R; error?: string; code?: string };
    if (!response.ok) {
      if (body.code === PHONE_REQUIRED) requirePhoneVerification();
      throw new ApiError(body.error ?? `Request failed (${response.status}).`, response.status, body.code);
    }
    return body.value as R;
  }

  /**
   * Low-latency call over the live socket (`rpc` frame) when it is authenticated, falling back to HTTP otherwise or if
   * the socket drops before answering. Use for latency-sensitive mutations such as playback sync.
   */
  callFast<R>(ref: FnRef<FnKind, R>, args: Args = {}): Promise<R> {
    const ws = this.ws;
    if (!ws || !this.authenticated.get() || ws.readyState !== WebSocket.OPEN) return this.call(ref, args);
    const id = `r${++this.nextId}`;
    return new Promise<R>((resolve, reject) => {
      const timer = setTimeout(() => {
        // No answer (older server without `rpc` frames, or a stalled socket): fall back to HTTP.
        if (this.pendingRpcs.delete(id)) reject(new SocketLostError());
      }, RPC_TIMEOUT_MS);
      this.pendingRpcs.set(id, { resolve, reject, timer });
      try {
        ws.send(JSON.stringify({ type: "rpc", id, fn: ref.name, args }));
      } catch {
        clearTimeout(timer);
        this.pendingRpcs.delete(id);
        this.call(ref, args).then(resolve, reject);
      }
    }).catch((error: unknown) => {
      // Socket lost mid-flight (not a server-side rejection): retry over HTTP.
      if (error instanceof SocketLostError) return this.call(ref, args);
      throw error;
    });
  }

  query<R>(ref: FnRef<"query", R>, args: Args = {}): Promise<R> {
    return this.call(ref, args);
  }

  mutation<R>(ref: FnRef<"mutation", R>, args: Args = {}): Promise<R> {
    return this.call(ref, args);
  }

  action<R>(ref: FnRef<"action", R>, args: Args = {}): Promise<R> {
    return this.call(ref, args);
  }

  // MARK: Live queries

  /** Subscribes to a live query. `onValue` runs with the first result and after every change. Returns an unsubscribe. */
  onUpdate<R>(ref: FnRef<"query", R>, args: Args, onValue: (value: R) => void, onError?: (error: Error) => void): () => void {
    const id = `s${++this.nextId}`;
    this.subs.set(id, { fn: ref.name, args, onValue, onError });
    if (this.authenticated.get()) this.send({ type: "subscribe", id, fn: ref.name, args });
    else this.connect();
    return () => {
      if (!this.subs.delete(id)) return;
      if (this.authenticated.get()) this.send({ type: "unsubscribe", id });
    };
  }

  // MARK: Connection

  /** Starts (or restarts) the live connection for the current session. */
  start(): void {
    session.subscribe(this.onIdentityChange);
    authChanged.subscribe(this.onIdentityChange);
    window.addEventListener("online", this.wake);
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") this.wake();
    });
    this.connect();
  }

  private lastUserId = session.get()?.user.id ?? null;
  private lastAuthChange = authChanged.get();

  private onIdentityChange = () => {
    const userId = session.get()?.user.id ?? null;
    const change = authChanged.get();
    if (userId === this.lastUserId && change === this.lastAuthChange) return;
    this.lastUserId = userId;
    this.lastAuthChange = change;
    this.blocked = false;
    this.restart();
  };

  /** Reconnect right away (back online, tab visible) instead of waiting out the backoff. */
  private wake = () => {
    if (this.ws || this.blocked || !session.get()) return;
    this.attempt = 0;
    clearTimeout(this.reconnectTimer);
    this.connect();
  };

  private restart() {
    this.attempt = 0;
    this.teardown();
    this.connect();
  }

  private teardown() {
    this.generation++;
    clearTimeout(this.reconnectTimer);
    clearInterval(this.pingTimer);
    clearTimeout(this.pongTimer);
    clearTimeout(this.expiryTimer);
    for (const t of this.calibrationTimers) clearTimeout(t);
    this.calibrationTimers = [];
    for (const [id, pending] of this.pendingRpcs) {
      clearTimeout(pending.timer);
      this.pendingRpcs.delete(id);
      pending.reject(new SocketLostError());
    }
    const ws = this.ws;
    this.ws = null;
    this.authenticated.set(false);
    if (ws) {
      ws.onopen = ws.onmessage = ws.onclose = ws.onerror = null;
      try {
        ws.close();
      } catch {
        /* already closed */
      }
    }
  }

  private connect() {
    if (this.ws || this.blocked || !session.get()) return;
    clearTimeout(this.reconnectTimer);
    const generation = ++this.generation;
    const ws = new WebSocket(this.wsUrl);
    this.ws = ws;
    ws.onopen = async () => {
      const token = await accessToken(this.forceRefresh);
      this.forceRefresh = false;
      if (generation !== this.generation) return;
      if (!token) {
        ws.close();
        return;
      }
      ws.send(JSON.stringify({ type: "auth", token }));
      const expiry = tokenExpiry(token);
      if (expiry) {
        clearTimeout(this.expiryTimer);
        this.expiryTimer = setTimeout(() => {
          if (generation === this.generation) this.restart();
        }, Math.max(30_000, expiry - Date.now() - TOKEN_REFRESH_LEAD_MS));
      }
    };
    ws.onmessage = (event) => {
      if (generation !== this.generation) return;
      let message: ServerMessage;
      try {
        message = JSON.parse(String(event.data)) as ServerMessage;
      } catch {
        return;
      }
      this.handle(message, ws);
    };
    ws.onclose = () => {
      if (generation !== this.generation) return;
      this.teardown();
      this.scheduleReconnect();
    };
    ws.onerror = () => {
      /* onclose follows */
    };
  }

  private scheduleReconnect() {
    if (this.blocked || !session.get()) return;
    const delay = Math.min(MAX_BACKOFF_MS, 500 * 2 ** this.attempt) * (0.75 + Math.random() * 0.5);
    this.attempt++;
    clearTimeout(this.reconnectTimer);
    this.reconnectTimer = setTimeout(() => this.connect(), delay);
  }

  private handle(message: ServerMessage, ws: WebSocket) {
    switch (message.type) {
      case "auth_ok":
        this.attempt = 0;
        // Resubscribe first: listeners of `authenticated` may add new subscriptions that send themselves.
        for (const [id, sub] of this.subs) this.send({ type: "subscribe", id, fn: sub.fn, args: sub.args });
        this.authenticated.set(true);
        clearInterval(this.pingTimer);
        this.pingTimer = setInterval(() => this.ping(ws), PING_EVERY_MS);
        for (const t of this.calibrationTimers) clearTimeout(t);
        this.calibrationTimers = Array.from({ length: CALIBRATION_PINGS }, (_, i) =>
          setTimeout(() => this.ping(ws), i * CALIBRATION_GAP_MS),
        );
        break;
      case "auth_error":
        if (message.code === PHONE_REQUIRED) {
          // Nothing to retry until the phone is linked (authChanged restarts the connection).
          this.blocked = true;
          requirePhoneVerification();
        } else {
          this.forceRefresh = true;
        }
        ws.close();
        break;
      case "update":
        this.subs.get(message.id)?.onValue(message.value);
        break;
      case "sub_error": {
        const sub = this.subs.get(message.id);
        this.subs.delete(message.id);
        if (message.code === PHONE_REQUIRED) requirePhoneVerification();
        sub?.onError?.(new ApiError(message.error ?? "Live update failed.", 0, message.code));
        break;
      }
      case "pong":
        clearTimeout(this.pongTimer);
        if (typeof message.serverNow === "number") this.sampleClock(message.serverNow, message.clientTs);
        break;
      case "rpc_ok":
      case "rpc_error": {
        const pending = this.pendingRpcs.get(message.id);
        if (!pending) break;
        this.pendingRpcs.delete(message.id);
        clearTimeout(pending.timer);
        if (message.type === "rpc_ok") pending.resolve(message.value);
        else {
          if (message.code === PHONE_REQUIRED) requirePhoneVerification();
          pending.reject(new ApiError(message.error ?? "Request failed.", 0, message.code));
        }
        break;
      }
    }
  }

  /** NTP-style: offset = serverNow − (clientTs + rtt/2); keep the lowest-RTT sample from the last minute. */
  private sampleClock(serverNow: number, clientTs?: number) {
    const now = Date.now();
    const sent = typeof clientTs === "number" && clientTs <= now ? clientTs : null;
    const rtt = sent === null ? Number.MAX_SAFE_INTEGER : now - sent;
    const offset = sent === null ? serverNow - now : serverNow - (sent + rtt / 2);
    this.clockSamples = [...this.clockSamples.filter((s) => now - s.at < CLOCK_SAMPLE_WINDOW_MS), { rtt, offset, at: now }];
    const best = this.clockSamples.reduce((a, b) => (b.rtt < a.rtt ? b : a));
    this.clockCalibrated = this.clockCalibrated || sent !== null;
    this.clockOffset.set(Math.round(best.offset));
  }

  private ping(ws: WebSocket) {
    if (ws !== this.ws || ws.readyState !== WebSocket.OPEN) return;
    this.send({ type: "ping", clientTs: Date.now() });
    clearTimeout(this.pongTimer);
    // A silent socket is a dead socket: drop it and reconnect.
    this.pongTimer = setTimeout(() => {
      if (ws === this.ws) ws.close();
    }, PONG_TIMEOUT_MS);
  }

  private send(message: Record<string, unknown>) {
    if (this.ws?.readyState === WebSocket.OPEN) this.ws.send(JSON.stringify(message));
  }
}

/** The socket closed before an `rpc` frame was answered; the call is safe to retry over HTTP. */
class SocketLostError extends Error {}

export const client = new StreamyClient(API_URL, WS_URL);
client.start();

/** True once the backend has accepted the current token. */
export const authenticated = client.authenticated;

// Signing out: drop this browser from the account's device list while the old token still works.
onBeforeSignOut(() => client.mutation(api.devices.remove, { deviceId: deviceId() }));

// MARK: This browser as a device

const DEVICE_KEY = "streamy.deviceId";

export function deviceId(): string {
  let id = readString(DEVICE_KEY);
  if (!id) {
    id = uuid();
    writeString(DEVICE_KEY, id);
  }
  return id;
}

export function browserName(): string {
  const ua = navigator.userAgent;
  const browser = /Edg\//.test(ua) ? "Edge" : /Firefox\//.test(ua) ? "Firefox" : /Chrome\//.test(ua) ? "Chrome" : /Safari\//.test(ua) ? "Safari" : "Browser";
  const os = /iPhone|iPad/.test(ua) ? "iOS" : /Mac OS X/.test(ua) ? "macOS" : /Android/.test(ua) ? "Android" : /Windows/.test(ua) ? "Windows" : /Linux/.test(ua) ? "Linux" : "Web";
  return `${browser} on ${os}`;
}

authenticated.subscribe(() => {
  if (!authenticated.get()) return;
  const user = session.get()?.user;
  void client.mutation(api.users.store, { email: user?.email, name: user?.name ?? undefined }).catch(() => {});
  void client
    .mutation(api.devices.register, { deviceId: deviceId(), name: `Streamy Web · ${browserName()}`, model: browserName(), platform: "web" })
    .catch(() => {});
});

/** Runs a subscription only while signed in, re-subscribing after each sign-in. */
export function whileAuthenticated(start: () => () => void): () => void {
  let stop: (() => void) | null = null;
  const sync = () => {
    if (authenticated.get() && !stop) stop = start();
    else if (!authenticated.get() && stop) {
      stop();
      stop = null;
    }
  };
  sync();
  const unsubscribe = authenticated.subscribe(sync);
  return () => {
    unsubscribe();
    stop?.();
  };
}

export function errorMessage(error: unknown): string {
  return (error instanceof Error ? error.message : String(error)).trim();
}

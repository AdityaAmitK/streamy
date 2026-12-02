import { ConvexClient } from "convex/browser";
import { makeFunctionReference, type FunctionReference } from "convex/server";
import { accessToken, session, type Session } from "./auth";
import { CONVEX_URL } from "./config";
import { Store } from "./store";
import { readString, uuid, writeString } from "./storage";

/* eslint-disable @typescript-eslint/no-explicit-any */
type Args = Record<string, any>;
const q = <R = any>(name: string) => makeFunctionReference<"query", Args, R>(name) as FunctionReference<"query", "public", Args, R>;
const m = <R = any>(name: string) => makeFunctionReference<"mutation", Args, R>(name) as FunctionReference<"mutation", "public", Args, R>;
const a = <R = any>(name: string) => makeFunctionReference<"action", Args, R>(name) as FunctionReference<"action", "public", Args, R>;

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

export const convex = new ConvexClient(CONVEX_URL, { unsavedChangesWarning: false });

/** True once Convex has accepted the current token. */
export const authenticated = new Store(false);

function applyAuth(current: Session | null) {
  authenticated.set(false);
  if (current) {
    convex.setAuth(
      ({ forceRefreshToken }) => accessToken(forceRefreshToken),
      (isAuthenticated) => authenticated.set(isAuthenticated),
    );
  } else {
    convex.client.clearAuth();
  }
}

let lastUserId = session.get()?.user.id ?? null;
applyAuth(session.get());
session.subscribe(() => {
  const userId = session.get()?.user.id ?? null;
  if (userId === lastUserId) return;
  const previous = lastUserId;
  lastUserId = userId;
  // Signing out: drop this browser from the account's device list while the old token still works.
  if (!userId && previous) void convex.mutation(api.devices.remove, { deviceId: deviceId() }).catch(() => {});
  applyAuth(session.get());
});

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
  void convex.mutation(api.users.store, { email: user?.email, name: user?.name ?? undefined }).catch(() => {});
  void convex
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
  const text = error instanceof Error ? error.message : String(error);
  // Convex wraps thrown errors as "[CONVEX M(fn)] [Request ID: …] Server Error\nUncaught Error: message …".
  const uncaught = text.match(/Uncaught (?:Convex)?Error:\s*(.+?)(?:\n|\s+at\s|$)/);
  return (uncaught?.[1] ?? text).trim();
}

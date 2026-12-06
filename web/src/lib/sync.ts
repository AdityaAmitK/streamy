import { currentSessionEpoch, session } from "./auth";
import { api, client, errorMessage, whileAuthenticated, type SyncChange } from "./client";
import { country, favoriteTeams, liveSportsEnabled, onboardedAccounts, onboardingCompleted, parseServiceIds, serviceOrder, signInDeferred, visibleServices } from "./prefs";
import { Store } from "./store";
import { readJSON, uuid, writeJSON, writeString } from "./storage";

/** Matches `FavoriteItem` in the Mac and iOS apps (ISO 8601 dates without fractional seconds). */
export interface WatchlistItem {
  id: string;
  title: string;
  service: string;
  url: string;
  dateAdded: string;
  artwork?: string;
  watchedAt?: string;
  modifiedAt?: string;
}

/** Matches `PlaybackItem` in the apps. `updatedAt` is seconds since 1 Jan 2001 (Swift's default date encoding). */
export interface HistoryItem {
  service: string;
  url: string;
  title: string;
  artwork?: string;
  position: number;
  duration: number;
  updatedAt: number;
  completed: boolean;
}

const WATCHLIST = "WatchlistItem";
const HISTORY = "HistoryItem";
/** The account's synced settings, one row in the format of `SyncedSettings.swift`. */
const SETTINGS = "Settings";
const SETTINGS_ID = "settings";
const SEP = "\u001f";
const SWIFT_EPOCH = 978_307_200;

interface Row {
  type: string;
  itemId: string;
  data: string;
  modified: number;
}

type Rows = Record<string, Row>;

export interface Library {
  watchlist: WatchlistItem[];
  history: HistoryItem[];
  status: "local" | "loading" | "synced" | "offline" | "error";
  message?: string;
}

export const library = new Store<Library>({ watchlist: [], history: [], status: "local" });

export const isoDate = (ms = Date.now()) => new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");
export const historyDate = (item: HistoryItem) => (item.updatedAt + SWIFT_EPOCH) * 1000;
export const historyId = (item: Pick<HistoryItem, "service" | "url">) => `${item.service}:${item.url}`;
export const historyProgress = (item: HistoryItem) => (item.duration > 30 ? Math.min(item.position / item.duration, 1) : 0);
export const isInProgress = (item: HistoryItem) => {
  if (item.completed) return false;
  const progress = historyProgress(item);
  return item.duration > 30 ? progress > 0.01 && progress < 0.96 : item.position > 60;
};

// MARK: Owner state

let owner = "anon";
let rows: Rows = {};
let pending: string[] = [];
let pendingTimes: Record<string, number> = {};
let deletedTimes: Record<string, number> = {};
let cursor = 0;
let editedDuringPush = new Set<string>();

const key = (type: string, itemId: string) => `${type}${SEP}${itemId}`;
const rowsKey = () => `streamy.library.${owner}`;
const pendingKey = () => `streamy.pending.${owner}`;
const pendingTimesKey = () => `streamy.pendingTimes.${owner}`;
const deletedTimesKey = () => `streamy.deletedTimes.${owner}`;
const cursorKey = () => `streamy.cursor.${owner}`;

function mergeFromDisk(superseded?: Map<string, number>) {
  const diskRows = readJSON<Rows>(rowsKey(), {});
  const diskPending = readJSON<string[]>(pendingKey(), []);
  const diskTimes = readJSON<Record<string, number>>(pendingTimesKey(), {});
  const allPending = new Set([...pending, ...diskPending]);
  // Only bring in unsent pending edits from other tabs (never copy non-pending rows back, which would resurrect server deletes).
  for (const k of [...allPending]) {
    const serverTime = superseded?.get(k) ?? 0;
    const diskTime = diskTimes[k] ?? diskRows[k]?.modified ?? 0;
    if (serverTime > 0 && serverTime >= diskTime) {
      allPending.delete(k);
      delete pendingTimes[k];
      continue;
    }
    const localTime = pendingTimes[k] ?? rows[k]?.modified ?? 0;
    if (diskTime > localTime) {
      if (diskRows[k]) rows[k] = diskRows[k];
      else delete rows[k];
      pendingTimes[k] = diskTime;
      if (pushing) editedDuringPush.add(k);
    }
  }
  pending = [...allPending];
}

function persist(superseded?: Map<string, number>) {
  mergeFromDisk(superseded);
  writeJSON(rowsKey(), rows);
  writeJSON(pendingKey(), pending);
  writeJSON(pendingTimesKey(), pendingTimes);
  writeJSON(deletedTimesKey(), deletedTimes);
  if (owner !== "anon") writeJSON(cursorKey(), cursor);
}

function parse<T>(data: string): T | null {
  try {
    return JSON.parse(data) as T;
  } catch {
    return null;
  }
}

function publish(status?: Library["status"], message?: string) {
  const watchlist: WatchlistItem[] = [];
  const history: HistoryItem[] = [];
  for (const row of Object.values(rows)) {
    if (row.type === WATCHLIST) {
      const item = parse<WatchlistItem>(row.data);
      if (item?.url) watchlist.push(item);
    } else if (row.type === HISTORY) {
      const item = parse<HistoryItem>(row.data);
      if (item?.url) history.push(item);
    }
  }
  watchlist.sort((a, b) => Date.parse(b.dateAdded) - Date.parse(a.dateAdded));
  history.sort((a, b) => b.updatedAt - a.updatedAt);
  library.set((prev) => ({ watchlist, history, status: status ?? prev.status, message: status ? message : prev.message }));
}

function load(nextOwner: string) {
  owner = nextOwner;
  rows = readJSON<Rows>(rowsKey(), {});
  pending = readJSON<string[]>(pendingKey(), []);
  pendingTimes = readJSON<Record<string, number>>(pendingTimesKey(), {});
  deletedTimes = readJSON<Record<string, number>>(deletedTimesKey(), {});
  cursor = owner === "anon" ? 0 : readJSON<number>(cursorKey(), 0);
  publish(owner === "anon" ? "local" : "loading");
  if (owner !== "anon") applySettings(rows[key(SETTINGS, SETTINGS_ID)]);
}

// MARK: Pulling

function apply(page: SyncChange[]) {
  const superseded = new Map<string, number>();
  for (const change of page) {
    if (change.type !== WATCHLIST && change.type !== HISTORY && !(change.type === SETTINGS && change.itemId === SETTINGS_ID)) {
      cursor = Math.max(cursor, change.seq);
      continue;
    }
    const k = key(change.type, change.itemId);
    const local = rows[k];
    const pendingTime = pending.includes(k) ? (pendingTimes[k] ?? 0) : 0;
    // A newer local edit or queued offline deletion stays until superseded or uploaded.
    if (pendingTime > 0 && pendingTime >= change.modified - 0.5) {
      cursor = Math.max(cursor, change.seq);
      continue;
    }
    if (local && local.modified >= change.modified - 0.5) {
      cursor = Math.max(cursor, change.seq);
      continue;
    }
    if (change.deleted) {
      delete rows[k];
      deletedTimes[k] = Math.max(deletedTimes[k] ?? 0, change.modified);
    } else {
      rows[k] = { type: change.type, itemId: change.itemId, data: change.data, modified: change.modified };
      if ((deletedTimes[k] ?? 0) < change.modified) delete deletedTimes[k];
    }
    superseded.set(k, Math.max(superseded.get(k) ?? 0, change.modified));
    if (pendingTime > 0 && change.modified > pendingTime) {
      pending = pending.filter((entry) => entry !== k);
      delete pendingTimes[k];
    }
    cursor = Math.max(cursor, change.seq);
  }
  persist(superseded);
  const settingsKey = key(SETTINGS, SETTINGS_ID);
  if (superseded.has(settingsKey)) applySettings(rows[settingsKey]);
  const done = page.length < 200;
  publish(done ? "synced" : "loading");
  if (done) adoptLocalOnboardingIfNeeded();
}

let stopFeed: (() => void) | null = null;

function subscribe() {
  stopFeed?.();
  const since = cursor;
  const feedOwner = owner;
  const feedEpoch = currentSessionEpoch();
  const stale = () => owner !== feedOwner || currentSessionEpoch() !== feedEpoch;
  const sub = client.onUpdate(
    api.sync.changes,
    { since },
    (page) => {
      // A page for an account that is no longer signed in never touches the current library.
      if (stale()) return;
      if (!page.length) {
        publish("synced");
        adoptLocalOnboardingIfNeeded();
        return;
      }
      apply(page);
      if (cursor !== since) queueMicrotask(subscribe);
    },
    (error) => {
      if (stale()) return;
      publish("error", errorMessage(error));
      setTimeout(() => {
        if (!stale()) subscribe();
      }, 10_000);
    },
  );
  stopFeed = () => sub();
}

// MARK: Pushing

let pushTimer: ReturnType<typeof setTimeout> | undefined;
let pushing = false;

function schedulePush(delay = 600) {
  if (owner === "anon") return;
  clearTimeout(pushTimer);
  pushTimer = setTimeout(() => void push(), delay);
}

async function push() {
  if (owner === "anon" || pushing || !pending.length) return;
  pushing = true;
  editedDuringPush = new Set();
  // Everything below belongs to this account and session; if either changes mid-flight, stop and leave the queue alone.
  const accountId = owner;
  const epoch = currentSessionEpoch();
  const switched = () => owner !== accountId || currentSessionEpoch() !== epoch;
  const queue = [...pending];
  const sentTimes = new Map<string, number>();
  const items = queue.map((k) => {
    const [type, itemId] = k.split(SEP);
    const row = rows[k];
    const modified = row ? row.modified : (pendingTimes[k] ?? Date.now());
    sentTimes.set(k, modified);
    return row
      ? { type, itemId, data: row.data, deleted: false, modified }
      : { type, itemId, data: "", deleted: true, modified };
  });
  let failed = false;
  try {
    for (let start = 0; start < items.length; start += 100) {
      if (switched()) return;
      await client.mutation(api.sync.push, { items: items.slice(start, start + 100) });
    }
    if (switched()) return;
    // Re-read shared storage before clearing so edits saved by another tab whose storage event hasn't fired yet are never lost.
    mergeFromDisk();
    // Clear only the exact revision acknowledged by the server; preserve newer edits from this or another tab.
    pending = pending.filter((k) => {
      if (!sentTimes.has(k)) return true;
      if (editedDuringPush.has(k)) return true;
      const latest = pendingTimes[k] ?? rows[k]?.modified ?? 0;
      return latest > (sentTimes.get(k) ?? 0);
    });
    for (const [k, sentAt] of sentTimes) {
      const latest = pendingTimes[k] ?? rows[k]?.modified ?? 0;
      if (!editedDuringPush.has(k) && latest <= sentAt) delete pendingTimes[k];
    }
    writeJSON(rowsKey(), rows);
    writeJSON(pendingKey(), pending);
    writeJSON(pendingTimesKey(), pendingTimes);
    if (owner !== "anon") writeJSON(cursorKey(), cursor);
    if (library.get().status !== "synced") publish("synced");
  } catch (error) {
    if (switched()) return;
    failed = true;
    publish(navigator.onLine ? "error" : "offline", `Couldn’t save changes: ${errorMessage(error)}`);
    schedulePush(30_000);
  } finally {
    pushing = false;
    if (!failed && pending.length) schedulePush();
  }
}

function edit(type: string, itemId: string, data: unknown | null) {
  const k = key(type, itemId);
  const now = Date.now();
  if (data === null) delete rows[k];
  else rows[k] = { type, itemId, data: JSON.stringify(data), modified: now };
  if (!pending.includes(k)) pending.push(k);
  pendingTimes[k] = now;
  if (pushing) editedDuringPush.add(k);
  persist();
  publish();
  schedulePush();
}

// MARK: Public edits

export function findInWatchlist(url: string): WatchlistItem | undefined {
  return library.get().watchlist.find((item) => item.url === url);
}

export function addToWatchlist(entry: { title: string; service: string; url: string; artwork?: string }): boolean {
  if (findInWatchlist(entry.url)) return false;
  const now = isoDate();
  const item: WatchlistItem = { id: uuid(), title: entry.title, service: entry.service, url: entry.url, dateAdded: now, modifiedAt: now };
  if (entry.artwork) item.artwork = entry.artwork;
  edit(WATCHLIST, item.id, item);
  return true;
}

export function removeFromWatchlist(id: string) {
  edit(WATCHLIST, id, null);
}

export function setWatched(item: WatchlistItem, watched: boolean) {
  const next: WatchlistItem = { ...item, modifiedAt: isoDate() };
  if (watched) next.watchedAt = isoDate();
  else delete next.watchedAt;
  edit(WATCHLIST, item.id, next);
}

export function removeFromHistory(item: HistoryItem) {
  edit(HISTORY, historyId(item), null);
}

/** Records something watched in a web watch party so it shows up on every device. */
export function recordHistory(entry: { service: string; url: string; title: string; artwork?: string; position: number; duration: number }) {
  const id = historyId(entry);
  const existing = library.get().history.find((h) => historyId(h) === id);
  const item: HistoryItem = {
    service: entry.service,
    url: entry.url,
    title: entry.title || existing?.title || entry.url,
    position: Math.max(0, entry.position),
    duration: Math.max(0, entry.duration),
    updatedAt: Date.now() / 1000 - SWIFT_EPOCH,
    completed: entry.duration > 30 && entry.position / entry.duration > 0.95,
  };
  const artwork = entry.artwork ?? existing?.artwork;
  if (artwork) item.artwork = artwork;
  edit(HISTORY, id, item);
}

// MARK: Settings

/** Matches `SyncedSettings.Snapshot`: keys this client doesn't know (languages, sports, filters) ride along untouched. */
interface SettingsSnapshot {
  strings?: Record<string, string>;
  bools?: Record<string, boolean>;
}

let applyingSettings = false;
let settingsQueued = false;

const sortedRecord = <T>(record: Record<string, T>) => Object.fromEntries(Object.entries(record).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));

/** Brings the account's settings into this browser. Settings are never deleted, so a missing row changes nothing. */
function applySettings(row: Row | undefined) {
  const snapshot = row ? parse<SettingsSnapshot>(row.data) : null;
  if (!snapshot) return;
  const strings = snapshot.strings ?? {};
  const bools = snapshot.bools ?? {};
  applyingSettings = true;
  try {
    const code = strings.catalogCountry?.trim().toUpperCase();
    if (code && /^[A-Z]{2}$/.test(code)) {
      country.set(code);
      writeString("streamy.country", code);
    }
    visibleServices.set(strings.visibleServices != null ? parseServiceIds(strings.visibleServices) : null);
    serviceOrder.set(strings.serviceOrder != null ? parseServiceIds(strings.serviceOrder) : null);
    onboardedAccounts.set((strings.onboardedAccounts ?? "").split(",").filter(Boolean));
    onboardingCompleted.set(bools.onboardingCompleted ?? false);
    if (bools.homeShowsLiveSports != null) liveSportsEnabled.set(bools.homeShowsLiveSports);
    if (strings.favoriteSportsTeams != null) favoriteTeams.set(strings.favoriteSportsTeams.split(",").filter(Boolean));
  } finally {
    applyingSettings = false;
  }
}

/**
 * If the user completed onboarding while signed out ("Sign up later") and later signs in to a brand-new account
 * that hasn't been onboarded on another device, adopt their localStorage preferences directly and sync them.
 */
function adoptLocalOnboardingIfNeeded() {
  if (owner === "anon") return;
  if (onboardedAccounts.get().includes(owner)) return;
  const visible = visibleServices.get();
  if (!onboardingCompleted.get() || !visible || !visible.length) return;
  onboardedAccounts.set((prev) => (prev.includes(owner) ? prev : [...prev, owner]));
  signInDeferred.set(false);
  pushSettings();
}

/** Uploads this browser's settings on top of the last known account snapshot, so other devices' keys survive. */
function pushSettings() {
  settingsQueued = false;
  if (owner === "anon") return;
  const k = key(SETTINGS, SETTINGS_ID);
  // Until the account's own settings arrive, an upload would replace them; try again once the first page lands.
  if (!rows[k] && library.get().status === "loading") {
    settingsQueued = true;
    setTimeout(pushSettings, 1500);
    return;
  }
  const base = (rows[k] && parse<SettingsSnapshot>(rows[k].data)) || {};
  const strings: Record<string, string> = { ...(base.strings ?? {}) };
  const bools: Record<string, boolean> = { ...(base.bools ?? {}) };
  strings.catalogCountry = country.get();
  const visible = visibleServices.get();
  const order = serviceOrder.get();
  if (visible) strings.visibleServices = visible.join(",");
  else delete strings.visibleServices;
  if (order) strings.serviceOrder = order.join(",");
  else delete strings.serviceOrder;
  strings.onboardedAccounts = onboardedAccounts.get().join(",");
  strings.favoriteSportsTeams = favoriteTeams.get().join(",");
  bools.onboardingCompleted = onboardingCompleted.get();
  bools.homeShowsLiveSports = liveSportsEnabled.get();
  const next = { bools: sortedRecord(bools), strings: sortedRecord(strings) };
  if (rows[k] && JSON.stringify(next) === rows[k].data) return;
  edit(SETTINGS, SETTINGS_ID, next);
}

/** A local settings change (not one that just arrived from the account) uploads once, after related edits settle. */
function noteSettingsChange() {
  if (applyingSettings || settingsQueued) return;
  settingsQueued = true;
  queueMicrotask(pushSettings);
}

// MARK: Owner switching

function switchOwner() {
  const current = session.get();
  const nextOwner = current ? current.user.id : "anon";
  if (nextOwner === owner && (owner !== "anon" || Object.keys(rows).length || pending.length)) return;
  const anonRows = owner === "anon" ? rows : readJSON<Rows>("streamy.library.anon", {});
  load(nextOwner);
  if (nextOwner !== "anon") {
    // Things saved before signing in join the account.
    const anonKeys = Object.keys(anonRows);
    if (anonKeys.length) {
      for (const k of anonKeys) {
        if (!rows[k]) rows[k] = anonRows[k];
        if (!pending.includes(k)) pending.push(k);
      }
      writeJSON("streamy.library.anon", null);
      writeJSON("streamy.pending.anon", null);
      writeJSON("streamy.pendingTimes.anon", null);
      persist();
      publish();
    }
  }
}

export function startSync(): () => void {
  load(session.get()?.user.id ?? "anon");
  switchOwner();
  const unsubscribeSession = session.subscribe(switchOwner);
  const settingsStores = [country, visibleServices, serviceOrder, onboardedAccounts, onboardingCompleted, liveSportsEnabled, favoriteTeams];
  const unsubscribeSettings = settingsStores.map((store) => store.subscribe(noteSettingsChange));
  const stop = whileAuthenticated(() => {
    subscribe();
    schedulePush(0);
    return () => {
      stopFeed?.();
      stopFeed = null;
    };
  });
  const onOnline = () => schedulePush(0);
  window.addEventListener("online", onOnline);
  // Another tab edited the same library: merge rows and pending queues with newest-timestamp wins.
  const onStorage = (event: StorageEvent) => {
    if (event.key === rowsKey() || event.key === pendingKey() || event.key === pendingTimesKey()) {
      const otherRows = readJSON<Rows>(rowsKey(), {});
      const otherPending = readJSON<string[]>(pendingKey(), []);
      const otherTimes = readJSON<Record<string, number>>(pendingTimesKey(), {});
      const mergedKeys = new Set([...pending, ...otherPending]);
      let addedOrUpdatedPending = false;
      for (const k of mergedKeys) {
        const localTime = pendingTimes[k] ?? rows[k]?.modified ?? 0;
        const remoteTime = otherTimes[k] ?? otherRows[k]?.modified ?? 0;
        if (remoteTime >= localTime && (!pending.includes(k) || remoteTime > localTime)) {
          if (otherRows[k]) rows[k] = otherRows[k];
          else delete rows[k];
          pendingTimes[k] = remoteTime || localTime;
          if (pushing) editedDuringPush.add(k);
          addedOrUpdatedPending = true;
        }
      }
      const diskDeleted = readJSON<Record<string, number>>(deletedTimesKey(), {});
      for (const [k, t] of Object.entries(diskDeleted)) {
        deletedTimes[k] = Math.max(deletedTimes[k] ?? 0, t);
      }
      for (const [k, row] of Object.entries(otherRows)) {
        if ((deletedTimes[k] ?? 0) >= row.modified) continue;
        if (!mergedKeys.has(k) && (!rows[k] || row.modified >= rows[k].modified)) rows[k] = row;
      }
      pending = [...mergedKeys];
      publish();
      if (addedOrUpdatedPending && pending.length) schedulePush();
    }
  };
  window.addEventListener("storage", onStorage);
  return () => {
    unsubscribeSession();
    for (const unsubscribe of unsubscribeSettings) unsubscribe();
    stop();
    window.removeEventListener("online", onOnline);
    window.removeEventListener("storage", onStorage);
  };
}

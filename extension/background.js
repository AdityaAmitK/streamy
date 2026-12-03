// Streamy Watch Party Sync — MV3 Background Service Worker
// Routes playback state and sync commands between the Streamy Watch Party tab and the synced OTT tab.
// The session lives in chrome.storage.session (needs the "storage" permission) so it survives the
// worker being suspended after ~30s idle.

const SESSION_KEY = "streamyPartySession";
const FRAME_STALE_MS = 5000;
const WORKER_STARTED_AT = Date.now();

// Hosts that belong to the same streaming service (redirects between them keep the tab attached).
const SERVICE_GROUPS = [
  ["netflix.com"],
  ["primevideo.com", "amazon.in", "amazon.com", "amazon.co.uk", "amazon.de", "amazon.co.jp"],
  ["hotstar.com", "jiohotstar.com"],
  ["sonyliv.com"],
  ["zee5.com"],
  ["fancode.com"],
  ["youtube.com", "youtu.be"],
];

// In-memory only: last report per frame ("tabId:frameId" -> { at, hasVideo }). Lost on worker restart,
// which WORKER_STARTED_AT compensates for with a grace window.
const frameSeen = new Map();

// Every session state transition (register, open, leave, tab navigation/close, attach, frame lock, episode
// binding) runs through this chain, one at a time, so a slow transition can never write back a stale copy
// over a newer one. Locked sections must never wait on another locked section.
let sessionLock = Promise.resolve();
function withSessionLock(fn) {
  const run = sessionLock.then(fn, fn);
  sessionLock = run.catch(() => {});
  return run;
}

// Applies `mutate` to the latest session under the lock, only while it is still generation `gen`.
// Resolves to mutate's result, or null when the session ended or was replaced meanwhile.
function commitSession(gen, mutate) {
  return withSessionLock(async () => {
    const latest = await getSession();
    if (!latest || latest.sessionGen !== gen) return null;
    return mutate(latest);
  });
}

async function getSession() {
  try {
    const res = await chrome.storage?.session?.get(SESSION_KEY);
    if (res && res[SESSION_KEY]) return res[SESSION_KEY];
  } catch (_) {}
  return globalThis.__streamySession || null;
}

async function setSession(session) {
  globalThis.__streamySession = session;
  try {
    if (session) await chrome.storage?.session?.set({ [SESSION_KEY]: session });
    else await chrome.storage?.session?.remove(SESSION_KEY);
  } catch (_) {}
}

function hostOf(url) {
  try {
    return new URL(url).hostname.replace(/^www\./, "").toLowerCase();
  } catch (_) {
    return "";
  }
}

function hostMatches(host, domain) {
  return host === domain || host.endsWith("." + domain);
}

function serviceOf(url) {
  const host = hostOf(url);
  if (!host) return "";
  const group = SERVICE_GROUPS.find((g) => g.some((d) => hostMatches(host, d)));
  return group ? group[0] : host;
}

function sameService(urlA, urlB) {
  const a = serviceOf(urlA);
  return !!a && a === serviceOf(urlB);
}

// Same service and the same title page (path, plus YouTube's ?v=). A bare homepage never counts.
function sameMedia(urlA, urlB) {
  if (!sameService(urlA, urlB)) return false;
  try {
    const a = new URL(urlA);
    const b = new URL(urlB);
    const pa = a.pathname.replace(/\/+$/, "");
    const pb = b.pathname.replace(/\/+$/, "");
    if (!pa || pa !== pb) return false;
    const va = a.searchParams.get("v");
    const vb = b.searchParams.get("v");
    return !va || !vb || va === vb;
  } catch (_) {
    return false;
  }
}

// Canonical title identity per provider, so a tab still on an old episode of the same service is never
// mistaken for the room's current title. Netflix/JioHotstar keys carry a kind ("title"/"watch",
// "page"/"watch") because a title page and its playback page use different ids; keys of different
// kinds are not compared.
function mediaKeyForUrl(url) {
  let u;
  try {
    u = new URL(url);
  } catch (_) {
    return "";
  }
  const service = serviceOf(url);
  const path = u.pathname.replace(/\/{2,}/g, "/").replace(/\/+$/, "");
  let m;
  switch (service) {
    case "youtube.com": {
      const host = hostOf(url);
      if (hostMatches(host, "youtu.be")) {
        m = path.match(/^\/([\w-]{6,})/);
        return m ? `youtube:${m[1]}` : "";
      }
      const v = u.searchParams.get("v");
      if (v) return `youtube:${v}`;
      m = path.match(/^\/(?:shorts|live|embed)\/([\w-]{6,})/);
      return m ? `youtube:${m[1]}` : "";
    }
    case "netflix.com": {
      m = path.match(/\/watch\/(\d+)/);
      if (m) return `netflix:watch:${m[1]}`;
      m = path.match(/\/title\/(\d+)/);
      if (m) return `netflix:title:${m[1]}`;
      const jbv = u.searchParams.get("jbv");
      return jbv && /^\d+$/.test(jbv) ? `netflix:title:${jbv}` : "";
    }
    case "primevideo.com": {
      m = path.match(/\/(?:gp\/video\/)?detail\/(?:[^/]+\/)?([A-Z0-9]{10,})(?:\/|$)/i) || path.match(/\/dp\/([A-Z0-9]{10})(?:\/|$)/i);
      return m ? `prime:${m[1].toUpperCase()}` : "";
    }
    case "hotstar.com": {
      const parts = path.split("/").filter(Boolean);
      const watch = parts[parts.length - 1]?.toLowerCase() === "watch";
      if (watch) parts.pop();
      const id = [...parts].reverse().find((p) => /^\d{6,}$/.test(p)) || (parts.length > 2 ? parts[parts.length - 1] : "");
      return id ? `hotstar:${watch ? "watch" : "page"}:${id.toLowerCase()}` : "";
    }
    case "sonyliv.com":
    case "zee5.com":
    case "fancode.com": {
      const norm = path.toLowerCase();
      return norm ? `${service.replace(/\.com$/, "")}:${norm}` : "";
    }
    default:
      return "";
  }
}

function mediaKindOf(key) {
  const i = key.lastIndexOf(":");
  return i > 0 ? key.slice(0, i) : key;
}


function isWatchKey(key) {
  return mediaKindOf(key).endsWith(":watch");
}

// Validates the tab's URL against the room's title on every command, report and navigation.
// Returns { ok: true, arm? } or { ok: false, advance? } (the tab is on a different title/episode of the same
// service). `advance` is an episode key: the room registered a title page (/title/<id>) and the attached tab went
// from that page straight to an episode (/watch/<ep>). It stays blocked like any other mismatch, but is reported as
// `advanced` so the host's room publishes that exact episode URL and everyone syncs on the same episode ID.
// `arm` is the attached tab id when it is on the room's title page: only that tab's next navigation may advance to
// an episode, so an unrelated, already-open /watch/ tab is never taken for the title.
// A URL without a comparable key (home, browse, search) is never a mismatch.
function checkMedia(session, url, tabId) {
  if (!session?.mediaKey || !url) return { ok: true };
  const key = mediaKeyForUrl(url);
  if (!key) return { ok: true };
  const attachedTab = typeof tabId === "number" && tabId === session.mediaTabId;
  if (key === session.mediaKey) return attachedTab && !isWatchKey(key) ? { ok: true, arm: tabId } : { ok: true };
  if (session.boundWatchKey) {
    if (key === session.boundWatchKey) return { ok: true };
    if (mediaKindOf(key) === mediaKindOf(session.boundWatchKey)) return { ok: false };
  }
  if (mediaKindOf(key) === mediaKindOf(session.mediaKey)) return { ok: false };
  if (isWatchKey(key) && !isWatchKey(session.mediaKey)) {
    // Still on the episode of the room's previous title: not this title's playback.
    if (key === session.staleWatchKey) return { ok: false };
    if (!session.boundWatchKey && attachedTab && (session.titleTabId === tabId || session.titleAdvanceKey === key)) {
      return { ok: false, advance: key };
    }
    return { ok: false };
  }
  return { ok: true };
}

// Applies a checkMedia result's title-page arming, or the episode it advanced to (which disarms the title page), to
// `session` (a new object when changed).
function applyCheck(session, check) {
  let next = session;
  if (check.arm != null && next.titleTabId !== check.arm) next = { ...next, titleTabId: check.arm };
  if (check.advance && (next.titleAdvanceKey !== check.advance || next.titleTabId != null)) {
    next = { ...next, titleTabId: null, titleAdvanceKey: check.advance };
  }
  return next;
}

// The streaming tab's title without the service suffix ("Show - Netflix" -> "Show"); "" when it is only the
// service name (Netflix titles its player pages just "Netflix"), so the room never gets renamed to that.
const SERVICE_TITLE = /^(?:netflix|prime video|amazon(?:\.\w+)?(?: prime video)?|jiohotstar|disney\+ hotstar|hotstar|sony ?liv|zee5|fancode|youtube)$/i;
function cleanTabTitle(title) {
  let t = String(title || "").replace(/^\(\d+\)\s*/, "").trim();
  t = t.replace(/\s+[-|\u2013\u2014:]\s+(?:netflix|prime video|amazon(?:\.\w+)?(?: prime video)?|jiohotstar|disney\+ hotstar|hotstar|sony ?liv|zee5|fancode|youtube)$/i, "").trim();
  t = t.replace(/^watch\s+/i, "").trim();
  return SERVICE_TITLE.test(t) ? "" : t;
}

// Runs checkMedia for the attached tab's URL and records title-page arming / a title → episode advance, all under the
// lock against the latest session, so the check, the stored session and any MEDIA_MISMATCH (its expectedUrl and its
// `advanced` verdict) always describe the same session. Returns the (possibly updated) session, or null on a mismatch
// (after telling the party tab) or when the session changed title/tab/generation while waiting for the lock.
// `progress` is the off-title tab's own { currentTime, paused } when the check runs for one of its reports.
async function validateMedia(session, url, progress) {
  return withSessionLock(async () => {
    const latest = await getSession();
    if (
      !latest ||
      latest.sessionGen !== session.sessionGen ||
      latest.mediaKey !== session.mediaKey ||
      latest.mediaTabId !== session.mediaTabId
    ) {
      return null;
    }
    const check = checkMedia(latest, url, latest.mediaTabId);
    const next = applyCheck(latest, check);
    if (next !== latest) await setSession(next);
    if (!check.ok) {
      await reportMismatch(next, url, progress, !!check.advance);
      return null;
    }
    lastMismatch = null;
    return next;
  });
}

// In-memory: the last MEDIA_MISMATCH sent, so 500ms PLAYER_STATE reports don't flood the party tab.
let lastMismatch = null;
const MISMATCH_REPEAT_MS = 5000;

// In-memory: the attached tab's latest accepted PLAYER_STATE on the room's title, so a jump to another episode can be
// told apart: the player reaching the credits (auto-advance) vs. the user picking another title mid-episode.
let lastProgress = null;
const PROGRESS_FRESH_MS = 30_000;

function recordProgress(session, tabId, url, msg) {
  if (!msg.hasVideo || !Number.isFinite(msg.currentTime)) return;
  lastProgress = {
    gen: session.sessionGen,
    tabId,
    mediaKey: session.mediaKey || "",
    urlKey: mediaKeyForUrl(url || ""),
    currentTime: Number(msg.currentTime),
    duration: Number.isFinite(msg.duration) ? Number(msg.duration) : 0,
    paused: msg.paused !== false,
    ad: !!(msg.adPlaying ?? msg.ad),
    at: Date.now(),
  };
}

// The attached tab was at the end (credits) of the room's title in the last 30s, and has now moved to `key`.
function endedRecently(session, key) {
  const p = lastProgress;
  if (!p || Date.now() - p.at > PROGRESS_FRESH_MS) return false;
  if (p.gen !== session.sessionGen || p.tabId !== session.mediaTabId || p.mediaKey !== (session.mediaKey || "")) return false;
  if (p.urlKey && p.urlKey === key) return false;
  const { currentTime, duration } = p;
  // Playing the real title (no ad) inside its last 15% and its credits window (the last 3 min, or 10% of a long title):
  // a 90s clip at 0:05 never counts.
  if (p.paused || p.ad || !(duration > 60)) return false;
  return currentTime / duration >= 0.85 && duration - currentTime <= Math.max(180, 0.1 * duration);
}

// The off-title tab's own playback (from its PLAYER_STATE / MEDIA_EVENT), so the room can carry on from there. Only
// from loaded, non-ad content: a pre-roll ad or a not-yet-ready 0:00 element never counts as playing the new title.
function progressOf(msg) {
  if (!msg || !msg.hasVideo || !msg.ready || (msg.adPlaying ?? msg.ad) || !Number.isFinite(msg.currentTime)) return null;
  return { currentTime: Math.max(0, Number(msg.currentTime)), paused: msg.paused !== false };
}

// The tab moved on from the room's playback page to another one of the same kind (Netflix/JioHotstar played the next
// episode, YouTube autoplay) right after reaching the end of it: the host's room may follow it. Never for a jump made
// mid-episode (a manual title change stays behind "Use this tab's title"), for the room's previous title (a tab still
// leaving it after a title change) or for a tab that never played the room's title.
function advancedFrom(session, url) {
  const key = mediaKeyForUrl(url || "");
  if (!key || (!isWatchKey(key) && mediaKindOf(key) !== "youtube")) return false;
  if (key === session.staleWatchKey) return false;
  const playing = session.boundWatchKey || session.mediaKey || "";
  if (!playing || playing === key || mediaKindOf(playing) !== mediaKindOf(key)) return false;
  return endedRecently(session, key);
}

// `titleAdvance`: the attached tab went from the room's title page straight to an episode (always `advanced`).
async function reportMismatch(session, actualUrl, progress, titleAdvance = false) {
  const now = Date.now();
  const same =
    !!lastMismatch &&
    lastMismatch.gen === session.sessionGen &&
    lastMismatch.url === actualUrl &&
    lastMismatch.expectedUrl === session.mediaUrl;
  // A repeat is skipped unless readiness changed (first progress or ready -> unready invalidation).
  const readinessChanged = same && lastMismatch.hasProgress !== !!progress;
  if (same && now - lastMismatch.at < MISMATCH_REPEAT_MS && !readinessChanged) return;
  // Decided once per jump: repeats keep the verdict even after the 30s progress window ran out.
  const advanced = titleAdvance || (same ? lastMismatch.advanced : advancedFrom(session, actualUrl));
  lastMismatch = {
    gen: session.sessionGen,
    url: actualUrl,
    expectedUrl: session.mediaUrl,
    at: now,
    advanced,
    hasProgress: !!progress,
  };
  let actualTitle = "";
  try {
    if (typeof session.mediaTabId === "number") actualTitle = cleanTabTitle((await chrome.tabs.get(session.mediaTabId))?.title);
  } catch (_) {}
  await notifyParty(session, {
    type: "MEDIA_MISMATCH",
    expectedUrl: session.mediaUrl || "",
    actualUrl: actualUrl || "",
    actualTitle,
    advanced,
    ...(progress ? { currentTime: progress.currentTime, paused: progress.paused } : {}),
  });
}

async function tabUrlOf(tabId) {
  if (typeof tabId !== "number") return "";
  try {
    return (await chrome.tabs.get(tabId))?.url || "";
  } catch (_) {
    return "";
  }
}

// Monotonic across sessions (including after LEAVE clears storage), so a slow OPEN_MEDIA from an
// earlier session can never match a newer one.
function nextSessionGen(existing) {
  return Math.max(Date.now(), (existing?.sessionGen || 0) + 1);
}

// A new title drops the episode binding; the previous title's episode is remembered as stale so a tab
// still playing it is never bound to the new title.
function mediaFieldsFor(mediaUrl, previous) {
  const mediaKey = mediaKeyForUrl(mediaUrl);
  const prevKey = previous?.mediaKey || "";
  if (mediaKey === prevKey) {
    return {
      mediaKey,
      boundWatchKey: previous?.boundWatchKey || "",
      staleWatchKey: previous?.staleWatchKey || "",
      titleTabId: previous?.titleTabId ?? null,
      titleAdvanceKey: previous?.titleAdvanceKey || "",
    };
  }
  const staleWatchKey = previous?.boundWatchKey || (prevKey && isWatchKey(prevKey) ? prevKey : "");
  return { mediaKey, boundWatchKey: "", staleWatchKey, titleTabId: null, titleAdvanceKey: "" };
}

async function sendToTab(tabId, message, frameId) {
  if (typeof tabId !== "number") return false;
  try {
    if (typeof frameId === "number") {
      await chrome.tabs.sendMessage(tabId, message, { frameId });
    } else {
      await chrome.tabs.sendMessage(tabId, message);
    }
    return true;
  } catch (_) {
    return false;
  }
}

async function tabExists(tabId) {
  if (typeof tabId !== "number") return false;
  try {
    return !!(await chrome.tabs.get(tabId));
  } catch (_) {
    return false;
  }
}

async function notifyParty(session, payload) {
  if (!session?.partyTabId) return;
  await sendToTab(session.partyTabId, { ...payload, source: "streamy-extension" });
}

function forgetFrames(tabId) {
  for (const key of frameSeen.keys()) {
    if (key.startsWith(tabId + ":")) frameSeen.delete(key);
  }
}

async function attachMediaTab(session, tab) {
  const next = {
    ...session,
    mediaTabId: tab.id,
    mediaFrameId: null, mediaFrameDocId: null,
    mediaTitle: tab.title || "",
  };
  forgetFrames(tab.id);
  await setSession(next);
  await sendToTab(tab.id, { type: "ATTACH_PARTY", code: next.code });
  await notifyParty(next, { type: "TAB_ATTACHED", url: tab.url || next.mediaUrl, title: next.mediaTitle });
  return next;
}

async function detachMediaTab(session, reason) {
  if (!session) return session;
  if (typeof session.mediaTabId === "number") {
    await sendToTab(session.mediaTabId, { type: "DETACH_PARTY" });
    forgetFrames(session.mediaTabId);
  }
  const next = { ...session, mediaTabId: null, mediaFrameId: null, mediaFrameDocId: null, mediaTitle: "" };
  await setSession(next);
  await notifyParty(next, { type: "TAB_DETACHED", reason });
  return next;
}

// A party tab (re)claims the session. A different room, or the same room from another tab, never
// replaces the current owner silently: the old owner hears PARTY_REPLACED, and a different room's
// media tab is detached instead of being inherited.
async function claimParty(tabId, code) {
  const existing = await getSession();
  if (!existing) return null;
  const sameOwner = existing.partyTabId === tabId;
  const sameCode = existing.code === code;
  if (sameOwner && sameCode) return existing;
  if (!sameOwner && (await tabExists(existing.partyTabId))) {
    await notifyParty(existing, { type: "PARTY_REPLACED", code: existing.code, byCode: code });
  }
  if (!sameCode) {
    if (typeof existing.mediaTabId === "number") {
      await sendToTab(existing.mediaTabId, { type: "DETACH_PARTY" });
      forgetFrames(existing.mediaTabId);
    }
    return null;
  }
  return { ...existing, partyTabId: tabId };
}

function isPartyOwner(session, senderTabId) {
  return !!session && typeof senderTabId === "number" && session.partyTabId === senderTabId;
}

chrome.tabs.onRemoved.addListener((tabId) => withSessionLock(async () => {
  forgetFrames(tabId);
  const session = await getSession();
  if (!session) return;
  if (tabId === session.partyTabId) {
    if (typeof session.mediaTabId === "number") {
      await sendToTab(session.mediaTabId, { type: "DETACH_PARTY" });
    }
    await setSession(null);
  } else if (tabId === session.mediaTabId) {
    const next = { ...session, mediaTabId: null, mediaFrameId: null, mediaFrameDocId: null, mediaTitle: "" };
    await setSession(next);
    await notifyParty(next, { type: "TAB_DETACHED", reason: "tab_closed" });
  }
}));

// Revalidate the media tab on navigation: leaving the party's service detaches it; a new page on the
// same service drops the frame lock and re-attaches once loaded.
chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  if (!changeInfo.url && changeInfo.status !== "complete") return;
  let mismatch = null;
  void withSessionLock(async () => {
    const session = await getSession();
    if (!session || tabId !== session.mediaTabId) return;
    const url = changeInfo.url || tab?.url || "";
    if (url && session.mediaUrl && !sameService(url, session.mediaUrl)) {
      await detachMediaTab(session, "navigated_away");
      return;
    }
    let current = session;
    if (changeInfo.url) {
      forgetFrames(tabId);
      current = { ...session, mediaFrameId: null, mediaFrameDocId: null, mediaTitle: tab?.title || session.mediaTitle || "" };
      // A title page → episode navigation is an advance the host's room publishes; another title/episode is a
      // mismatch. Any other navigation disarms the title page (and forgets an earlier advance), so only an episode
      // opened straight from it counts.
      const check = checkMedia(current, url, tabId);
      if (check.arm == null && !check.advance && (current.titleTabId === tabId || current.titleAdvanceKey)) {
        current = { ...current, titleTabId: null, titleAdvanceKey: "" };
      }
      current = applyCheck(current, check);
      await setSession(current);
      if (!check.ok) mismatch = { session: current, url, advance: !!check.advance };
      else lastMismatch = null;
    }
    if (changeInfo.status === "complete") {
      await sendToTab(tabId, { type: "ATTACH_PARTY", code: current.code });
    }
  }).then(() => (mismatch ? reportMismatch(mismatch.session, mismatch.url, undefined, mismatch.advance) : undefined));
});

// Decides whether a media report from (tab, frame) belongs to the locked player frame, locking or
// re-locking when appropriate. Returns the (possibly updated) session, or null to drop the report.
async function acceptMediaFrame(session, msg, tabId, frameId) {
  const now = Date.now();
  frameSeen.set(`${tabId}:${frameId}`, { at: now, hasVideo: !!msg.hasVideo });

  if (session.mediaFrameId == null) {
    if (msg.hasVideo) return lockFrame(session, tabId, frameId, msg.frameDocId);
    // Nothing locked yet: only the top frame may report "no video".
    return frameId === 0 ? session : null;
  }
  if (frameId === session.mediaFrameId) {
    if (typeof msg.frameDocId === "string" && msg.frameDocId && session.mediaFrameDocId !== msg.frameDocId) {
      return lockFrame(session, tabId, frameId, msg.frameDocId);
    }
    return session;
  }
  // Another frame: "no video" reports from non-player frames are noise.
  if (!msg.hasVideo) return null;
  const locked = frameSeen.get(`${tabId}:${session.mediaFrameId}`);
  if (locked) {
    if (locked.hasVideo && now - locked.at < FRAME_STALE_MS) return null;
  } else if (now - WORKER_STARTED_AT < FRAME_STALE_MS) {
    // Worker just woke up: give the locked frame a chance to report before re-locking.
    return null;
  }
  return lockFrame(session, tabId, frameId, msg.frameDocId);
}

// Locks the player frame on the latest session, as long as it is the same session and media tab.
function lockFrame(session, tabId, frameId, frameDocId) {
  const docId = typeof frameDocId === "string" && frameDocId ? frameDocId : null;
  if (!docId) return Promise.resolve(null);
  return commitSession(session.sessionGen, async (latest) => {
    if (latest.mediaTabId !== tabId || latest.mediaKey !== session.mediaKey) return null;
    if (latest.mediaFrameId === frameId && latest.mediaFrameDocId === docId) return latest;
    const next = { ...latest, mediaFrameId: frameId, mediaFrameDocId: docId };
    await setSession(next);
    return next;
  });
}

// Attaches `tab` to the latest session (same generation, still without a media tab).
function attachUnderLock(session, tab) {
  return commitSession(session.sessionGen, (latest) => (latest.mediaTabId == null ? attachMediaTab(latest, tab) : null));
}

// PARTY_REGISTER, run under the session lock. Re-registering the same room from the same tab (the room
// switched titles) keeps the session's media tab and only revalidates it against the new title.
async function registerParty(msg, senderTabId) {
  const code = msg.code || "";
  const mediaUrl = msg.mediaUrl || "";
  const prior = await getSession();
  const claimed = await claimParty(senderTabId, code);
  let next = {
    partyTabId: senderTabId,
    code,
    sessionGen: nextSessionGen(prior),
    mediaUrl,
    ...mediaFieldsFor(mediaUrl, claimed),
    mediaTabId: null,
    mediaFrameId: null, mediaFrameDocId: null,
    mediaTitle: "",
  };
  // Keep the room's media tab only if it is still open on the same service. If it shows another
  // title, it stays attached but blocked (MEDIA_MISMATCH) until it loads the room's title.
  let keptUrl = "";
  if (claimed && typeof claimed.mediaTabId === "number") {
    try {
      const tab = await chrome.tabs.get(claimed.mediaTabId);
      if (tab && (!mediaUrl || !tab.url || sameService(tab.url, mediaUrl))) {
        next = {
          ...next,
          mediaTabId: tab.id,
          mediaFrameId: claimed.mediaFrameId ?? null,
          mediaTitle: tab.title || "",
        };
        keptUrl = tab.url || "";
      }
    } catch (_) {}
  }
  let mismatch = false;
  let advance = false;
  if (keptUrl) {
    const check = checkMedia(next, keptUrl, next.mediaTabId);
    next = applyCheck(next, check);
    mismatch = !check.ok;
    advance = !!check.advance;
  }
  await setSession(next);
  // Only auto-attach an already-open tab when the match is unambiguous: the exact title page,
  // or the only tab open on that service. A /watch/ tab never matches a fresh /title/ room (checkMedia
  // without an attached tab never advances), so an unrelated episode is never adopted.
  if (next.mediaTabId == null && mediaUrl) {
    try {
      const tabs = (await chrome.tabs.query({})).filter(
        (t) => t.id !== senderTabId && t.url && sameService(t.url, mediaUrl) && checkMedia(next, t.url).ok
      );
      const exact = tabs.filter((t) => sameMedia(t.url, mediaUrl));
      const match = exact.length === 1 ? exact[0] : exact.length === 0 && tabs.length === 1 ? tabs[0] : null;
      if (match?.id != null) {
        next = applyCheck(next, checkMedia({ ...next, mediaTabId: match.id }, match.url, match.id));
        next = await attachMediaTab(next, match);
      }
    } catch (_) {}
  } else if (next.mediaTabId != null) {
    await sendToTab(next.mediaTabId, { type: "ATTACH_PARTY", code: next.code });
    await notifyParty(next, { type: "TAB_ATTACHED", url: keptUrl || next.mediaUrl, title: next.mediaTitle });
    if (mismatch) await reportMismatch(next, keptUrl, undefined, advance);
    else lastMismatch = null;
  }
  return { ok: true, attached: next.mediaTabId != null, mediaKey: next.mediaKey || "" };
}

// PARTY_UPDATE_MEDIA, run under the session lock: the room switched titles. Only the tab that owns the session
// may change its media, so a displaced party tab can never reclaim it (it must PARTY_REGISTER on purpose).
// The attached tab, if still on the room's previous title, follows the new title once.
async function updatePartyMedia(msg, senderTabId) {
  const session = await getSession();
  if (!isPartyOwner(session, senderTabId) || (msg.code && msg.code !== session.code)) {
    return { ok: false, reason: "not_owner" };
  }
  const mediaUrl = typeof msg.mediaUrl === "string" ? msg.mediaUrl : "";
  if (!/^https?:\/\//i.test(mediaUrl)) return { ok: false, reason: "bad_url" };
  const attachedNow = typeof session.mediaTabId === "number";
  if (mediaUrl === session.mediaUrl) return { ok: true, attached: attachedNow, mediaKey: session.mediaKey || "" };
  let next = { ...session, mediaUrl, ...mediaFieldsFor(mediaUrl, session) };
  const oldKeys = [session.mediaKey, session.boundWatchKey].filter(Boolean);
  // A tab that went from the room's title page to its own episode follows the room's canonical episode too.
  if (
    session.titleAdvanceKey &&
    isWatchKey(next.mediaKey || "") &&
    mediaKindOf(session.titleAdvanceKey) === mediaKindOf(next.mediaKey)
  ) {
    oldKeys.push(session.titleAdvanceKey);
  }
  lastMismatch = null;
  const mediaKey = next.mediaKey || "";
  if (!attachedNow) {
    await setSession(next);
    return { ok: true, attached: false, mediaKey };
  }
  let tab = null;
  try {
    tab = await chrome.tabs.get(next.mediaTabId);
  } catch (_) {}
  if (!tab) {
    next = { ...next, mediaTabId: null, mediaFrameId: null, mediaFrameDocId: null, mediaTitle: "" };
    await setSession(next);
    await notifyParty(next, { type: "TAB_DETACHED", reason: "tab_closed" });
    return { ok: true, attached: false, mediaKey };
  }
  const tabUrl = tab.url || "";
  const tabKey = tabUrl ? mediaKeyForUrl(tabUrl) : "";
  const onOldTitle =
    !!next.mediaKey && !!tabKey && tabKey !== next.mediaKey && oldKeys.includes(tabKey) && next.followedKey !== next.mediaKey;
  if (onOldTitle) {
    // Follow the room's new title automatically, once per title change.
    forgetFrames(tab.id);
    next = { ...next, mediaFrameId: null, mediaFrameDocId: null, followedKey: next.mediaKey };
    await setSession(next);
    try {
      await chrome.tabs.update(tab.id, { url: mediaUrl });
    } catch (_) {}
    await notifyParty(next, { type: "OPEN_MEDIA", url: mediaUrl });
    return { ok: true, attached: true, navigated: true, mediaKey };
  }
  if (tabUrl && !sameService(tabUrl, mediaUrl)) {
    await setSession(next);
    await detachMediaTab(next, "navigated_away");
    return { ok: true, attached: false, mediaKey };
  }
  const check = checkMedia(next, tabUrl, tab.id);
  next = applyCheck(next, check);
  await setSession(next);
  if (!check.ok) await reportMismatch(next, tabUrl, undefined, !!check.advance);
  return { ok: true, attached: true, mediaKey };
}

// OPEN_MEDIA, run under the session lock: points the room's media tab (or a new one) at `msg.url`.
async function openMedia(msg, senderTabId) {
  const url = msg.url;
  if (!url || !/^https?:\/\//i.test(url)) return { ok: false };
  const code = msg.code || "";
  const prior = await getSession();
  const claimed = await claimParty(senderTabId, code);
  const expectedGen = nextSessionGen(prior);
  // Record the target before navigating so onUpdated validates against the new service and title.
  let next = {
    partyTabId: senderTabId,
    code,
    sessionGen: expectedGen,
    mediaUrl: url,
    ...mediaFieldsFor(url, claimed),
    mediaTabId: claimed?.mediaTabId ?? null,
    mediaFrameId: null, mediaFrameDocId: null,
    mediaTitle: "",
  };
  // Opening the party's title on purpose: the episode it leads to is the one to bind.
  if (next.mediaKey && !isWatchKey(next.mediaKey)) next = { ...next, boundWatchKey: "", titleAdvanceKey: "" };
  await setSession(next);
  lastMismatch = null;
  let mediaTabId = next.mediaTabId;
  let tabAlive = false;
  if (typeof mediaTabId === "number") {
    try {
      const tab = await chrome.tabs.get(mediaTabId);
      if (tab) {
        tabAlive = true;
        forgetFrames(mediaTabId);
        if (tab.url !== url) {
          await chrome.tabs.update(mediaTabId, { url, active: true });
        } else {
          await chrome.tabs.update(mediaTabId, { active: true });
        }
      }
    } catch (_) {
      tabAlive = false;
    }
  }
  if (!tabAlive) {
    const created = await chrome.tabs.create({ url, active: true });
    mediaTabId = created.id;
  }
  // Belt and braces: never let this open clobber a session that moved on meanwhile.
  const latest = await getSession();
  if (!latest || latest.sessionGen !== expectedGen || latest.partyTabId !== senderTabId) {
    return { ok: false, reason: "superseded", tabId: mediaTabId };
  }
  next = { ...latest, mediaTabId, mediaFrameId: null, mediaFrameDocId: null };
  await setSession(next);
  setTimeout(() => {
    void sendToTab(mediaTabId, { type: "ATTACH_PARTY", code: next.code });
  }, 800);
  await notifyParty(next, { type: "TAB_ATTACHED", url });
  await notifyParty(next, { type: "OPEN_MEDIA", url });
  return { ok: true, tabId: mediaTabId, mediaKey: next.mediaKey || "" };
}

// LEAVE_PARTY, run under the session lock. Only the owning tab of this exact session may clear it.
async function leaveParty(msg, senderTabId) {
  const session = await getSession();
  // A stale tab (or an older room in the same tab) leaving must not tear down the room now owned.
  if (!session || !isPartyOwner(session, senderTabId) || (msg.code && msg.code !== session.code)) {
    return { ok: true, ignored: true };
  }
  const expectedGen = session.sessionGen;
  if (typeof session.mediaTabId === "number") {
    await sendToTab(session.mediaTabId, { type: "DETACH_PARTY" });
    forgetFrames(session.mediaTabId);
  }
  const latest = await getSession();
  if (!latest || latest.sessionGen !== expectedGen || latest.partyTabId !== senderTabId) {
    return { ok: true, ignored: true };
  }
  await setSession(null);
  lastMismatch = null;
  return { ok: true };
}

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || typeof msg !== "object") return;

  (async () => {
    const senderTabId = sender.tab?.id;
    const senderFrameId = typeof sender.frameId === "number" ? sender.frameId : 0;
    const senderUrl = sender.tab?.url || "";

    if (msg.type === "EXT_PING") {
      const session = await getSession();
      sendResponse({
        ok: true,
        version: chrome.runtime.getManifest().version,
        hasSession: !!session,
        attached: !!session && typeof session.mediaTabId === "number",
      });
      return;
    }

    if (msg.type === "PARTY_REGISTER") {
      const result = await withSessionLock(() => registerParty(msg, senderTabId));
      sendResponse(result);
      return;
    }

    if (msg.type === "PARTY_UPDATE_MEDIA") {
      sendResponse(await withSessionLock(() => updatePartyMedia(msg, senderTabId)));
      return;
    }

    if (msg.type === "OPEN_MEDIA") {
      const result = await withSessionLock(() => openMedia(msg, senderTabId));
      sendResponse(result);
      return;
    }

    if (msg.type === "SYNC_COMMAND") {
      const session = await getSession();
      if (!session || typeof session.mediaTabId !== "number") {
        sendResponse({ ok: false, reason: "no_media_tab" });
        return;
      }
      if (!isPartyOwner(session, senderTabId)) {
        sendResponse({ ok: false, reason: "not_owner" });
        return;
      }
      if (msg.mediaKey && session.mediaKey && msg.mediaKey !== session.mediaKey) {
        sendResponse({ ok: false, reason: "media_mismatch" });
        return;
      }
      // The tab may have moved to another title/episode since the last report: check on every command.
      const tabUrl = await tabUrlOf(session.mediaTabId);
      if (tabUrl && session.mediaUrl && !sameService(tabUrl, session.mediaUrl)) {
        sendResponse({ ok: false, reason: "service_mismatch" });
        return;
      }
      if (!(await validateMedia(session, tabUrl))) {
        sendResponse({ ok: false, reason: "media_mismatch" });
        return;
      }
      // Only forward commands once a document-bound player frame is locked.
      if (typeof session.mediaFrameId !== "number" || !session.mediaFrameDocId) {
        sendResponse({ ok: false, reason: "player_not_ready" });
        return;
      }
      const frameId = session.mediaFrameId;
      const ok = await sendToTab(
        session.mediaTabId,
        {
          type: "SYNC_COMMAND",
          action: msg.action,
          value: msg.value,
          commandId: msg.commandId,
          code: session.code,
          mediaKey: session.mediaKey,
          expectedUrl: tabUrl || undefined,
          expectedDocId: session.mediaFrameDocId || undefined,
        },
        frameId
      );
      sendResponse({ ok });
      return;
    }

    if (msg.type === "PARTY_UI_STATE") {
      const session = await getSession();
      if (!session || typeof session.mediaTabId !== "number" || !isPartyOwner(session, senderTabId)) {
        sendResponse({ ok: false });
        return;
      }
      // The overlay only lives in the top frame.
      const ok = await sendToTab(
        session.mediaTabId,
        { type: "PARTY_UI_STATE", code: session.code, state: msg.state },
        0
      );
      sendResponse({ ok });
      return;
    }

    if (msg.type === "OVERLAY_ACTION") {
      const session = await getSession();
      if (!session?.partyTabId || senderTabId !== session.mediaTabId) {
        sendResponse({ ok: false });
        return;
      }
      if (msg.payload?.action === "focus_party_tab") {
        try {
          const tab = await chrome.tabs.get(session.partyTabId);
          if (tab?.windowId) await chrome.windows.update(tab.windowId, { focused: true });
          await chrome.tabs.update(session.partyTabId, { active: true });
        } catch (_) {}
        sendResponse({ ok: true });
        return;
      }
      await notifyParty(session, { type: "OVERLAY_ACTION", payload: msg.payload });
      sendResponse({ ok: true });
      return;
    }

    if (msg.type === "LEAVE_PARTY") {
      sendResponse(await withSessionLock(() => leaveParty(msg, senderTabId)));
      return;
    }

    if (msg.type === "PLAYER_READY") {
      let session = await getSession();
      if (!session?.partyTabId || typeof senderTabId !== "number" || senderTabId === session.partyTabId) {
        sendResponse({ ok: false });
        return;
      }
      if (session.mediaUrl && senderUrl && !sameService(senderUrl, session.mediaUrl)) {
        sendResponse({ ok: false, reason: "service_mismatch" });
        return;
      }
      if (session.mediaTabId == null) {
        // Auto-attach only a tab that is clearly this party's: the exact title page, a tab that was
        // attached to this room before, or the tab the user is actively watching a video in.
        const claimsRoom = !!msg.code && msg.code === session.code;
        const exact = !!session.mediaUrl && sameMedia(senderUrl, session.mediaUrl);
        const watching = !!msg.hasVideo && !!sender.tab?.active;
        if (!session.mediaUrl || !(exact || claimsRoom || watching) || !checkMedia(session, senderUrl).ok) {
          sendResponse({ ok: false, reason: "not_attached" });
          return;
        }
        const attached = await attachUnderLock(session, sender.tab);
        if (attached) await validateMedia(attached, senderUrl);
        sendResponse({ ok: !!attached });
        return;
      }
      if (senderTabId !== session.mediaTabId) {
        if (msg.code && msg.code === session.code) {
          await sendToTab(senderTabId, { type: "DETACH_PARTY" });
        }
        sendResponse({ ok: false, reason: "not_media_tab" });
        return;
      }
      await sendToTab(senderTabId, { type: "ATTACH_PARTY", code: session.code });
      if (senderFrameId === 0) {
        // Revalidated on every (re)load of the attached tab, e.g. after an in-page episode change.
        await validateMedia(session, senderUrl);
        await notifyParty(session, {
          type: "TAB_ATTACHED",
          url: senderUrl || session.mediaUrl,
          title: sender.tab?.title || session.mediaTitle || "",
        });
      }
      sendResponse({ ok: true });
      return;
    }

    if (msg.type === "MEDIA_EVENT" || msg.type === "PLAYER_STATE" || msg.type === "SYNC_RESULT") {
      let session = await getSession();
      if (!session?.partyTabId || typeof senderTabId !== "number") {
        sendResponse({ ok: false });
        return;
      }
      if (session.mediaTabId == null) {
        // Recover a tab that still carries this room's code (e.g. after a detach race).
        if (
          msg.type !== "SYNC_RESULT" &&
          msg.hasVideo &&
          msg.code &&
          msg.code === session.code &&
          senderTabId !== session.partyTabId &&
          (!session.mediaUrl || sameService(senderUrl, session.mediaUrl)) &&
          checkMedia(session, senderUrl).ok
        ) {
          const attached = await attachUnderLock(session, sender.tab);
          if (!attached) {
            sendResponse({ ok: false, reason: "not_attached" });
            return;
          }
          session = attached;
        } else {
          if (msg.code && msg.code !== session.code) await sendToTab(senderTabId, { type: "DETACH_PARTY" });
          sendResponse({ ok: false, reason: "not_attached" });
          return;
        }
      }
      if (senderTabId !== session.mediaTabId) {
        // A different tab still thinks it is attached; stop it competing with the real media tab.
        if (msg.code) await sendToTab(senderTabId, { type: "DETACH_PARTY" }, senderFrameId);
        sendResponse({ ok: false, reason: "not_media_tab" });
        return;
      }
      if (session.mediaUrl && senderUrl && !sameService(senderUrl, session.mediaUrl)) {
        sendResponse({ ok: false, reason: "service_mismatch" });
        return;
      }
      // Another title/episode on the same service must not publish into the room (checked on every report).
      const validated = await validateMedia(session, senderUrl, msg.type === "SYNC_RESULT" ? null : progressOf(msg));
      if (!validated) {
        sendResponse({ ok: false, reason: "media_mismatch" });
        return;
      }
      session = validated;
      if (msg.code && msg.code !== session.code) {
        await sendToTab(senderTabId, { type: "ATTACH_PARTY", code: session.code });
      }

      if (msg.type === "SYNC_RESULT") {
        if (typeof session.mediaFrameId === "number" && senderFrameId !== session.mediaFrameId) {
          sendResponse({ ok: false, reason: "not_media_frame" });
          return;
        }
        const { code: _code, ...result } = msg;
        await notifyParty(session, result);
        sendResponse({ ok: true });
        return;
      }

      const accepted = await acceptMediaFrame(session, msg, senderTabId, senderFrameId);
      if (!accepted) {
        sendResponse({ ok: false, reason: "not_media_frame" });
        return;
      }
      const { code: _code, ...report } = msg;
      if (msg.type === "PLAYER_STATE") recordProgress(accepted, senderTabId, senderUrl, msg);
      // Tagged with the room's title, so the party tab can drop reports meant for a title it already left.
      await notifyParty(accepted, { ...report, mediaKey: accepted.mediaKey || "" });
      sendResponse({ ok: true });
      return;
    }

    sendResponse({ ok: false });
  })();

  return true;
});

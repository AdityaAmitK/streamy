// Streamy Watch Party Sync — MV3 Background Service Worker
// Routes playback state and sync commands between the Streamy Watch Party tab and the synced OTT tab.

const SESSION_KEY = "streamyPartySession";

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

function sameOriginHost(urlA, urlB) {
  try {
    const a = new URL(urlA).hostname.replace(/^www\./, "").toLowerCase();
    const b = new URL(urlB).hostname.replace(/^www\./, "").toLowerCase();
    return a === b || a.endsWith("." + b) || b.endsWith("." + a);
  } catch (_) {
    return false;
  }
}

async function sendToTab(tabId, message) {
  if (typeof tabId !== "number") return false;
  try {
    await chrome.tabs.sendMessage(tabId, message);
    return true;
  } catch (_) {
    return false;
  }
}

async function notifyParty(session, payload) {
  if (!session?.partyTabId) return;
  await sendToTab(session.partyTabId, { source: "streamy-extension", ...payload });
}

chrome.tabs.onRemoved.addListener(async (tabId) => {
  const session = await getSession();
  if (!session) return;
  if (tabId === session.partyTabId) {
    if (session.mediaTabId) {
      await sendToTab(session.mediaTabId, { type: "DETACH_PARTY" });
    }
    await setSession(null);
  } else if (tabId === session.mediaTabId) {
    const next = { ...session, mediaTabId: null };
    await setSession(next);
    await notifyParty(next, { type: "TAB_DETACHED" });
  }
});

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (!msg || typeof msg !== "object") return;

  (async () => {
    const senderTabId = sender.tab?.id;

    if (msg.type === "PARTY_REGISTER") {
      const existing = await getSession();
      const next = {
        partyTabId: senderTabId,
        code: msg.code || "",
        mediaUrl: msg.mediaUrl || "",
        mediaTabId:
          existing && existing.code === msg.code && existing.mediaTabId
            ? existing.mediaTabId
            : null,
      };
      // If we don't have a mediaTabId yet, try matching an already-open tab for the same service.
      if (!next.mediaTabId && next.mediaUrl) {
        try {
          const tabs = await chrome.tabs.query({});
          const match = tabs.find(
            (t) => t.id !== senderTabId && t.url && sameOriginHost(t.url, next.mediaUrl)
          );
          if (match?.id) next.mediaTabId = match.id;
        } catch (_) {}
      }
      await setSession(next);
      if (next.mediaTabId) {
        await sendToTab(next.mediaTabId, { type: "ATTACH_PARTY", code: next.code });
        await notifyParty(next, { type: "TAB_ATTACHED", url: next.mediaUrl });
      }
      sendResponse({ ok: true, attached: !!next.mediaTabId });
      return;
    }

    if (msg.type === "OPEN_MEDIA") {
      const url = msg.url;
      if (!url || !/^https?:\/\//i.test(url)) {
        sendResponse({ ok: false });
        return;
      }
      const existing = (await getSession()) || { partyTabId: senderTabId, code: msg.code || "" };
      let mediaTabId = existing.mediaTabId;
      let tabAlive = false;
      if (typeof mediaTabId === "number") {
        try {
          const tab = await chrome.tabs.get(mediaTabId);
          if (tab) {
            tabAlive = true;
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
      const next = {
        partyTabId: senderTabId ?? existing.partyTabId,
        code: msg.code || existing.code || "",
        mediaUrl: url,
        mediaTabId,
      };
      await setSession(next);
      setTimeout(() => {
        void sendToTab(mediaTabId, { type: "ATTACH_PARTY", code: next.code });
      }, 800);
      await notifyParty(next, { type: "TAB_ATTACHED", url });
      sendResponse({ ok: true, tabId: mediaTabId });
      return;
    }

    if (msg.type === "SYNC_COMMAND") {
      const session = await getSession();
      if (!session?.mediaTabId) {
        sendResponse({ ok: false, reason: "no_media_tab" });
        return;
      }
      const ok = await sendToTab(session.mediaTabId, {
        type: "SYNC_COMMAND",
        action: msg.action,
        value: msg.value,
        code: session.code,
      });
      sendResponse({ ok });
      return;
    }

    if (msg.type === "PARTY_UI_STATE") {
      const session = await getSession();
      if (!session?.mediaTabId) {
        sendResponse({ ok: false });
        return;
      }
      const ok = await sendToTab(session.mediaTabId, {
        type: "PARTY_UI_STATE",
        code: session.code,
        state: msg.state,
      });
      sendResponse({ ok });
      return;
    }

    if (msg.type === "OVERLAY_ACTION") {
      const session = await getSession();
      if (!session?.partyTabId) {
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
      const session = await getSession();
      if (session?.mediaTabId) {
        await sendToTab(session.mediaTabId, { type: "DETACH_PARTY" });
      }
      await setSession(null);
      sendResponse({ ok: true });
      return;
    }

    if (msg.type === "PLAYER_READY" || msg.type === "MEDIA_EVENT" || msg.type === "PLAYER_STATE") {
      const session = await getSession();
      if (!session?.partyTabId) {
        sendResponse({ ok: false });
        return;
      }
      // Auto-attach if this tab matches the active party's service host and no tab is attached yet.
      if (!session.mediaTabId && senderTabId && sender.tab?.url && session.mediaUrl && sameOriginHost(sender.tab.url, session.mediaUrl)) {
        session.mediaTabId = senderTabId;
        await setSession(session);
        await sendToTab(senderTabId, { type: "ATTACH_PARTY", code: session.code });
        await notifyParty(session, { type: "TAB_ATTACHED", url: sender.tab.url });
      }
      if (session.mediaTabId && senderTabId !== session.mediaTabId) {
        sendResponse({ ok: false });
        return;
      }
      if (msg.type === "PLAYER_READY") {
        await sendToTab(senderTabId, { type: "ATTACH_PARTY", code: session.code });
        await notifyParty(session, { type: "TAB_ATTACHED", url: sender.tab?.url || session.mediaUrl });
      } else {
        await notifyParty(session, msg);
      }
      sendResponse({ ok: true });
      return;
    }

    sendResponse({ ok: false });
  })();

  return true;
});

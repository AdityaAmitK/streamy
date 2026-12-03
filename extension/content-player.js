// Streamy Watch Party Sync — OTT Player Content Script + Minimizable Control/Chat/Voice Overlay
// Hooks the primary <video> element on supported streaming services and renders an isolated Shadow-DOM overlay.

(() => {
  if (window.__streamyPlayerSync) return;
  window.__streamyPlayerSync = true;

  const host = location.hostname.toLowerCase();
  const onHost = (...domains) => domains.some((d) => host === d || host.endsWith("." + d));
  const isNetflix = onHost("netflix.com");
  const isPrime = onHost("primevideo.com") || /(^|\.)amazon\.[a-z.]+$/.test(host);
  const isHotstar = onHost("hotstar.com", "jiohotstar.com");
  const isSonyLiv = onHost("sonyliv.com");
  const isZee5 = onHost("zee5.com");
  const REACTIONS = ["🔥", "😂", "😱", "👏", "❤️"];
  const NETFLIX_SEEK_ACK_MS = 1500;
  // Upper bound on how long a remote seek may take before play/pause/seeked are trusted again.
  const REMOTE_SEEK_MAX_MS = 4000;
  // After the remote seek settles, MSE players often re-fire play/pause; ignore those briefly.
  const REMOTE_SEEK_SETTLE_MS = 700;

  let primary = null;
  let partyCode = "";
  const frameDocId = Math.random().toString(36).slice(2) + Date.now().toString(36);
  let attached = false;
  let applyingRemoteUntil = 0;
  let remoteSeekUntil = 0;
  // Last playbackRate set by the party (including sync micro-nudges); a ratechange to it is ours, never the user's.
  let remoteRate = null;
  let remoteRateUntil = 0;
  let lastReportedPaused = null;
  let lastReportedTime = 0;
  let lastReportedAt = 0;

  // Overlay state (top frame only)
  let overlayHost = null;
  let overlayShadow = null;
  let els = null;
  const msgNodes = new Map();
  let uiState = null;
  let minimized = true;
  let unreadCount = 0;
  let seenMsgKeys = new Set();
  let seenInitialized = false;

  // Netflix seek acknowledgements (requestId -> { timer, target })
  let netflixSeekSeq = 0;
  const pendingNetflixSeeks = new Map();

  // Inject Netflix page-world seek helper once on netflix.com.
  if (isNetflix && window === window.top) {
    try {
      const script = document.createElement("script");
      script.src = chrome.runtime.getURL("netflix-seek.js");
      (document.head || document.documentElement).appendChild(script);
    } catch (_) {}
  }

  function isVisible(el) {
    if (!(el instanceof HTMLElement) || !el.isConnected) return false;
    if (el.offsetWidth <= 0 || el.offsetHeight <= 0) return false;
    const cs = getComputedStyle(el);
    return cs.display !== "none" && cs.visibility !== "hidden" && Number(cs.opacity) !== 0;
  }

  // Prime/Hotstar keep ad timers, badges and ad <video> elements in the DOM between breaks. Count one
  // only when it is laid out, not hidden by itself or an ancestor, and actually showing something.
  function isLiveAdIndicator(el) {
    if (!(el instanceof HTMLElement) || !el.isConnected) return false;
    const rect = el.getBoundingClientRect();
    if (!(rect.width > 0 && rect.height > 0)) return false;
    const cs = getComputedStyle(el);
    if (cs.display === "none" || cs.visibility === "hidden" || Number(cs.opacity) === 0) return false;
    if (typeof el.checkVisibility === "function" && !el.checkVisibility({ opacityProperty: true, visibilityProperty: true })) {
      return false;
    }
    if (el instanceof HTMLVideoElement) {
      return !!(el.currentSrc || el.src) && el.readyState > 0 && !el.ended;
    }
    return !!el.textContent?.trim() || !!el.querySelector("img, svg, video, canvas");
  }

  function anyLiveAdIndicator(selector) {
    for (const el of document.querySelectorAll(selector)) {
      if (isLiveAdIndicator(el)) return true;
    }
    return false;
  }

  function anyVisible(selector) {
    for (const el of document.querySelectorAll(selector)) {
      if (isVisible(el)) return true;
    }
    return false;
  }

  // Class/test-id tokens must start a word (start, space, "_" or "-") so e.g. "load-overlay" never
  // matches "ad-overlay" and "headBadge" never matches "adBadge". camelCase tokens match case-sensitively.
  function tokenSelector(tokens, attr = "class") {
    return tokens
      .flatMap((t) => {
        const flag = /[A-Z]/.test(t) ? "" : " i";
        return [`[${attr}^="${t}"${flag}]`, ...[" ", "_", "-"].map((p) => `[${attr}*="${p}${t}"${flag}]`)];
      })
      .join(", ");
  }

  const GENERIC_AD_SELECTOR = `div[playeradtag="ad"], #ima-ad-container, ${tokenSelector(["ima-ad", "ad-container"])}`;
  const PRIME_AD_SELECTOR =
    '.atvwebplayersdk-ad-timer, .atvwebplayersdk-ad-timer-text, .atvwebplayersdk-adtimeindicator-text, [class*="atvwebplayersdk-ad-timer" i], [class*="adtimeindicator" i]';
  const HOTSTAR_AD_SELECTOR = [
    tokenSelector(["ad-badge", "ad-info", "ad-overlay"], "data-testid"),
    tokenSelector(["ad-badge", "adBadge", "ad-overlay", "ad-info-container"]),
    ".shaka-ad-info, .shaka-ad-counter, .shaka-ad-position, .shaka-skip-ad-container, .shaka-ad-container video",
  ].join(", ");
  const SONYLIV_AD_SELECTOR = tokenSelector([
    "ad-countdown",
    "adCountdown",
    "ads-overlay",
    "adsOverlay",
    "adPlaying",
    "ad-playing",
    "ad-timer",
    "adTimer",
  ]);
  const ZEE5_AD_SELECTOR = [
    tokenSelector(["adsContainer", "ads-container"])
      .split(", ")
      .map((sel) => `${sel} video`)
      .join(", "),
    tokenSelector(["ad-timer", "adTimer", "ad-countdown", "adCountdown", "adPlaying", "ad-playing"]),
  ].join(", ");

  function isAdPlaying() {
    // YouTube
    if (document.querySelector(".ad-showing, .ad-interrupting")) return true;
    // Generic IMA / ad containers that actually hold an ad video
    for (const adNode of document.querySelectorAll(GENERIC_AD_SELECTOR)) {
      if (adNode instanceof HTMLElement && adNode.offsetWidth > 0 && adNode.offsetHeight > 0 && adNode.querySelector("video")) {
        return true;
      }
    }
    if (isPrime) return anyLiveAdIndicator(PRIME_AD_SELECTOR);
    if (isHotstar) return anyLiveAdIndicator(HOTSTAR_AD_SELECTOR);
    if (isSonyLiv) return anyVisible(SONYLIV_AD_SELECTOR);
    if (isZee5) return anyVisible(ZEE5_AD_SELECTOR);
    return false;
  }

  function visibleArea(video) {
    if (!video.isConnected) return 0;
    const r = video.getBoundingClientRect();
    if (r.width < 120 || r.height < 80) return 0;
    const cs = getComputedStyle(video);
    if (cs.display === "none" || cs.visibility === "hidden" || Number(cs.opacity) === 0) return 0;
    const w = Math.min(r.right, window.innerWidth) - Math.max(r.left, 0);
    const h = Math.min(r.bottom, window.innerHeight) - Math.max(r.top, 0);
    return w > 0 && h > 0 ? w * h : 0;
  }

  function pickPrimaryVideo() {
    const videos = Array.from(document.querySelectorAll("video"));
    let best = null;
    let bestScore = 0;
    for (const v of videos) {
      const area = visibleArea(v);
      if (area <= 0) continue;
      const ready = v.readyState >= 1 ? 1.5 : 1;
      const playing = !v.paused && !v.ended ? 2 : 1;
      const longForm = Number.isFinite(v.duration) && v.duration > 60 ? 1.5 : 1;
      const score = area * ready * playing * longForm;
      if (score > bestScore) {
        bestScore = score;
        best = v;
      }
    }
    return best;
  }

  function send(msg) {
    try {
      chrome.runtime.sendMessage(msg, () => {
        void chrome.runtime.lastError;
      });
    } catch (_) {}
  }

  function sendOverlayAction(payload) {
    send({ type: "OVERLAY_ACTION", payload });
  }

  function reportSyncResult(action, ok, reason, extra) {
    send({ type: "SYNC_RESULT", action, ok, reason: reason || null, code: partyCode, ...(extra || {}) });
  }

  function currentState(video) {
    const v = video || primary;
    if (!v || !v.isConnected) {
      return { hasVideo: false, currentTime: 0, duration: 0, paused: true, playbackRate: 1, buffering: false, ad: false, ready: false };
    }
    return {
      hasVideo: true,
      currentTime: Number.isFinite(v.currentTime) ? v.currentTime : 0,
      duration: Number.isFinite(v.duration) ? v.duration : 0,
      paused: !!v.paused,
      playbackRate: Number.isFinite(v.playbackRate) && v.playbackRate > 0 ? v.playbackRate : 1,
      buffering: v.seeking || (v.readyState < 3 && !v.paused),
      ad: isAdPlaying(),
      // Loaded with a known length: a fresh 0:00 element that hasn't loaded its title yet isn't playing it.
      ready: v.readyState >= 2 && Number.isFinite(v.duration) && v.duration > 0,
    };
  }

  function emitLocalEvent(event) {
    if (!attached || !primary || Date.now() < applyingRemoteUntil || isAdPlaying()) return;
    const st = currentState(primary);
    lastReportedPaused = st.paused;
    lastReportedTime = st.currentTime;
    lastReportedAt = Date.now();
    send({ type: "MEDIA_EVENT", event, code: partyCode, frameDocId, ...st });
  }

  // MARK: Shadow-DOM Minimizable Overlay (Top Frame)
  // Built once; later PARTY_UI_STATE updates patch only changed nodes so the chat input, its IME
  // composition and the message scroll position survive every refresh.

  function overlayMountTarget() {
    return document.fullscreenElement || document.documentElement;
  }

  function teardownOverlay() {
    overlayHost?.remove();
    overlayHost = null;
    overlayShadow = null;
    els = null;
    msgNodes.clear();
  }

  function h(tag, attrs, children) {
    const el = document.createElement(tag);
    for (const [k, v] of Object.entries(attrs || {})) {
      if (k === "class") el.className = v;
      else if (k === "text") el.textContent = v;
      else el.setAttribute(k, v);
    }
    for (const child of children || []) el.appendChild(child);
    return el;
  }

  function buildOverlay() {
    overlayHost = document.createElement("div");
    overlayHost.id = "streamy-watch-party-overlay";
    overlayHost.style.cssText = "position:fixed;inset:0;pointer-events:none;z-index:2147483647;";
    overlayShadow = overlayHost.attachShadow({ mode: "open" });

    const style = document.createElement("style");
    style.textContent = `
        * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; }
        [hidden] { display: none !important; }
        .pill {
          pointer-events: auto;
          position: fixed;
          right: 16px;
          bottom: 16px;
          display: inline-flex;
          align-items: center;
          gap: 8px;
          padding: 7px 12px;
          border-radius: 999px;
          background: rgba(24, 24, 27, 0.90);
          color: #f4f4f5;
          border: 1px solid rgba(255, 255, 255, 0.14);
          box-shadow: 0 8px 28px rgba(0, 0, 0, 0.45);
          backdrop-filter: blur(14px);
          -webkit-backdrop-filter: blur(14px);
          font-size: 12px;
          font-weight: 600;
          cursor: pointer;
          user-select: none;
        }
        .pill:hover { background: rgba(34, 34, 38, 0.96); }
        .dot { width: 8px; height: 8px; border-radius: 50%; background: #30d158; flex: 0 0 auto; }
        .unread {
          background: #0a84ff;
          color: #fff;
          font-size: 10px;
          font-weight: 700;
          padding: 1px 6px;
          border-radius: 999px;
        }
        .pill-btn {
          border: 0;
          background: rgba(255,255,255,0.12);
          color: #f4f4f5;
          border-radius: 999px;
          padding: 3px 7px;
          font-size: 11px;
          font-weight: 600;
          cursor: pointer;
        }
        .pill-btn.muted { background: rgba(255, 69, 58, 0.25); color: #ff6961; }

        .panel {
          pointer-events: auto;
          position: fixed;
          right: 16px;
          bottom: 16px;
          width: 316px;
          max-height: min(520px, calc(100vh - 32px));
          display: flex;
          flex-direction: column;
          background: rgba(24, 24, 27, 0.94);
          color: #f4f4f5;
          border: 1px solid rgba(255, 255, 255, 0.14);
          border-radius: 14px;
          box-shadow: 0 18px 48px rgba(0, 0, 0, 0.58);
          backdrop-filter: blur(18px);
          -webkit-backdrop-filter: blur(18px);
          overflow: hidden;
        }
        .head {
          display: flex;
          align-items: center;
          gap: 8px;
          padding: 10px 12px;
          border-bottom: 1px solid rgba(255, 255, 255, 0.08);
        }
        .head-title {
          flex: 1;
          min-width: 0;
          display: flex;
          flex-direction: column;
          gap: 1px;
        }
        .head-code { font-size: 12px; font-weight: 700; display: flex; align-items: center; gap: 6px; }
        .head-sub { font-size: 11px; color: #a1a1aa; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
        .icon-btn {
          border: 1px solid rgba(255, 255, 255, 0.1);
          background: rgba(255, 255, 255, 0.06);
          color: #e4e4e7;
          border-radius: 7px;
          padding: 4px 8px;
          font-size: 11px;
          font-weight: 600;
          cursor: pointer;
        }
        .icon-btn:hover { background: rgba(255, 255, 255, 0.14); }
        .icon-btn:disabled { opacity: 0.4; cursor: default; }
        .icon-btn.primary { background: #0a84ff; border-color: #0a84ff; color: #fff; }
        .icon-btn.primary:hover { background: #2693ff; }
        .icon-btn.danger { background: rgba(255, 69, 58, 0.18); border-color: rgba(255, 69, 58, 0.35); color: #ff6961; }
        .icon-btn.active { background: rgba(48, 209, 88, 0.18); border-color: rgba(48, 209, 88, 0.35); color: #30d158; }

        .bar {
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 6px;
          padding: 8px 12px;
          border-bottom: 1px solid rgba(255, 255, 255, 0.08);
        }
        .bar-group { display: flex; align-items: center; gap: 6px; }
        .bar-label { font-size: 11px; color: #a1a1aa; font-weight: 600; }

        .messages {
          position: relative;
          flex: 1;
          min-height: 150px;
          max-height: 250px;
          overflow-y: auto;
          padding: 10px 12px;
          display: flex;
          flex-direction: column;
          gap: 7px;
        }
        .msg { font-size: 12px; line-height: 1.38; word-break: break-word; }
        .msg-sender { font-weight: 700; color: #e4e4e7; margin-right: 5px; }
        .msg-body { color: #d4d4d8; }
        .msg.system { font-size: 11px; color: #71717a; font-style: italic; }
        .msg.reaction { font-size: 12px; color: #a1a1aa; }
        .empty { font-size: 12px; color: #71717a; text-align: center; margin: auto 0; }

        .reactions {
          display: flex;
          align-items: center;
          justify-content: space-between;
          padding: 6px 12px;
          border-top: 1px solid rgba(255, 255, 255, 0.08);
        }
        .react-btn {
          border: 0;
          background: rgba(255, 255, 255, 0.05);
          border-radius: 8px;
          padding: 4px 8px;
          font-size: 15px;
          cursor: pointer;
          line-height: 1;
        }
        .react-btn:hover { background: rgba(255, 255, 255, 0.14); transform: scale(1.08); }

        .composer {
          display: flex;
          gap: 6px;
          padding: 8px 10px 10px;
          border-top: 1px solid rgba(255, 255, 255, 0.08);
        }
        .composer input {
          flex: 1;
          min-width: 0;
          border: 1px solid rgba(255, 255, 255, 0.14);
          background: rgba(255, 255, 255, 0.07);
          color: #f4f4f5;
          border-radius: 8px;
          padding: 6px 9px;
          font-size: 12px;
          outline: none;
        }
        .composer input:focus { border-color: #0a84ff; }
      `;
    overlayShadow.appendChild(style);

    const e = {};
    e.pillCode = h("span");
    e.pillCount = h("span", { style: "color:#a1a1aa" });
    e.pillUnread = h("span", { class: "unread" });
    e.pillMute = h("button", { class: "pill-btn", type: "button" });
    e.pill = h("div", { class: "pill", title: "Expand Streamy Watch Party overlay" }, [
      h("span", { class: "dot" }),
      e.pillCode,
      e.pillCount,
      e.pillUnread,
      e.pillMute,
    ]);

    e.panelCode = h("span");
    e.panelSub = h("div", { class: "head-sub" });
    e.focusTab = h("button", { class: "icon-btn", type: "button", title: "Switch to Streamy tab", text: "Tab" });
    e.minBtn = h("button", { class: "icon-btn", type: "button", title: "Minimize overlay", text: "—" });
    e.seekBack = h("button", { class: "icon-btn", type: "button", text: "−10s" });
    e.togglePlay = h("button", { class: "icon-btn primary", type: "button" });
    e.seekFwd = h("button", { class: "icon-btn", type: "button", text: "+10s" });
    e.voiceJoin = h("button", { class: "icon-btn primary", type: "button" });
    e.voiceMute = h("button", { class: "icon-btn", type: "button" });
    e.voiceDeafen = h("button", { class: "icon-btn", type: "button" });
    e.voiceLeave = h("button", { class: "icon-btn danger", type: "button", text: "Leave" });
    e.msgEmpty = h("div", { class: "empty", text: "No messages yet. Say hi!" });
    e.msgList = h("div", { class: "messages" }, [e.msgEmpty]);
    e.input = h("input", {
      type: "text",
      placeholder: "Message party…",
      maxlength: "300",
      autocomplete: "off",
    });
    e.form = h("form", { class: "composer" }, [
      e.input,
      h("button", { class: "icon-btn primary", type: "submit", text: "Send" }),
    ]);
    const reactions = h(
      "div",
      { class: "reactions" },
      REACTIONS.map((emoji) => h("button", { class: "react-btn", type: "button", "data-emoji": emoji, text: emoji }))
    );

    e.panel = h("div", { class: "panel" }, [
      h("div", { class: "head" }, [
        h("div", { class: "head-title" }, [
          h("div", { class: "head-code" }, [h("span", { class: "dot" }), e.panelCode]),
          e.panelSub,
        ]),
        e.focusTab,
        e.minBtn,
      ]),
      h("div", { class: "bar" }, [
        h("span", { class: "bar-label", text: "Playback" }),
        h("div", { class: "bar-group" }, [e.seekBack, e.togglePlay, e.seekFwd]),
      ]),
      h("div", { class: "bar" }, [
        h("span", { class: "bar-label", text: "Voice" }),
        h("div", { class: "bar-group" }, [e.voiceJoin, e.voiceMute, e.voiceDeafen, e.voiceLeave]),
      ]),
      e.msgList,
      reactions,
      e.form,
    ]);

    const root = h("div", { id: "root" }, [e.pill, e.panel]);
    overlayShadow.appendChild(root);

    const voice = () => uiState?.voice || { joined: false, joining: false, muted: false, deafened: false };
    e.pill.addEventListener("click", () => {
      minimized = false;
      unreadCount = 0;
      renderOverlay();
      e.msgList.scrollTop = e.msgList.scrollHeight;
    });
    e.pillMute.addEventListener("click", (ev) => {
      ev.stopPropagation();
      sendOverlayAction({ action: "voice_mute", muted: !voice().muted });
    });
    e.minBtn.addEventListener("click", () => {
      minimized = true;
      renderOverlay();
    });
    e.focusTab.addEventListener("click", () => sendOverlayAction({ action: "focus_party_tab" }));
    e.seekBack.addEventListener("click", () => sendOverlayAction({ action: "seek_rel", delta: -10 }));
    e.seekFwd.addEventListener("click", () => sendOverlayAction({ action: "seek_rel", delta: 10 }));
    e.togglePlay.addEventListener("click", () => sendOverlayAction({ action: "toggle_play" }));
    e.voiceJoin.addEventListener("click", () => sendOverlayAction({ action: "voice_join" }));
    e.voiceLeave.addEventListener("click", () => sendOverlayAction({ action: "voice_leave" }));
    e.voiceMute.addEventListener("click", () => sendOverlayAction({ action: "voice_mute", muted: !voice().muted }));
    e.voiceDeafen.addEventListener("click", () =>
      sendOverlayAction({ action: "voice_deafen", deafened: !voice().deafened })
    );
    reactions.addEventListener("click", (ev) => {
      const btn = ev.target instanceof Element ? ev.target.closest(".react-btn") : null;
      const emoji = btn?.getAttribute("data-emoji");
      if (emoji) sendOverlayAction({ action: "send_reaction", emoji });
    });
    // Prevent OTT player shortcuts (Space, F, M, J, K, L, Arrows) while typing in chat.
    for (const evt of ["keydown", "keyup", "keypress"]) {
      e.input.addEventListener(evt, (ev) => ev.stopPropagation());
    }
    e.form.addEventListener("submit", (ev) => {
      ev.preventDefault();
      const body = e.input.value.trim();
      if (!body) return;
      e.input.value = "";
      sendOverlayAction({ action: "send_chat", body });
    });

    els = e;
  }

  function ensureOverlayHost() {
    if (window !== window.top) return false;
    if (!attached) {
      teardownOverlay();
      return false;
    }
    if (!overlayHost) buildOverlay();
    const target = overlayMountTarget();
    if (overlayHost.parentNode !== target) {
      target.appendChild(overlayHost);
    }
    return true;
  }

  function setText(el, text) {
    const value = String(text ?? "");
    if (el.textContent !== value) el.textContent = value;
  }

  function setHidden(el, hidden) {
    if (el.hidden !== hidden) el.hidden = hidden;
  }

  function setDisabled(el, disabled) {
    if (el.disabled !== disabled) el.disabled = disabled;
  }

  function setClass(el, cls, on) {
    if (el.classList.contains(cls) !== on) el.classList.toggle(cls, on);
  }

  function msgKey(m, i) {
    return m?.id != null ? `id:${m.id}` : `ix:${i}:${m?.createdAt ?? ""}:${m?.sender ?? ""}:${m?.body ?? ""}`;
  }

  function fillMessageNode(node, m) {
    const sig = `${m.kind}\u0000${m.sender ?? ""}\u0000${m.body ?? ""}`;
    if (node.__streamySig === sig) return;
    node.__streamySig = sig;
    node.className = m.kind === "system" ? "msg system" : m.kind === "reaction" ? "msg reaction" : "msg";
    node.replaceChildren();
    if (m.kind === "system") {
      node.textContent = String(m.body ?? "");
      return;
    }
    node.appendChild(h("span", { class: "msg-sender", text: String(m.sender ?? "") }));
    if (m.kind === "reaction") {
      node.appendChild(document.createTextNode(`reacted ${m.body ?? ""}`));
    } else {
      node.appendChild(h("span", { class: "msg-body", text: String(m.body ?? "") }));
    }
  }

  function patchMessages(messages) {
    const list = els.msgList;
    const visible = !minimized && list.clientHeight > 0;
    const keys = messages.map(msgKey);
    const keep = new Set(keys);

    // Remember where the reader is: pinned to the bottom, or anchored on a surviving message.
    let nearBottom = true;
    let anchor = null;
    let anchorOffset = 0;
    if (visible) {
      nearBottom = list.scrollHeight - list.scrollTop - list.clientHeight < 48;
      if (!nearBottom) {
        for (const [key, node] of msgNodes) {
          if (keep.has(key) && node.offsetTop + node.offsetHeight > list.scrollTop) {
            anchor = node;
            anchorOffset = node.offsetTop - list.scrollTop;
            break;
          }
        }
      }
    }

    for (const [key, node] of msgNodes) {
      if (!keep.has(key)) {
        node.remove();
        msgNodes.delete(key);
      }
    }
    let prev = els.msgEmpty;
    messages.forEach((m, i) => {
      const key = keys[i];
      let node = msgNodes.get(key);
      if (!node) {
        node = document.createElement("div");
        msgNodes.set(key, node);
      }
      fillMessageNode(node, m);
      if (prev.nextSibling !== node) list.insertBefore(node, prev.nextSibling);
      prev = node;
    });
    setHidden(els.msgEmpty, messages.length > 0);

    if (!visible) return;
    if (nearBottom) list.scrollTop = list.scrollHeight;
    else if (anchor) list.scrollTop = anchor.offsetTop - anchorOffset;
  }

  function renderOverlay() {
    if (!ensureOverlayHost() || !els) return;

    const code = uiState?.code || partyCode || "PARTY";
    const memberCount = uiState?.memberCount ?? 1;
    const voice = uiState?.voice || { joined: false, joining: false, muted: false, deafened: false };
    const isPlaying = uiState ? !!uiState.isPlaying : !(primary?.paused ?? true);
    const canControl = uiState ? !!uiState.canControl : true;
    const messages = Array.isArray(uiState?.messages) ? uiState.messages : [];

    setHidden(els.pill, !minimized);
    setHidden(els.panel, minimized);

    // Pill
    setText(els.pillCode, code);
    setText(els.pillCount, `· ${memberCount}`);
    setText(els.pillUnread, unreadCount > 99 ? "99+" : String(unreadCount));
    setHidden(els.pillUnread, unreadCount <= 0);
    setHidden(els.pillMute, !voice.joined);
    setClass(els.pillMute, "muted", !!voice.muted);
    setText(els.pillMute, voice.muted ? "Muted" : "Mic On");

    // Panel header + controls
    setText(els.panelCode, ` Party · ${code}`);
    setText(els.panelSub, `${memberCount} watching${uiState?.voiceCount ? ` · ${uiState.voiceCount} in voice` : ""}`);
    setDisabled(els.seekBack, !canControl);
    setDisabled(els.togglePlay, !canControl);
    setDisabled(els.seekFwd, !canControl);
    setText(els.togglePlay, isPlaying ? "Pause" : "Play");

    setHidden(els.voiceJoin, !!voice.joined);
    setDisabled(els.voiceJoin, !!voice.joining);
    setText(els.voiceJoin, voice.joining ? "Joining…" : "Join Voice");
    setHidden(els.voiceMute, !voice.joined);
    setHidden(els.voiceDeafen, !voice.joined);
    setHidden(els.voiceLeave, !voice.joined);
    setClass(els.voiceMute, "danger", !!voice.muted);
    setClass(els.voiceMute, "active", !voice.muted);
    setText(els.voiceMute, voice.muted ? "Unmute" : "Mute");
    setClass(els.voiceDeafen, "danger", !!voice.deafened);
    setText(els.voiceDeafen, voice.deafened ? "Undeafen" : "Deafen");

    patchMessages(messages);
  }

  function trackUnread(messages) {
    const next = new Set();
    messages.forEach((m, i) => {
      const key = msgKey(m, i);
      next.add(key);
      if (seenInitialized && !seenMsgKeys.has(key) && minimized && m?.kind === "chat") {
        unreadCount = Math.min(100, unreadCount + 1);
      }
    });
    seenMsgKeys = next;
    seenInitialized = true;
  }

  if (window === window.top) {
    document.addEventListener("fullscreenchange", () => {
      if (attached) ensureOverlayHost();
    });
  }

  // MARK: Video Binding & Sync

  function bindVideo(v) {
    if (primary === v) return;
    if (primary) {
      primary.removeEventListener("play", onPlay);
      primary.removeEventListener("pause", onPause);
      primary.removeEventListener("seeked", onSeeked);
      primary.removeEventListener("ratechange", onRateChange);
    }
    primary = v;
    if (primary) {
      primary.addEventListener("play", onPlay);
      primary.addEventListener("pause", onPause);
      primary.addEventListener("seeked", onSeeked);
      primary.addEventListener("ratechange", onRateChange);
      if (attached) {
        send({ type: "PLAYER_STATE", code: partyCode, frameDocId, ...currentState(primary) });
      } else {
        // Let the worker decide whether this frame's player belongs to the active party.
        send({ type: "PLAYER_READY", url: location.href, hasVideo: true });
      }
    }
  }

  function remoteSeekInFlight() {
    return Date.now() < remoteSeekUntil;
  }

  const onPlay = () => {
    if (remoteSeekInFlight()) return;
    emitLocalEvent("play");
  };
  const onPause = () => {
    if (remoteSeekInFlight()) return;
    emitLocalEvent("pause");
  };
  const onSeeked = () => {
    if (remoteSeekInFlight()) {
      // Our own seek landed; swallow the play/pause bounce MSE players fire while resuming.
      remoteSeekUntil = 0;
      applyingRemoteUntil = Math.max(applyingRemoteUntil, Date.now() + REMOTE_SEEK_SETTLE_MS);
      return;
    }
    emitLocalEvent("seek");
  };
  const onRateChange = () => {
    if (!primary) return;
    const rate = primary.playbackRate;
    if (remoteRate !== null && (Math.abs(rate - remoteRate) < 0.002 || Date.now() < remoteRateUntil)) return;
    emitLocalEvent("rate");
  };

  if (isNetflix && window === window.top) {
    window.addEventListener("message", (event) => {
      if (event.source !== window || event.data?.source !== "streamy-netflix-seek-ack") return;
      const pending = pendingNetflixSeeks.get(event.data.requestId);
      if (!pending) return;
      clearTimeout(pending.timer);
      pendingNetflixSeeks.delete(event.data.requestId);
      const ok = !!event.data.ok;
      if (!ok) remoteSeekUntil = 0;
      reportSyncResult("seek", ok, ok ? null : event.data.reason || "netflix_seek_failed", {
        value: pending.target,
        commandId: pending.commandId,
      });
    });
  }

  function seekVideo(seconds, commandId) {
    if (!primary || !Number.isFinite(seconds) || primary.readyState < 1) {
      reportSyncResult("seek", false, "not_ready", { value: seconds, commandId });
      return;
    }
    const target = Math.max(0, seconds);
    remoteSeekUntil = Date.now() + REMOTE_SEEK_MAX_MS;
    if (isNetflix) {
      const requestId = `seek-${Date.now()}-${++netflixSeekSeq}`;
      const timer = setTimeout(() => {
        if (!pendingNetflixSeeks.delete(requestId)) return;
        remoteSeekUntil = 0;
        reportSyncResult("seek", false, "no_ack", { value: target, commandId });
      }, NETFLIX_SEEK_ACK_MS);
      pendingNetflixSeeks.set(requestId, { timer, target, commandId });
      window.postMessage({ source: "streamy-netflix-seek", seconds: target, requestId }, "*");
      return;
    }
    try {
      primary.currentTime = target;
      reportSyncResult("seek", true, null, { value: target, commandId });
    } catch (err) {
      remoteSeekUntil = 0;
      reportSyncResult("seek", false, err?.name || "seek_failed", { value: target, commandId });
    }
  }

  function playVideo(commandId) {
    if (primary.readyState < 1) {
      reportSyncResult("play", false, "not_ready", { commandId });
      return;
    }
    let result;
    try {
      result = primary.play();
    } catch (err) {
      reportSyncResult("play", false, err?.name === "NotAllowedError" ? "autoplay_blocked" : "play_failed", {
        error: err?.name || null,
        commandId,
      });
      return;
    }
    if (!result || typeof result.then !== "function") {
      reportSyncResult("play", !primary.paused, primary.paused ? "play_failed" : null, { commandId });
      return;
    }
    result.then(
      () => reportSyncResult("play", true, null, { commandId }),
      (err) =>
        reportSyncResult("play", false, err?.name === "NotAllowedError" ? "autoplay_blocked" : "play_failed", {
          error: err?.name || null,
          commandId,
        })
    );
  }

  function applyCommand(action, value, commandId) {
    if (!primary || !primary.isConnected) {
      bindVideo(pickPrimaryVideo());
    }
    // Frames without a player stay silent; the worker may broadcast before a player frame is locked.
    if (!primary) return;
    if (isAdPlaying()) {
      if (action !== "rate") reportSyncResult(action, false, "ad_playing", { commandId });
      return;
    }
    if (action === "rate") {
      // Rate commands arrive every few hundred ms during drift correction; they must not open the 900ms
      // remote window, or real user play/pause/seek events would keep getting swallowed.
      const r = Number(value);
      if (Number.isFinite(r) && r >= 0.25 && r <= 4) {
        remoteRate = r;
        remoteRateUntil = Date.now() + 400;
        if (Math.abs(primary.playbackRate - r) > 0.0005) primary.playbackRate = r;
      }
      return;
    }
    applyingRemoteUntil = Date.now() + 900;

    if (action === "play") {
      playVideo(commandId);
    } else if (action === "pause") {
      primary.pause();
    } else if (action === "seek") {
      seekVideo(Number(value), commandId);
    }
  }

  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "ATTACH_PARTY") {
      if (msg.code && msg.code !== partyCode) {
        seenMsgKeys = new Set();
        seenInitialized = false;
        unreadCount = 0;
      }
      attached = true;
      partyCode = msg.code || "";
      renderOverlay();
      bindVideo(pickPrimaryVideo());
      if (primary || window === window.top) {
        send({ type: "PLAYER_STATE", code: partyCode, frameDocId, ...currentState(primary) });
      }
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "DETACH_PARTY") {
      attached = false;
      partyCode = "";
      uiState = null;
      unreadCount = 0;
      seenMsgKeys = new Set();
      seenInitialized = false;
      renderOverlay();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "PARTY_UI_STATE") {
      attached = true;
      if (msg.code) partyCode = msg.code;
      const next = msg.state;
      if (next && Array.isArray(next.messages)) trackUnread(next.messages);
      uiState = next;
      renderOverlay();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SYNC_COMMAND") {
      if (msg.expectedDocId && msg.expectedDocId !== frameDocId) {
        reportSyncResult(msg.action, false, "media_mismatch", { commandId: msg.commandId });
        sendResponse({ ok: false, reason: "media_mismatch" });
        return;
      }
      if (msg.expectedUrl && window === window.top) {
        try {
          const exp = new URL(msg.expectedUrl);
          const cur = new URL(location.href);
          const sameDoc =
            exp.origin === cur.origin &&
            exp.pathname.replace(/\/+$/, "") === cur.pathname.replace(/\/+$/, "") &&
            (exp.searchParams.get("v") ?? "") === (cur.searchParams.get("v") ?? "");
          if (!sameDoc) {
            reportSyncResult(msg.action, false, "media_mismatch", { commandId: msg.commandId });
            sendResponse({ ok: false, reason: "media_mismatch" });
            return;
          }
        } catch {
          // Ignore malformed expectedUrl.
        }
      }
      if (!attached) {
        attached = true;
        partyCode = msg.code || partyCode;
        renderOverlay();
      }
      applyCommand(msg.action, msg.value, msg.commandId);
      sendResponse({ ok: true });
      return;
    }
  });

  // Periodic scan & state heartbeat (500ms while attached).
  setInterval(() => {
    const found = pickPrimaryVideo();
    if (found && found !== primary) bindVideo(found);
    if (attached && primary && primary.isConnected) {
      const st = currentState(primary);
      const now = Date.now();
      if (
        lastReportedAt > 0 &&
        now >= applyingRemoteUntil &&
        !remoteSeekInFlight() &&
        !st.ad &&
        !st.paused &&
        lastReportedPaused === false
      ) {
        const expected = lastReportedTime + ((now - lastReportedAt) / 1000) * st.playbackRate;
        if (Math.abs(st.currentTime - expected) > 3.5) {
          emitLocalEvent("seek");
        }
      }
      lastReportedPaused = st.paused;
      lastReportedTime = st.currentTime;
      lastReportedAt = now;
      send({ type: "PLAYER_STATE", code: partyCode, frameDocId, ...st });
    }
  }, 500);

  if (window === window.top) {
    send({ type: "PLAYER_READY", url: location.href, hasVideo: false });
  }
})();

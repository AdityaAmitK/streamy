// Streamy Watch Party Sync — OTT Player Content Script + Minimizable Control/Chat/Voice Overlay
// Hooks the primary <video> element on supported streaming services and renders an isolated Shadow-DOM overlay.

(() => {
  if (window.__streamyPlayerSync) return;
  window.__streamyPlayerSync = true;

  const isNetflix = location.hostname === "netflix.com" || location.hostname.endsWith(".netflix.com");
  const REACTIONS = ["🔥", "😂", "😱", "👏", "❤️"];

  let primary = null;
  let partyCode = "";
  let attached = false;
  let applyingRemoteUntil = 0;
  // Last playbackRate set by the party (including sync micro-nudges); a ratechange to it is ours, never the user's.
  let remoteRate = null;
  let remoteRateUntil = 0;
  let lastReportedPaused = null;
  let lastReportedTime = 0;
  let lastReportedAt = 0;

  // Overlay state (top frame only)
  let overlayHost = null;
  let overlayShadow = null;
  let uiState = null;
  let minimized = true;
  let unreadCount = 0;
  let lastSeenMsgId = null;

  // Inject Netflix page-world seek helper once on netflix.com.
  if (isNetflix && window === window.top) {
    try {
      const script = document.createElement("script");
      script.src = chrome.runtime.getURL("netflix-seek.js");
      (document.head || document.documentElement).appendChild(script);
    } catch (_) {}
  }

  function isAdPlaying() {
    if (document.querySelector(".ad-showing, .ad-interrupting")) return true;
    const adNode = document.querySelector(
      'div[playeradtag="ad"], [class*="ima-ad" i], [class*="ad-container" i]'
    );
    if (adNode instanceof HTMLElement && adNode.offsetWidth > 0 && adNode.offsetHeight > 0) {
      return !!adNode.querySelector("video");
    }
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

  function currentState(video) {
    const v = video || primary;
    if (!v || !v.isConnected) {
      return { hasVideo: false, currentTime: 0, duration: 0, paused: true, playbackRate: 1, buffering: false };
    }
    return {
      hasVideo: true,
      currentTime: Number.isFinite(v.currentTime) ? v.currentTime : 0,
      duration: Number.isFinite(v.duration) ? v.duration : 0,
      paused: !!v.paused,
      playbackRate: Number.isFinite(v.playbackRate) && v.playbackRate > 0 ? v.playbackRate : 1,
      buffering: v.readyState < 3 && !v.paused,
    };
  }

  function emitLocalEvent(event) {
    if (!attached || !primary || Date.now() < applyingRemoteUntil || isAdPlaying()) return;
    const st = currentState(primary);
    lastReportedPaused = st.paused;
    lastReportedTime = st.currentTime;
    lastReportedAt = Date.now();
    send({ type: "MEDIA_EVENT", event, ...st });
  }

  // MARK: Shadow-DOM Minimizable Overlay (Top Frame)

  function overlayMountTarget() {
    return document.fullscreenElement || document.documentElement;
  }

  function ensureOverlayHost() {
    if (window !== window.top) return false;
    if (!attached) {
      overlayHost?.remove();
      overlayHost = null;
      overlayShadow = null;
      return false;
    }
    const target = overlayMountTarget();
    if (!overlayHost) {
      overlayHost = document.createElement("div");
      overlayHost.id = "streamy-watch-party-overlay";
      overlayHost.style.cssText = "position:fixed;inset:0;pointer-events:none;z-index:2147483647;";
      overlayShadow = overlayHost.attachShadow({ mode: "open" });

      const style = document.createElement("style");
      style.textContent = `
        * { box-sizing: border-box; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; }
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

      const container = document.createElement("div");
      container.id = "root";
      overlayShadow.appendChild(container);
    }
    if (overlayHost.parentNode !== target) {
      target.appendChild(overlayHost);
    }
    return true;
  }

  function escapeHtml(str) {
    return String(str || "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function renderOverlay() {
    if (!ensureOverlayHost() || !overlayShadow) return;
    const root = overlayShadow.getElementById("root");
    if (!root) return;

    const code = uiState?.code || partyCode || "PARTY";
    const memberCount = uiState?.memberCount ?? 1;
    const voice = uiState?.voice || { joined: false, joining: false, muted: false, deafened: false };
    const isPlaying = uiState ? !!uiState.isPlaying : !(primary?.paused ?? true);
    const canControl = uiState ? !!uiState.canControl : true;
    const messages = uiState?.messages || [];

    if (minimized) {
      root.innerHTML = `
        <div class="pill" id="expand-pill" title="Expand Streamy Watch Party overlay">
          <span class="dot"></span>
          <span>${escapeHtml(code)}</span>
          <span style="color:#a1a1aa">· ${memberCount}</span>
          ${unreadCount > 0 ? `<span class="unread">${unreadCount}</span>` : ""}
          ${
            voice.joined
              ? `<button class="pill-btn ${voice.muted ? "muted" : ""}" id="pill-mute" type="button">${voice.muted ? "Muted" : "Mic On"}</button>`
              : ""
          }
        </div>
      `;
      root.getElementById?.("expand-pill");
      const pill = root.querySelector("#expand-pill");
      const pillMute = root.querySelector("#pill-mute");
      pillMute?.addEventListener("click", (e) => {
        e.stopPropagation();
        sendOverlayAction({ action: "voice_mute", muted: !voice.muted });
      });
      pill?.addEventListener("click", () => {
        minimized = false;
        unreadCount = 0;
        renderOverlay();
      });
      return;
    }

    const prevInput = root.querySelector("#chat-input");
    const draft = prevInput instanceof HTMLInputElement ? prevInput.value : "";
    const hadFocus = overlayShadow.activeElement === prevInput;

    const msgHtml =
      messages.length === 0
        ? `<div class="empty">No messages yet. Say hi!</div>`
        : messages
            .map((m) => {
              if (m.kind === "system") {
                return `<div class="msg system">${escapeHtml(m.body)}</div>`;
              }
              if (m.kind === "reaction") {
                return `<div class="msg reaction"><span class="msg-sender">${escapeHtml(m.sender)}</span>reacted ${escapeHtml(m.body)}</div>`;
              }
              return `<div class="msg"><span class="msg-sender">${escapeHtml(m.sender)}</span><span class="msg-body">${escapeHtml(m.body)}</span></div>`;
            })
            .join("");

    root.innerHTML = `
      <div class="panel">
        <div class="head">
          <div class="head-title">
            <div class="head-code"><span class="dot"></span> Party · ${escapeHtml(code)}</div>
            <div class="head-sub">${memberCount} watching${uiState?.voiceCount ? ` · ${uiState.voiceCount} in voice` : ""}</div>
          </div>
          <button class="icon-btn" id="focus-tab" type="button" title="Switch to Streamy tab">Tab</button>
          <button class="icon-btn" id="min-btn" type="button" title="Minimize overlay">—</button>
        </div>

        <div class="bar">
          <span class="bar-label">Playback</span>
          <div class="bar-group">
            <button class="icon-btn" id="seek-back" type="button" ${canControl ? "" : "disabled"}>−10s</button>
            <button class="icon-btn primary" id="toggle-play" type="button" ${canControl ? "" : "disabled"}>${isPlaying ? "Pause" : "Play"}</button>
            <button class="icon-btn" id="seek-fwd" type="button" ${canControl ? "" : "disabled"}>+10s</button>
          </div>
        </div>

        <div class="bar">
          <span class="bar-label">Voice</span>
          <div class="bar-group">
            ${
              voice.joined
                ? `
                  <button class="icon-btn ${voice.muted ? "danger" : "active"}" id="voice-mute" type="button">${voice.muted ? "Unmute" : "Mute"}</button>
                  <button class="icon-btn ${voice.deafened ? "danger" : ""}" id="voice-deafen" type="button">${voice.deafened ? "Undeafen" : "Deafen"}</button>
                  <button class="icon-btn danger" id="voice-leave" type="button">Leave</button>
                `
                : `<button class="icon-btn primary" id="voice-join" type="button" ${voice.joining ? "disabled" : ""}>${voice.joining ? "Joining…" : "Join Voice"}</button>`
            }
          </div>
        </div>

        <div class="messages" id="msg-list">${msgHtml}</div>

        <div class="reactions">
          ${REACTIONS.map((e) => `<button class="react-btn" data-emoji="${e}" type="button">${e}</button>`).join("")}
        </div>

        <form class="composer" id="chat-form">
          <input id="chat-input" type="text" placeholder="Message party…" maxlength="300" autocomplete="off" />
          <button class="icon-btn primary" type="submit">Send</button>
        </form>
      </div>
    `;

    const msgList = root.querySelector("#msg-list");
    if (msgList) msgList.scrollTop = msgList.scrollHeight;

    const input = root.querySelector("#chat-input");
    if (input instanceof HTMLInputElement) {
      input.value = draft;
      if (hadFocus) input.focus();
      // Prevent OTT player shortcuts (Space, F, M, J, K, L, Arrows) while typing in chat.
      for (const evt of ["keydown", "keyup", "keypress"]) {
        input.addEventListener(evt, (e) => e.stopPropagation());
      }
    }

    root.querySelector("#min-btn")?.addEventListener("click", () => {
      minimized = true;
      renderOverlay();
    });
    root.querySelector("#focus-tab")?.addEventListener("click", () => {
      sendOverlayAction({ action: "focus_party_tab" });
    });
    root.querySelector("#seek-back")?.addEventListener("click", () => {
      sendOverlayAction({ action: "seek_rel", delta: -10 });
    });
    root.querySelector("#seek-fwd")?.addEventListener("click", () => {
      sendOverlayAction({ action: "seek_rel", delta: 10 });
    });
    root.querySelector("#toggle-play")?.addEventListener("click", () => {
      sendOverlayAction({ action: "toggle_play" });
    });
    root.querySelector("#voice-join")?.addEventListener("click", () => {
      sendOverlayAction({ action: "voice_join" });
    });
    root.querySelector("#voice-leave")?.addEventListener("click", () => {
      sendOverlayAction({ action: "voice_leave" });
    });
    root.querySelector("#voice-mute")?.addEventListener("click", () => {
      sendOverlayAction({ action: "voice_mute", muted: !voice.muted });
    });
    root.querySelector("#voice-deafen")?.addEventListener("click", () => {
      sendOverlayAction({ action: "voice_deafen", deafened: !voice.deafened });
    });
    root.querySelectorAll(".react-btn").forEach((btn) => {
      btn.addEventListener("click", () => {
        const emoji = btn.getAttribute("data-emoji");
        if (emoji) sendOverlayAction({ action: "send_reaction", emoji });
      });
    });
    root.querySelector("#chat-form")?.addEventListener("submit", (e) => {
      e.preventDefault();
      if (!(input instanceof HTMLInputElement)) return;
      const body = input.value.trim();
      if (!body) return;
      input.value = "";
      sendOverlayAction({ action: "send_chat", body });
    });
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
        send({ type: "PLAYER_STATE", ...currentState(primary) });
      }
    }
  }

  const onPlay = () => emitLocalEvent("play");
  const onPause = () => emitLocalEvent("pause");
  const onSeeked = () => emitLocalEvent("seek");
  const onRateChange = () => {
    if (!primary) return;
    const rate = primary.playbackRate;
    if (remoteRate !== null && (Math.abs(rate - remoteRate) < 0.002 || Date.now() < remoteRateUntil)) return;
    emitLocalEvent("rate");
  };

  function seekVideo(seconds) {
    if (!primary || !Number.isFinite(seconds) || primary.readyState < 1) return;
    const target = Math.max(0, seconds);
    if (isNetflix) {
      window.postMessage({ source: "streamy-netflix-seek", seconds: target }, "*");
    } else {
      try {
        primary.currentTime = target;
      } catch (_) {}
    }
  }

  function applyCommand(action, value) {
    if (!primary || !primary.isConnected) {
      bindVideo(pickPrimaryVideo());
    }
    if (!primary || isAdPlaying()) return;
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
      if (primary.readyState >= 1) void primary.play().catch(() => {});
    } else if (action === "pause") {
      primary.pause();
    } else if (action === "seek") {
      seekVideo(Number(value));
    }
  }

  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "ATTACH_PARTY") {
      attached = true;
      partyCode = msg.code || "";
      renderOverlay();
      bindVideo(pickPrimaryVideo());
      send({ type: "PLAYER_STATE", ...currentState(primary) });
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "DETACH_PARTY") {
      attached = false;
      partyCode = "";
      uiState = null;
      unreadCount = 0;
      lastSeenMsgId = null;
      renderOverlay();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "PARTY_UI_STATE") {
      attached = true;
      if (msg.code) partyCode = msg.code;
      const next = msg.state;
      if (next && Array.isArray(next.messages) && next.messages.length > 0) {
        const newest = next.messages[next.messages.length - 1];
        if (lastSeenMsgId && newest.id !== lastSeenMsgId && minimized && newest.kind === "chat") {
          unreadCount = Math.min(99, unreadCount + 1);
        }
        lastSeenMsgId = newest.id;
      }
      uiState = next;
      renderOverlay();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SYNC_COMMAND") {
      if (!attached) {
        attached = true;
        partyCode = msg.code || partyCode;
        renderOverlay();
      }
      applyCommand(msg.action, msg.value);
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
        !isAdPlaying() &&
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
      send({ type: "PLAYER_STATE", ...st });
    }
  }, 500);

  if (window === window.top) {
    send({ type: "PLAYER_READY", url: location.href });
  }
})();

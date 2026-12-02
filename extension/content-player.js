// Streamy Watch Party Sync — OTT Player Content Script
// Hooks the primary <video> element on supported streaming services and syncs with the Streamy Watch Party tab.

(() => {
  if (window.__streamyPlayerSync) return;
  window.__streamyPlayerSync = true;

  const isNetflix = location.hostname === "netflix.com" || location.hostname.endsWith(".netflix.com");
  let primary = null;
  let partyCode = "";
  let attached = false;
  let applyingRemoteUntil = 0;
  let lastReportedPaused = null;
  let lastReportedTime = 0;
  let lastReportedAt = 0;
  let badgeEl = null;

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

  function updateBadge() {
    if (window !== window.top) return;
    if (!attached) {
      badgeEl?.remove();
      badgeEl = null;
      return;
    }
    if (!badgeEl) {
      badgeEl = document.createElement("div");
      badgeEl.style.cssText = [
        "position:fixed",
        "right:14px",
        "bottom:14px",
        "z-index:2147483647",
        "padding:6px 11px",
        "border-radius:999px",
        "background:rgba(24,24,27,0.86)",
        "color:#f4f4f5",
        "font:600 12px/1 -apple-system,BlinkMacSystemFont,sans-serif",
        "letter-spacing:0.01em",
        "box-shadow:0 4px 16px rgba(0,0,0,0.35)",
        "border:1px solid rgba(255,255,255,0.12)",
        "backdrop-filter:blur(10px)",
        "pointer-events:none",
        "display:flex",
        "align-items:center",
        "gap:6px",
        "transition:opacity 0.2s ease",
      ].join(";");
      document.documentElement.appendChild(badgeEl);
    }
    badgeEl.textContent = partyCode ? `● Streamy Party · ${partyCode}` : "● Streamy Party Synced";
  }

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
  const onRateChange = () => emitLocalEvent("rate");

  function seekVideo(seconds) {
    if (!primary || !Number.isFinite(seconds)) return;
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
    applyingRemoteUntil = Date.now() + 900;

    if (action === "play") {
      void primary.play().catch(() => {});
    } else if (action === "pause") {
      primary.pause();
    } else if (action === "seek") {
      seekVideo(Number(value));
    } else if (action === "rate") {
      const r = Number(value);
      if (Number.isFinite(r) && r >= 0.25 && r <= 4) {
        primary.playbackRate = r;
      }
    }
  }

  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "ATTACH_PARTY") {
      attached = true;
      partyCode = msg.code || "";
      updateBadge();
      bindVideo(pickPrimaryVideo());
      send({ type: "PLAYER_STATE", ...currentState(primary) });
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "DETACH_PARTY") {
      attached = false;
      partyCode = "";
      updateBadge();
      sendResponse({ ok: true });
      return;
    }
    if (msg.type === "SYNC_COMMAND") {
      if (!attached) {
        attached = true;
        partyCode = msg.code || partyCode;
        updateBadge();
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
      // Detect silent seeks (e.g. player scrubbing without firing seeked in some wrappers).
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

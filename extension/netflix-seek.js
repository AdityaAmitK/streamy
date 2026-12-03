// Page-world Netflix seek helper (Netflix's EME player ignores direct video.currentTime writes).
// Every request is acknowledged so the content script never assumes a failed seek succeeded.
(() => {
  if (window.__streamyNetflixSeekInstalled) return;
  window.__streamyNetflixSeekInstalled = true;

  function ack(requestId, ok, reason) {
    window.postMessage({ source: "streamy-netflix-seek-ack", requestId, ok, reason: reason || null }, "*");
  }

  window.addEventListener("message", (event) => {
    if (event.source !== window || event.data?.source !== "streamy-netflix-seek") return;
    const requestId = event.data.requestId ?? null;
    const seconds = Number(event.data.seconds);
    if (!Number.isFinite(seconds)) {
      ack(requestId, false, "bad_target");
      return;
    }
    const targetMs = Math.max(0, Math.round(seconds * 1000));
    try {
      const api = window.netflix?.appContext?.state?.playerApp?.getAPI?.()?.videoPlayer;
      if (!api) {
        ack(requestId, false, "no_player_api");
        return;
      }
      const ids = api.getAllPlayerSessionIds?.() || [];
      const sessionId = ids.find((id) => id.startsWith("watch-")) || ids[0];
      if (!sessionId) {
        ack(requestId, false, "no_session");
        return;
      }
      const player = api.getVideoPlayerBySessionId(sessionId);
      if (typeof player?.seek !== "function") {
        ack(requestId, false, "no_player");
        return;
      }
      player.seek(targetMs);
      ack(requestId, true);
    } catch (err) {
      ack(requestId, false, err?.name || "error");
    }
  });
})();

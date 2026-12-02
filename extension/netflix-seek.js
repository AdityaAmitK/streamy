// Page-world Netflix seek helper (Netflix's EME player ignores direct video.currentTime writes).
(() => {
  if (window.__streamyNetflixSeekInstalled) return;
  window.__streamyNetflixSeekInstalled = true;

  window.addEventListener("message", (event) => {
    if (event.source !== window || event.data?.source !== "streamy-netflix-seek") return;
    const targetMs = Math.max(0, Math.round(Number(event.data.seconds) * 1000));
    try {
      const api = window.netflix?.appContext?.state?.playerApp?.getAPI?.()?.videoPlayer;
      if (!api) return;
      const ids = api.getAllPlayerSessionIds?.() || [];
      const sessionId = ids.find((id) => id.startsWith("watch-")) || ids[0];
      if (!sessionId) return;
      const player = api.getVideoPlayerBySessionId(sessionId);
      player?.seek?.(targetMs);
    } catch (_) {}
  });
})();

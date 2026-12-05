namespace Streamy
{
    internal static class Scripts
    {
        public const string PlayerBridgeScript = @"
(() => {
  if (window.__streamyPlayerBridge) return;
  window.__streamyPlayerBridge = true;
  const isTop = window === window.top;
  const frameId = Math.random().toString(36).slice(2);

  const adSelectors = {
    prime: '.atvwebplayersdk-adtimeindicator-text, .atvwebplayersdk-ad-timer, .atvwebplayersdk-adinfo',
    hotstar: '[playeradtag=""ad""], [data-testid=""ad-countdown""], .ad-timer',
    ima: '[playeradtag=""ad""], [class*=""ima-ad"" i] iframe, [class*=""ima-ad"" i] video, [id^=""ima-ad-container""] iframe',
  };

  function isAdPlaying() {
    const host = location.hostname;
    const on = (domain) => host === domain || host.endsWith('.' + domain);
    if (on('youtube.com') || on('youtu.be')) {
      return !!document.querySelector('.ad-showing, .ad-interrupting');
    }
    let selectors;
    if (on('primevideo.com') || on('amazon.com') || on('amazon.in') || on('amazon.co.uk')) {
      selectors = adSelectors.prime + ', ' + adSelectors.ima;
    } else if (on('hotstar.com') || on('jiohotstar.com')) {
      selectors = adSelectors.hotstar + ', ' + adSelectors.ima;
    } else if (on('netflix.com') || on('sonyliv.com') || on('zee5.com')) {
      selectors = adSelectors.ima;
    } else {
      return false;
    }
    return Array.from(document.querySelectorAll(selectors)).some((element) => {
      const { width, height } = element.getBoundingClientRect();
      return width > 0 && height > 0 && (!element.checkVisibility || element.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
    });
  }

  const hasNetflixSeek = location.hostname === 'netflix.com' || location.hostname.endsWith('.netflix.com');
  let zoomToFill = false;
  let video;
  let pinnedHref = '';
  let waiting = false;
  let wasAd = false;
  let suppressSeekBounceUntil = 0;
  let lastLocalIntentUntil = 0;
  let lastTrustedInputAt = 0;
  let mediaChangedAt = performance.now();
  const remote = new Map();
  const events = new Map([['play', 'play'], ['pause', 'pause'], ['seeked', 'seek'], ['ratechange', 'rate']]);
  for (const ev of ['pointerdown', 'keydown']) {
    window.addEventListener(ev, (e) => { if (e.isTrusted) lastTrustedInputAt = performance.now(); }, true);
  }

  function collectVideos(root, out) {
    if (!root) return;
    const list = root.querySelectorAll ? root.querySelectorAll('video') : [];
    for (const v of list) out.push(v);
    const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
    for (const el of all) {
      if (el.shadowRoot) collectVideos(el.shadowRoot, out);
    }
  }

  function isElementVisible(element) {
    const r = element.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0 || r.bottom <= 0 || r.right <= 0) return false;
    if (element.checkVisibility && !element.checkVisibility({ opacityProperty: true, visibilityProperty: true })) return false;
    return true;
  }

  function findVideo() {
    const all = [];
    collectVideos(document, all);
    const videos = all.filter((element) => element.isConnected && element.readyState > 0 && isElementVisible(element));
    // Invalidate pinned video on SPA URL change so navigating to a new episode/video picks up the new player.
    if (pinnedHref !== location.href) {
      video = undefined;
      pinnedHref = location.href;
      mediaChangedAt = performance.now();
    }
    // Keep the pinned main content video when it is still connected and visible so pausing it
    // never causes a secondary playing video/preview to steal focus and drop the pause event.
    if (video && video.isConnected && video.readyState > 0 && isElementVisible(video)) {
      const r = video.getBoundingClientRect();
      if (r.width * r.height >= 40000) return video;
    }
    const score = (element) => {
      const rect = element.getBoundingClientRect();
      const area = Math.max(0, rect.width) * Math.max(0, rect.height);
      const longContent = Number.isFinite(element.duration) && element.duration > 30 ? 1e7 : 0;
      const liveContent = element.duration === Infinity ? 1e7 : 0;
      const playing = !element.paused ? 1e5 : 0;
      return longContent + liveContent + area + playing;
    };
    const next = videos.sort((left, right) => score(right) - score(left))[0];
    if (next !== video) {
      remote.clear();
      waiting = false;
      mediaChangedAt = performance.now();
      if (next && zoomToFill) next.style.objectFit = 'cover';
    }
    video = next;
    return video;
  }

  function sendState(payload) {
    try {
      let topHref = location.href;
      try { if (!isTop && window.top && window.top.location.href) topHref = window.top.location.href; } catch {}
      window.chrome.webview.postMessage({ channel: 'state', frameId, isTop, url: topHref, title: document.title, payload });
    } catch {}
  }

  function report(action) {
    const target = findVideo();
    // Subframes only report when they actually own a video element so they don't overwrite the top frame's state.
    if (!isTop && !target) return;
    const ad = isAdPlaying();
    const isLive = !!target && (target.duration === Infinity ||
      ((location.hostname === 'hotstar.com' || location.hostname.endsWith('.hotstar.com') ||
        location.hostname === 'jiohotstar.com' || location.hostname.endsWith('.jiohotstar.com')) &&
       location.pathname.endsWith('/live/watch')));
    const duration = target && Number.isFinite(target.duration) ? target.duration : 0;
    if (ad || ad !== wasAd) {
      action = undefined;
      remote.clear();
    }
    wasAd = ad;
    const expected = action && remote.get(action);
    if (action && expected && target) {
      remote.delete(action);
      const actual = action === 'rate' ? target.playbackRate : target.currentTime;
      const matches = action === 'play' || action === 'pause' || Math.abs(actual - expected.value) < (action === 'seek' ? 0.5 : 0.0005);
      if (matches && performance.now() <= expected.expires) action = undefined;
    }
    if ((action === 'play' || action === 'pause') && performance.now() < suppressSeekBounceUntil) {
      action = undefined;
    }
    // Only emit MEDIA_EVENT for genuine user-activated actions or native WPF local toolbar/shortcut commands.
    const nowPerf = performance.now();
    const isLocalToolbar = nowPerf <= lastLocalIntentUntil;
    const isRecentTrustedInput = (nowPerf - lastTrustedInputAt <= 1200) && (nowPerf - mediaChangedAt > 1800);
    if (action && !isLocalToolbar && !isRecentTrustedInput) {
      action = undefined;
    }
    sendState({
      type: action ? 'MEDIA_EVENT' : 'PLAYER_STATE',
      event: action,
      hasVideo: !!target,
      ready: !!target && !ad && (duration > 0 || isLive) && target.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA,
      currentTime: target?.currentTime ?? 0,
      duration,
      isLive,
      paused: target?.paused ?? true,
      muted: target?.muted ?? false,
      playbackRate: target?.playbackRate ?? 1,
      zoomToFill,
      ad,
      adPlaying: ad,
      buffering: !!target && !target.ended && (target.seeking ||
        (!target.paused && (waiting || target.readyState < HTMLMediaElement.HAVE_FUTURE_DATA))),
    });
  }

  for (const [name, action] of events) {
    document.addEventListener(name, (event) => {
      const target = findVideo();
      if (target && event.target === target) report(action);
    }, true);
  }
  for (const name of ['waiting', 'playing', 'canplay']) {
    document.addEventListener(name, (event) => {
      if (event.target !== findVideo()) return;
      waiting = name === 'waiting';
      report();
    }, true);
  }
  setInterval(() => report(), 250);

  window.chrome.webview.addEventListener('message', async (event) => {
    const msg = event.data;
    if (!msg || typeof msg !== 'object') return;
    if (msg.channel !== 'control') return;
    if (msg.targetFrameId && msg.targetFrameId !== frameId) return;

    const { action, value, commandId, local } = msg;
    const isLocal = local === true;
    const result = (ok, reason, error) => {
      if (commandId !== undefined) sendState({ type: 'SYNC_RESULT', action, commandId, ok, reason, error });
    };
    // Only remote party sync commands suppress their own echo; local toolbar/shortcut actions MUST emit MEDIA_EVENT.
    const expect = (number = 0) => {
      if (!isLocal) remote.set(action, { value: number, expires: performance.now() + 2000 });
    };

    let cancelNetflixSeekAck;
    try {
      const target = findVideo();
      if (!target) return result(false, 'not_ready');
      if (action === 'mute') {
        target.muted = !target.muted;
        report();
        return result(true);
      }
      if (action === 'zoom') {
        zoomToFill = !zoomToFill;
        target.style.objectFit = zoomToFill ? 'cover' : 'contain';
        report();
        return result(true);
      }
      if (isAdPlaying()) return result(false, 'ad_playing');
      if (isLocal && (action === 'play' || action === 'pause' || action === 'seek' || action === 'rate')) {
        lastLocalIntentUntil = performance.now() + 1200;
      }
      const ytPlayer = document.getElementById('movie_player');
      const isLiveNow = target.duration === Infinity ||
        ((location.hostname === 'hotstar.com' || location.hostname.endsWith('.hotstar.com') ||
          location.hostname === 'jiohotstar.com' || location.hostname.endsWith('.jiohotstar.com')) &&
         location.pathname.endsWith('/live/watch'));
      if (action === 'play') {
        expect();
        if (ytPlayer && typeof ytPlayer.playVideo === 'function') ytPlayer.playVideo();
        else if (target.paused) await target.play();
      } else if (action === 'pause') {
        expect();
        if (ytPlayer && typeof ytPlayer.pauseVideo === 'function') ytPlayer.pauseVideo();
        else target.pause();
      } else if (action === 'seek' && value !== undefined) {
        if (isLiveNow && !isLocal) return result(true);
        let minS = 0;
        let maxS = Number.isFinite(target.duration) ? target.duration : Math.max(0, value);
        if (target.seekable && target.seekable.length > 0) {
          minS = target.seekable.start(0);
          maxS = target.seekable.end(target.seekable.length - 1);
        }
        const seconds = Math.min(Math.max(minS, value), maxS);
        if (Math.abs(target.currentTime - seconds) < 0.001) return result(true);
        if (!isLocal) suppressSeekBounceUntil = performance.now() + 750;
        expect(seconds);
        if (ytPlayer && typeof ytPlayer.seekTo === 'function') {
          ytPlayer.seekTo(seconds, true);
        } else if (hasNetflixSeek) {
          if (commandId !== undefined) {
            const listener = new AbortController();
            const timeout = setTimeout(() => {
              listener.abort();
              result(false, 'no_ack');
            }, 1000);
            const cancelAck = () => {
              clearTimeout(timeout);
              listener.abort();
            };
            cancelNetflixSeekAck = cancelAck;
            window.addEventListener('message', (ackEvent) => {
              if (ackEvent.source !== window || ackEvent.origin !== location.origin ||
                  ackEvent.data?.source !== 'streamy-netflix-seek-ack' || ackEvent.data.requestId !== commandId) return;
              cancelAck();
              result(ackEvent.data.ok === true, typeof ackEvent.data.reason === 'string' ? ackEvent.data.reason : undefined);
            }, { signal: listener.signal });
          }
          window.postMessage({ source: 'streamy-netflix-seek', seconds, requestId: commandId }, location.origin);
          return;
        }
        target.currentTime = seconds;
        return result(true);
      } else if (action === 'rate' && value !== undefined && Math.abs(target.playbackRate - value) >= 0.0005) {
        expect(value);
        target.playbackRate = value;
      }
      result(true);
    } catch (error) {
      if (cancelNetflixSeekAck) cancelNetflixSeekAck();
      remote.delete(action);
      const name = error instanceof Error ? error.name : undefined;
      result(false, action === 'play' && name === 'NotAllowedError' ? 'autoplay_blocked' : action + '_failed', name);
      report();
    }
  });

})();
";
    }
}

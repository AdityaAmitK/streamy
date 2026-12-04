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

  let hasNetflixSeek = false;
  let payloadApplied = false;
  let zoomToFill = false;
  let video;
  let waiting = false;
  let wasAd = false;
  let suppressSeekBounceUntil = 0;
  const remote = new Map();
  const events = new Map([['play', 'play'], ['pause', 'pause'], ['seeked', 'seek'], ['ratechange', 'rate']]);

  function collectVideos(root, out) {
    if (!root) return;
    const list = root.querySelectorAll ? root.querySelectorAll('video') : [];
    for (const v of list) out.push(v);
    const all = root.querySelectorAll ? root.querySelectorAll('*') : [];
    for (const el of all) {
      if (el.shadowRoot) collectVideos(el.shadowRoot, out);
    }
  }

  function findVideo() {
    const all = [];
    collectVideos(document, all);
    const videos = all.filter((element) => element.isConnected && element.readyState > 0);
    const score = (element) => {
      const rect = element.getBoundingClientRect();
      const area = Math.max(0, rect.width) * Math.max(0, rect.height);
      const longContent = Number.isFinite(element.duration) && element.duration > 30 ? 1e7 : 0;
      const playing = !element.paused ? 1e6 : 0;
      return longContent + playing + area;
    };
    const next = videos.sort((left, right) => score(right) - score(left))[0];
    if (next !== video) {
      remote.clear();
      waiting = false;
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
    sendState({
      type: action ? 'MEDIA_EVENT' : 'PLAYER_STATE',
      event: action,
      hasVideo: !!target,
      ready: !!target && !ad && duration > 0 && target.readyState >= HTMLMediaElement.HAVE_CURRENT_DATA,
      currentTime: target?.currentTime ?? 0,
      duration,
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

  function injectCss(css) {
    if (!css) return;
    const add = () => {
      if (document.querySelector('style[data-streamy-adguard]')) return;
      const style = document.createElement('style');
      style.dataset.streamyAdguard = '1';
      style.textContent = css;
      (document.head || document.documentElement).appendChild(style);
    };
    if (document.head || document.documentElement) add();
    else document.addEventListener('DOMContentLoaded', add, { once: true });
  }

  function runScript(code) {
    if (!code) return;
    try { (0, eval)(code); } catch {}
  }

  window.__streamyApplyPayload = (payload) => {
    if (!payload || payloadApplied) return;
    payloadApplied = true;
    if (payload.css) injectCss(payload.css);
    if (payload.imaStub) runScript(payload.imaStub);
    if (payload.scriptlets) runScript(payload.scriptlets);
    if (payload.netflixSeek) {
      hasNetflixSeek = true;
      runScript(payload.netflixSeek);
    }
  };

  window.chrome.webview.addEventListener('message', async (event) => {
    const msg = event.data;
    if (!msg || typeof msg !== 'object') return;
    if (msg.channel === 'payload') {
      window.__streamyApplyPayload(msg.payload);
      return;
    }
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
      if (action === 'play' && target.paused) {
        expect();
        await target.play();
      } else if (action === 'pause' && !target.paused) {
        expect();
        target.pause();
      } else if (action === 'seek' && value !== undefined) {
        const seconds = Number.isFinite(target.duration) ? Math.min(Math.max(0, value), target.duration) : Math.max(0, value);
        if (Math.abs(target.currentTime - seconds) < 0.001) return result(true);
        if (!isLocal) suppressSeekBounceUntil = performance.now() + 750;
        expect(seconds);
        if (hasNetflixSeek) {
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

  if (isTop) {
    const announceReady = () => {
      if (!payloadApplied) {
        try { window.chrome.webview.postMessage({ channel: 'ready', url: location.href }); } catch {}
      }
    };
    announceReady();
    document.addEventListener('DOMContentLoaded', announceReady, { once: true });
  }
})();
";
    }
}

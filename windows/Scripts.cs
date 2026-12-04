namespace Streamy
{
    internal static class Scripts
    {
        public const string MainBridgeScript = @"
(() => {
  if (window !== window.top || location.origin !== 'https://streamy.adityakinjawadekar.com') return;
  const version = '1.4.0';
  const reply = (message) => {
    window.postMessage({ ...message, source: 'streamy-extension' }, location.origin);
  };
  const announce = () => {
    document.documentElement.dataset.streamyExtension = version;
    document.documentElement.dataset.streamyDesktop = '1';
    reply({ type: 'READY', version, native: true });
  };
  if (document.documentElement) announce();
  else document.addEventListener('DOMContentLoaded', announce, { once: true });

  window.addEventListener('message', (event) => {
    if (event.source !== window || event.origin !== location.origin || event.data?.source !== 'streamy-web') return;
    switch (event.data.type) {
      case 'PING':
        reply({ type: 'PONG', version, native: true });
        break;
      case 'PARTY_REGISTER':
      case 'PARTY_UPDATE_MEDIA':
      case 'LEAVE_PARTY':
      case 'OPEN_MEDIA':
      case 'SYNC_COMMAND':
        window.chrome.webview.postMessage(event.data);
        break;
    }
  });

  window.chrome.webview.addEventListener('message', (event) => {
    if (event.data && typeof event.data === 'object') {
      reply(event.data);
    }
  });
})();
";

        public const string PlayerBridgeScript = @"
(() => {
  if (window !== window.top || window.__streamyPlayerBridge) return;
  window.__streamyPlayerBridge = true;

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
  let video;
  let waiting = false;
  let wasAd = false;
  let suppressSeekBounceUntil = 0;
  const remote = new Map();
  const events = new Map([['play', 'play'], ['pause', 'pause'], ['seeked', 'seek'], ['ratechange', 'rate']]);

  function findVideo() {
    const videos = Array.from(document.querySelectorAll('video')).filter((element) => element.readyState > 0);
    const area = (element) => element.clientWidth * element.clientHeight;
    const next = videos.sort((left, right) => area(right) - area(left) || Number(left.paused) - Number(right.paused))[0];
    if (next !== video) {
      remote.clear();
      waiting = false;
    }
    video = next;
    return video;
  }

  function sendState(payload) {
    try {
      window.chrome.webview.postMessage({ channel: 'state', payload });
    } catch {}
  }

  function report(action) {
    const target = findVideo();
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
      playbackRate: target?.playbackRate ?? 1,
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
    if (!payload) return;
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
    const { action, value, commandId } = msg;
    const result = (ok, reason, error) => {
      if (commandId !== undefined) sendState({ type: 'SYNC_RESULT', action, commandId, ok, reason, error });
    };
    const expect = (number = 0) => remote.set(action, { value: number, expires: performance.now() + 2000 });
    let cancelNetflixSeekAck;
    try {
      const target = findVideo();
      if (!target) return result(false, 'not_ready');
      if (isAdPlaying()) return result(false, 'ad_playing');
      if (action === 'play' && target.paused) {
        expect();
        await target.play();
      } else if (action === 'pause' && !target.paused) {
        expect();
        target.pause();
      } else if (action === 'seek' && value !== undefined) {
        const seconds = Number.isFinite(target.duration) ? Math.min(value, target.duration) : value;
        if (Math.abs(target.currentTime - seconds) < 0.001) return result(true);
        suppressSeekBounceUntil = performance.now() + 750;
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

  window.chrome.webview.postMessage({ channel: 'ready' });
})();
";
    }
}

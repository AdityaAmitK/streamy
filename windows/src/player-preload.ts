import { ipcRenderer, webFrame } from 'electron';

type PlaybackAction = 'play' | 'pause' | 'seek' | 'rate';

const adSelectors = {
  prime: '.atvwebplayersdk-adtimeindicator-text, .atvwebplayersdk-ad-timer, .atvwebplayersdk-adinfo',
  hotstar: '[playeradtag="ad"], [data-testid="ad-countdown"], .ad-timer',
  ima: '[playeradtag="ad"], [class*="ima-ad" i] iframe, [class*="ima-ad" i] video, [id^="ima-ad-container"] iframe',
};

function isAdPlaying(): boolean {
  const host = location.hostname;
  const on = (domain: string) => host === domain || host.endsWith('.' + domain);
  if (on('youtube.com') || on('youtu.be')) {
    return !!document.querySelector('.ad-showing, .ad-interrupting');
  }
  let selectors: string;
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
    return width > 0 && height > 0 && element.checkVisibility({ opacityProperty: true, visibilityProperty: true });
  });
}

if (process.isMainFrame) {
  const adGuard = ipcRenderer.sendSync('streamy:adguard') as {
    css: string;
    scriptlets: string | null;
    imaStub: string | null;
    netflixSeek: string | null;
  } | null;
  if (adGuard) {
    if (adGuard.css) webFrame.insertCSS(adGuard.css, { cssOrigin: 'user' });
    if (adGuard.imaStub) void webFrame.executeJavaScript(adGuard.imaStub).catch(() => {});
    if (adGuard.scriptlets) void webFrame.executeJavaScript(adGuard.scriptlets).catch(() => {});
    if (adGuard.netflixSeek) void webFrame.executeJavaScript(adGuard.netflixSeek).catch(() => {});

    let video: HTMLVideoElement | undefined;
    let waiting = false;
    let wasAd = false;
    let suppressSeekBounceUntil = 0;
    const remote = new Map<PlaybackAction, { value: number; expires: number }>();
    const events = new Map<string, PlaybackAction>([['play', 'play'], ['pause', 'pause'], ['seeked', 'seek'], ['ratechange', 'rate']]);

    function findVideo(): HTMLVideoElement | undefined {
      const videos = Array.from(document.querySelectorAll('video')).filter((element) => element.readyState > 0);
      const area = (element: HTMLVideoElement) => element.clientWidth * element.clientHeight;
      const next = videos.sort((left, right) => area(right) - area(left) || Number(left.paused) - Number(right.paused))[0];
      if (next !== video) {
        remote.clear();
        waiting = false;
      }
      video = next;
      return video;
    }

    function report(action?: PlaybackAction): void {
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
      ipcRenderer.send('streamy:state', {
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

    ipcRenderer.on('streamy:control', async (_event, command: { action: PlaybackAction; value?: number; commandId?: string }) => {
      const { action, value, commandId } = command;
      const result = (ok: boolean, reason?: string, error?: string) => {
        if (commandId !== undefined) ipcRenderer.send('streamy:state', { type: 'SYNC_RESULT', action, commandId, ok, reason, error });
      };
      const expect = (number = 0) => remote.set(action, { value: number, expires: performance.now() + 2000 });
      let cancelNetflixSeekAck: (() => void) | undefined;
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
          if (adGuard.netflixSeek) {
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
              window.addEventListener('message', (event) => {
                if (event.source !== window || event.origin !== location.origin ||
                    event.data?.source !== 'streamy-netflix-seek-ack' || event.data.requestId !== commandId) return;
                cancelAck();
                result(event.data.ok === true, typeof event.data.reason === 'string' ? event.data.reason : undefined);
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
        cancelNetflixSeekAck?.();
        remote.delete(action);
        const name = error instanceof Error ? error.name : undefined;
        result(false, action === 'play' && name === 'NotAllowedError' ? 'autoplay_blocked' : `${action}_failed`, name);
        report();
      }
    });
  }
}

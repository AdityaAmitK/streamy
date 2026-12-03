import { ipcRenderer, webFrame } from 'electron';

type PlaybackAction = 'play' | 'pause' | 'seek' | 'rate';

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
    const remote = new Map<PlaybackAction, { value: number; expires: number }>();
    const events = new Map<string, PlaybackAction>([['play', 'play'], ['pause', 'pause'], ['seeked', 'seek'], ['ratechange', 'rate']]);

    function findVideo(): HTMLVideoElement | undefined {
      const videos = Array.from(document.querySelectorAll('video')).filter((element) => element.readyState > 0);
      const area = (element: HTMLVideoElement) => element.clientWidth * element.clientHeight;
      const next = videos.sort((left, right) => area(right) - area(left) || Number(left.paused) - Number(right.paused))[0];
      if (next !== video) remote.clear();
      video = next;
      return video;
    }

    function report(action?: PlaybackAction): void {
      const target = findVideo();
      const expected = action && remote.get(action);
      if (action && expected && target) {
        remote.delete(action);
        const actual = action === 'rate' ? target.playbackRate : target.currentTime;
        const matches = action === 'play' || action === 'pause' || Math.abs(actual - expected.value) < (action === 'seek' ? 0.5 : 0.0005);
        if (matches && performance.now() <= expected.expires) action = undefined;
      }
      ipcRenderer.send('streamy:state', {
        type: action ? 'MEDIA_EVENT' : 'PLAYER_STATE',
        event: action,
        hasVideo: !!target,
        currentTime: target?.currentTime ?? 0,
        duration: target && Number.isFinite(target.duration) ? target.duration : 0,
        paused: target?.paused ?? true,
        playbackRate: target?.playbackRate ?? 1,
        buffering: !!target && !target.paused && (target.seeking || target.readyState < HTMLMediaElement.HAVE_FUTURE_DATA),
      });
    }

    for (const [name, action] of events) {
      document.addEventListener(name, (event) => {
        const target = findVideo();
        if (target && event.target === target) report(action);
      }, true);
    }
    setInterval(() => report(), 250);

    ipcRenderer.on('streamy:control', (_event, { action, value }: { action: PlaybackAction; value?: number }) => {
      const target = findVideo();
      if (!target) return;
      const expect = (number = 0) => remote.set(action, { value: number, expires: performance.now() + 2000 });
      if (action === 'play' && target.paused) {
        expect();
        void target.play().catch(() => {
          remote.delete('play');
          report();
        });
      } else if (action === 'pause' && !target.paused) {
        expect();
        target.pause();
      } else if (action === 'seek' && value !== undefined) {
        const seconds = Number.isFinite(target.duration) ? Math.min(value, target.duration) : value;
        if (Math.abs(target.currentTime - seconds) < 0.001) return;
        expect(seconds);
        if (adGuard.netflixSeek) window.postMessage({ source: 'streamy-netflix-seek', seconds }, location.origin);
        else target.currentTime = seconds;
      } else if (action === 'rate' && value !== undefined && Math.abs(target.playbackRate - value) >= 0.0005) {
        expect(value);
        target.playbackRate = value;
      }
    });
  }
}

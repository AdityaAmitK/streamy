// Runs in Electron's isolated world in every frame of a source (nodeIntegrationInSubFrames).
// It is observational: it reports the primary video's state and marks it for Zoom to Fill.
// It does NOT wrap or intercept the Fullscreen API — page fullscreen is handled by Chromium itself
// and presented by the main process (see presentation.ts). Sandboxed preloads may only require
// 'electron', so this file must stay self-contained.
//
// Video selection and the reported fields follow VideoScript.swift in the Swift app so both engines
// feed history, sessions, and Now Playing the same shape of state.
import { ipcRenderer, webFrame } from 'electron';

(() => {
  const host = location.hostname;
  // AdGuard scriptlets, cosmetic CSS, and Google IMA3 redirect stub (shared with Mac WebKit & iOS).
  // Requested synchronously so stubs exist in the page's main world before site scripts execute.
  const adguard = ipcRenderer.sendSync('streamy:adguard') as { scriptlets?: string | null; imaStub?: string | null; css?: string } | null;
  if (adguard) {
    if (typeof adguard.css === 'string' && adguard.css.length > 0) {
      webFrame.insertCSS(adguard.css, { cssOrigin: 'user' });
    }
    if (typeof adguard.imaStub === 'string' && adguard.imaStub.length > 0) {
      void webFrame.executeJavaScript(adguard.imaStub);
    }
    if (typeof adguard.scriptlets === 'string' && adguard.scriptlets.length > 0) {
      void webFrame.executeJavaScript(adguard.scriptlets);
    }
  }

  const SCAN_DELAY_MS = 300;
  const REPORT_DELAY_MS = 150;
  const frameID = globalThis.crypto?.randomUUID?.() ?? Math.random().toString(36).slice(2);
  let primary: HTMLVideoElement | null = null;
  let scanTimer: ReturnType<typeof setTimeout> | undefined;
  let reportTimer: ReturnType<typeof setTimeout> | undefined;
  let telemetryTimer: ReturnType<typeof setInterval> | undefined;
  let lastReport = '';
  let lastProgressReport = 0;
  let stalls = 0;
  let waiting = false;
  let mediaKey = '';
  let mediaIsLive = false;
  let active = true;
  let fill = false;
  const applyFill = (): void => { document.documentElement?.toggleAttribute('data-streamy-fill', fill); };

  // User-origin !important outranks the page's own !important declarations.
  webFrame.insertCSS('html[data-streamy-fill] video[data-streamy-primary] { object-fit: cover !important; }', { cssOrigin: 'user' });

  function visibleArea(video: HTMLVideoElement): number {
    if (!video.isConnected) return 0;
    const rect = video.getBoundingClientRect();
    if (rect.width < 2 || rect.height < 2) return 0;
    const style = getComputedStyle(video);
    if (style.display === 'none' || style.visibility === 'hidden' || Number(style.opacity) === 0) return 0;
    const width = Math.min(rect.right, window.innerWidth) - Math.max(rect.left, 0);
    const height = Math.min(rect.bottom, window.innerHeight) - Math.max(rect.top, 0);
    return width > 0 && height > 0 ? width * height : 0;
  }

  function findPrimary(): HTMLVideoElement | null {
    let best: HTMLVideoElement | null = null;
    let bestScore = 0;
    for (const video of Array.from(document.querySelectorAll('video'))) {
      if (video.readyState < 1 && !video.videoWidth) continue;
      const area = visibleArea(video);
      if (area <= 0) continue;
      const score = (video.paused ? 0 : 1e13) + area;
      if (score > bestScore) { best = video; bestScore = score; }
    }
    return best;
  }

  function snapshot(): Record<string, unknown> {
    const video = primary;
    let buffered = 0;
    if (video) for (let i = 0; i < video.buffered.length; i++) {
      if (video.buffered.start(i) <= video.currentTime && video.buffered.end(i) >= video.currentTime) buffered = video.buffered.end(i) - video.currentTime;
    }
    const quality = video?.getVideoPlaybackQuality?.();
    const tracks = video ? Array.from(video.textTracks).filter((track) => track.kind === 'captions' || track.kind === 'subtitles') : [];
    // Hotstar uses a finite sentinel duration for live channels instead of Infinity.
    if (video && (video.duration === Infinity ||
        ((host === 'hotstar.com' || host.endsWith('.hotstar.com') || host === 'jiohotstar.com' || host.endsWith('.jiohotstar.com')) &&
         location.pathname.endsWith('/live/watch')))) mediaIsLive = true;
    const ranges = video?.seekable.length ?? 0;
    const metadata = navigator.mediaSession?.metadata;
    const artwork = video?.poster || metadata?.artwork?.[0]?.src || document.querySelector<HTMLMetaElement>('meta[property="og:image"]')?.content || '';
    const playerTitle = Array.from(document.querySelector('[data-uia="video-title"]')?.children ?? [])
      .map((node) => node.textContent?.trim() ?? '').filter(Boolean).join(' · ');
    const pageTitle = metadata?.title || playerTitle || document.querySelector<HTMLMetaElement>('meta[property="og:title"]')?.content || document.title;
    const area = video ? visibleArea(video) : 0;
    const viewport = Math.max(1, window.innerWidth * window.innerHeight);
    return {
      kind: 'state', frameID, area, coverage: Math.round(Math.min(1, area / viewport) * 100) / 100,
      hasVideo: !!video, videoWidth: video?.videoWidth ?? 0, videoHeight: video?.videoHeight ?? 0,
      playing: !!video && !video.paused && !video.ended,
      // Engine truth: Chromium sets this only for real HTML fullscreen.
      inFullscreen: !!document.fullscreenElement,
      position: video && Number.isFinite(video.currentTime) ? video.currentTime : 0,
      duration: video && Number.isFinite(video.duration) ? video.duration : 0,
      isLive: mediaIsLive,
      seekableStart: ranges && video ? video.seekable.start(0) : null,
      // Some live players advertise a sentinel end rather than a usable live edge.
      seekableEnd: ranges && video && (!mediaIsLive || video.seekable.end(ranges - 1) <= video.currentTime + 86400)
        ? video.seekable.end(ranges - 1) : null,
      errorCode: video?.error?.code ?? null, buffered,
      droppedFrames: quality?.droppedVideoFrames ?? null, totalFrames: quality?.totalVideoFrames ?? null, stalls,
      waiting: !!video && !video.paused && !video.ended && (waiting || video.readyState < 3),
      pageURL: location.href, pageTitle, ended: !!video?.ended, volume: video?.volume ?? 1, muted: !!video?.muted,
      canPictureInPicture: !!video && document.pictureInPictureEnabled,
      pictureInPicture: !!document.pictureInPictureElement,
      hasCaptions: tracks.length > 0, captionsEnabled: tracks.some((track) => track.mode === 'showing'), artwork,
    };
  }

  function report(): void {
    const body = snapshot();
    const needsTelemetry = active && !document.hidden && !!primary && (body.isLive === true || body.waiting === true);
    if (needsTelemetry && !telemetryTimer) telemetryTimer = setInterval(report, 2000);
    if (!needsTelemetry && telemetryTimer) { clearInterval(telemetryTimer); telemetryTimer = undefined; }
    const key = JSON.stringify(body);
    if (key === lastReport) return;
    lastReport = key;
    ipcRenderer.send('streamy:video', body);
  }

  function scheduleReport(): void {
    clearTimeout(reportTimer);
    reportTimer = setTimeout(report, REPORT_DELAY_MS);
  }

  function scan(): void {
    scanTimer = undefined;
    const next = findPrimary();
    if (next !== primary) {
      primary?.removeAttribute('data-streamy-primary');
      primary = next;
      stalls = 0; waiting = false;
      primary?.setAttribute('data-streamy-primary', '');
    }
    const nextKey = primary ? location.href + '|' + primary.currentSrc : '';
    if (mediaKey !== nextKey) { mediaKey = nextKey; mediaIsLive = false; stalls = 0; waiting = false; }
    scheduleReport();
  }

  function scheduleScan(): void {
    if (!scanTimer && active) scanTimer = setTimeout(scan, SCAN_DELAY_MS);
  }

  ipcRenderer.on('streamy:configure', (_event, config: unknown) => {
    if (typeof config !== 'object' || config === null) return;
    const { fill: fills, active: isActive } = config as { fill?: unknown; active?: unknown };
    if (typeof fills === 'boolean') { fill = fills; applyFill(); }
    if (typeof isActive === 'boolean') active = isActive;
    if (document.documentElement) scan();
  });

  document.addEventListener('timeupdate', (event) => {
    if (event.target !== primary || Date.now() - lastProgressReport < 1000) return;
    lastProgressReport = Date.now(); report();
  }, true);
  document.addEventListener('waiting', (event) => {
    if (event.target !== primary || !primary) return;
    if (!waiting && !primary.seeking) stalls++;
    waiting = true; report();
  }, true);
  for (const name of ['playing', 'canplay', 'pause', 'ended']) document.addEventListener(name, (event) => {
    if (event.target === primary) { waiting = false; report(); }
  }, true);
  const MEDIA_EVENTS = ['loadedmetadata', 'resize', 'durationchange', 'play', 'playing', 'pause', 'ended', 'emptied',
    'fullscreenchange', 'volumechange', 'enterpictureinpicture', 'leavepictureinpicture', 'seeked', 'progress', 'error'];
  for (const name of MEDIA_EVENTS) document.addEventListener(name, scheduleScan, true);
  document.addEventListener('visibilitychange', report);
  window.addEventListener('resize', scheduleScan, { passive: true });
  document.addEventListener('scroll', scheduleScan, { capture: true, passive: true });

  function start(): void {
    applyFill();
    new MutationObserver(scheduleScan).observe(document.documentElement, { childList: true, subtree: true });
    ipcRenderer.send('streamy:ready');
    scan();
  }
  // Preloads run before the document element exists.
  if (document.documentElement) start();
  else document.addEventListener('DOMContentLoaded', start, { once: true });
})();

import WebKit

/// The page-side half of the video features. Injected into each frame of every service at document end.
///
/// It finds the primary video (the largest visible one, preferring playing ones), reports its state to Swift,
/// and applies two opt-in effects scoped by data attributes so the site's own layout is left alone:
/// - Zoom to Fill: `object-fit: cover` on the primary video.
/// - Ambient Glow: a blurred, downscaled copy of the video drawn behind the player's letterbox area.
///   Protected or cross-origin frames cannot be read, so the glow falls back to a faint accent gradient.
enum VideoScript {
    static let messageName = "streamyVideo"

    @MainActor
    static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)
    }

    static let source = #"""
    (() => {
      if (window.__streamyVideo) return;

      const SAMPLE_WIDTH = 32;
      const SAMPLE_HEIGHT = 18;
      const SAMPLE_INTERVAL_MS = 250;
      const SCAN_DELAY_MS = 300;
      const REPORT_DELAY_MS = 150;
      const LIVE_OPACITY = '0.6';
      const FALLBACK_OPACITY = '0.25';
      const CANVAS_ID = 'streamy-ambient';
      const root = document.documentElement;
      const frameID = globalThis.crypto?.randomUUID?.() || Math.random().toString(36).slice(2);

      const sheetText = `
        html[data-streamy-fill] [data-streamy-primary] { object-fit: cover !important; }
        html[data-streamy-ambient] [data-streamy-container] { background: transparent !important; isolation: isolate !important; }
        html[data-streamy-ambient] [data-streamy-container="static"] { position: relative !important; }
      `;
      installStyles(sheetText);

      const config = { fill: true, ambient: false, accent: '#808080', active: true };
      let primary = null;
      let container = null;
      let canvas = null;
      let context = null;
      let sampleTimer = 0;
      let scanTimer = 0;
      let reportTimer = 0;
      let lastReport = '';
      let stalls = 0;
      let waiting = false;
      let lastProgressReport = 0;
      let framesReadable = true;
      let mediaKey = '';
      let mediaIsLive = false;
      let telemetryTimer = 0;

      function installStyles(text) {
        try {
          // Constructable stylesheets are not subject to the page's style-src CSP.
          const sheet = new CSSStyleSheet();
          sheet.replaceSync(text);
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        } catch (_) {
          const style = document.createElement('style');
          style.textContent = text;
          (document.head || root).appendChild(style);
        }
      }

      function post(body) {
        try {
          window.webkit.messageHandlers.streamyVideo.postMessage(body);
        } catch (_) {}
      }

      // Visible area in CSS pixels, clipped to the viewport. Zero when the element cannot be seen.
      function visibleArea(video) {
        if (!video.isConnected) return 0;
        const rect = video.getBoundingClientRect();
        if (rect.width < 2 || rect.height < 2) return 0;
        const style = getComputedStyle(video);
        if (style.display === 'none' || style.visibility === 'hidden' || Number(style.opacity) === 0) return 0;
        const width = Math.min(rect.right, window.innerWidth) - Math.max(rect.left, 0);
        const height = Math.min(rect.bottom, window.innerHeight) - Math.max(rect.top, 0);
        return width > 0 && height > 0 ? width * height : 0;
      }

      function findPrimary() {
        let best = null;
        let bestScore = 0;
        for (const video of document.querySelectorAll('video')) {
          if (video.readyState < 1 && !video.videoWidth) continue;
          const area = visibleArea(video);
          if (area <= 0) continue;
          // Playing videos outrank paused ones; area decides within each group.
          const score = (video.paused ? 0 : 1e13) + area;
          if (score > bestScore) {
            best = video;
            bestScore = score;
          }
        }
        return best;
      }

      function gradient() {
        return `radial-gradient(ellipse at 50% 50%, ${config.accent} 0%, transparent 70%)`;
      }

      function mountAmbient() {
        if (canvas || !primary || !primary.parentElement) return;
        container = primary.parentElement;
        const position = getComputedStyle(container).position;
        container.setAttribute('data-streamy-container', position === 'static' ? 'static' : 'positioned');

        canvas = document.createElement('canvas');
        canvas.id = CANVAS_ID;
        canvas.width = SAMPLE_WIDTH;
        canvas.height = SAMPLE_HEIGHT;
        canvas.setAttribute('aria-hidden', 'true');
        canvas.style.cssText = [
          'position:absolute', 'inset:0', 'width:100%', 'height:100%', 'z-index:-1',
          'pointer-events:none', 'filter:blur(60px) saturate(1.4)',
          `opacity:${FALLBACK_OPACITY}`, 'transition:opacity .6s ease',
        ].join(';');
        canvas.style.background = gradient();
        container.prepend(canvas);
        context = canvas.getContext('2d', { willReadFrequently: true });
      }

      function unmountAmbient() {
        stopSampling();
        if (container) container.removeAttribute('data-streamy-container');
        if (canvas) canvas.remove();
        canvas = null;
        context = null;
        container = null;
      }

      function detach() {
        unmountAmbient();
        if (primary) primary.removeAttribute('data-streamy-primary');
        primary = null;
        framesReadable = true;
      }

      function hasSignal(pixels) {
        let bright = 0;
        for (let i = 0; i < pixels.length; i += 4) {
          if (pixels[i] + pixels[i + 1] + pixels[i + 2] > 45) bright++;
        }
        return bright > (pixels.length / 4) * 0.02;
      }

      function sample() {
        if (!canvas || !primary || primary.paused || primary.ended || document.hidden || !config.active) {
          stopSampling();
          return;
        }
        let live = false;
        try {
          context.drawImage(primary, 0, 0, SAMPLE_WIDTH, SAMPLE_HEIGHT);
          live = hasSignal(context.getImageData(0, 0, SAMPLE_WIDTH, SAMPLE_HEIGHT).data);
        } catch (_) {
          // Cross-origin (tainted) or unreadable frames: use the accent gradient instead.
          live = false;
          framesReadable = false;
        }
        if (!live) context.clearRect(0, 0, SAMPLE_WIDTH, SAMPLE_HEIGHT);
        canvas.style.background = live ? 'none' : gradient();
        canvas.style.opacity = live ? LIVE_OPACITY : FALLBACK_OPACITY;
        if (!framesReadable) stopSampling();
      }

      function ensureSampling() {
        if (primary?.mediaKeys || !framesReadable || !canvas || sampleTimer || !primary || primary.paused || primary.ended || document.hidden || !config.active) return;
        sampleTimer = setInterval(sample, SAMPLE_INTERVAL_MS);
        sample();
      }

      function stopSampling() {
        if (!sampleTimer) return;
        clearInterval(sampleTimer);
        sampleTimer = 0;
      }

      function snapshot() {
        const video = primary;
        let buffered = 0;
        if (video) for (let i = 0; i < video.buffered.length; i++) {
          if (video.buffered.start(i) <= video.currentTime && video.buffered.end(i) >= video.currentTime)
            buffered = video.buffered.end(i) - video.currentTime;
        }
        const quality = video?.getVideoPlaybackQuality?.();
        const tracks = video ? Array.from(video.textTracks).filter(t => ['captions', 'subtitles'].includes(t.kind)) : [];
        if (video?.duration === Infinity) mediaIsLive = true;
        const rangeCount = video?.seekable.length || 0;
        const seekableStart = rangeCount ? video.seekable.start(0) : null;
        const seekableEnd = rangeCount ? video.seekable.end(rangeCount - 1) : null;
        const metadata = navigator.mediaSession?.metadata;
        const artwork = video?.poster || metadata?.artwork?.[0]?.src || document.querySelector('meta[property="og:image"]')?.content || '';
        const pageTitle = metadata?.title || document.querySelector('meta[property="og:title"]')?.content || document.title;
        return {
          kind: 'state', frameID, area: video ? visibleArea(video) : 0,
          hasVideo: !!video,
          videoWidth: video ? video.videoWidth : 0,
          videoHeight: video ? video.videoHeight : 0,
          playing: !!video && !video.paused && !video.ended,
          inFullscreen: !!document.fullscreenElement,
          position: video && Number.isFinite(video.currentTime) ? video.currentTime : 0,
          duration: video && Number.isFinite(video.duration) ? video.duration : 0,
          isLive: mediaIsLive, seekableStart, seekableEnd, errorCode: video?.error?.code ?? null,
          buffered, droppedFrames: quality?.droppedVideoFrames ?? null,
          totalFrames: quality?.totalVideoFrames ?? null, stalls,
          waiting: !!video && !video.paused && !video.ended && (waiting || video.readyState < 3),
          pageURL: location.href, pageTitle,
          ended: !!video?.ended, volume: video?.volume ?? 1, muted: !!video?.muted,
          canPictureInPicture: !!video && (!!document.pictureInPictureEnabled || !!video.webkitSupportsPresentationMode?.('picture-in-picture')),
          pictureInPicture: !!document.pictureInPictureElement || video?.webkitPresentationMode === 'picture-in-picture',
          hasCaptions: tracks.length > 0, captionsEnabled: tracks.some(t => t.mode === 'showing'), artwork,

        };
      }

      function report() {
        const body = snapshot();
        const needsTelemetry = config.active && !document.hidden && primary && (body.isLive || body.waiting);
        if (needsTelemetry && !telemetryTimer) telemetryTimer = setInterval(report, 2000);
        if (!needsTelemetry && telemetryTimer) { clearInterval(telemetryTimer); telemetryTimer = 0; }
        const key = JSON.stringify(body);
        if (key === lastReport) return;
        lastReport = key;
        post(body);
      }

      function scheduleReport() {
        clearTimeout(reportTimer);
        reportTimer = setTimeout(report, REPORT_DELAY_MS);
      }

      function scan() {
        scanTimer = 0;
        const next = findPrimary();
        if (next !== primary) {
          detach();
          primary = next;
          stalls = 0; waiting = false;
          if (primary) primary.setAttribute('data-streamy-primary', '');
        }
        const nextKey = primary ? location.href + '|' + primary.currentSrc : '';
        if (mediaKey !== nextKey) { mediaKey = nextKey; mediaIsLive = false; stalls = 0; waiting = false; framesReadable = true; }
        if (primary && config.ambient && (!canvas || !canvas.isConnected)) {
          unmountAmbient();
          mountAmbient();
        }
        ensureSampling();
        scheduleReport();
      }

      function scheduleScan() {
        if (!scanTimer) scanTimer = setTimeout(scan, SCAN_DELAY_MS);
      }

      function configure(next) {
        if (typeof next.active === 'boolean') config.active = next.active;
        if (!config.active) stopSampling();
        if (typeof next.fill === 'boolean') config.fill = next.fill;
        if (typeof next.ambient === 'boolean') config.ambient = next.ambient;
        if (typeof next.accent === 'string') config.accent = next.accent;
        root.toggleAttribute('data-streamy-fill', config.fill);
        root.toggleAttribute('data-streamy-ambient', config.ambient);
        if (!config.ambient) unmountAmbient();
        if (canvas) canvas.style.background = gradient();
        scan();
      }

      async function command(action, value) {
        if (!primary) return 'No accessible video was found. Use the service’s player controls.';
        try {
          switch (action) {
            case 'toggle': if (primary.paused) await primary.play(); else primary.pause(); break;
            case 'play': await primary.play(); break;
            case 'pause': primary.pause(); break;
            case 'seek':
            case 'position': {
              const target = action === 'seek' ? primary.currentTime + value : value;
              if (!primary.seekable.length) return 'This video cannot be seeked yet.';
              const end = primary.seekable.end(primary.seekable.length - 1);
              primary.currentTime = Math.min(end, Math.max(primary.seekable.start(0), target));
              break;
            }
            case 'live':
              if (!mediaIsLive || !primary.seekable.length) return 'This player does not expose a live seek range.';
              const liveEnd = primary.seekable.end(primary.seekable.length - 1);
              if (!Number.isFinite(liveEnd)) return 'The live edge is not available yet.';
              primary.currentTime = Math.max(primary.seekable.start(primary.seekable.length - 1), liveEnd - 1);
              await primary.play();
              break;
            case 'volume': primary.volume = Math.min(1, Math.max(0, value)); primary.muted = false; break;
            case 'mute': primary.muted = !primary.muted; break;
            case 'captions': {
              const tracks = Array.from(primary.textTracks).filter(t => ['captions', 'subtitles'].includes(t.kind));
              if (!tracks.length) return 'Captions are controlled by this service’s player.';
              const showing = tracks.some(t => t.mode === 'showing');
              tracks.forEach((t, i) => t.mode = !showing && i === 0 ? 'showing' : 'disabled');
              break;
            }
            case 'pip':
              if (document.pictureInPictureElement) await document.exitPictureInPicture();
              else if (document.pictureInPictureEnabled && primary.requestPictureInPicture) await primary.requestPictureInPicture();
              else if (primary.webkitSupportsPresentationMode?.('picture-in-picture'))
                primary.webkitSetPresentationMode(primary.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture');
              else return 'Picture in Picture is unavailable for this player. Try Mini-player.';
              break;
            case 'fullscreen':
              if (document.fullscreenElement) await document.exitFullscreen();
              else await (primary.parentElement || primary).requestFullscreen();
              break;
            default: return 'Unsupported playback action.';
          }
          report();
          return null;
        } catch (_) { return 'The service did not allow this action. Use its player controls.'; }
      }
      document.addEventListener('timeupdate', event => {
        if (event.target !== primary || Date.now() - lastProgressReport < 1000) return;
        lastProgressReport = Date.now(); report();
      }, true);
      document.addEventListener('waiting', event => {
        if (event.target !== primary) return;
        if (!waiting && !primary.seeking) stalls++;
        waiting = true; report();
      }, true);
      for (const event of ['playing', 'canplay', 'pause', 'ended']) document.addEventListener(event, e => {
        if (e.target === primary) { waiting = false; report(); }
      }, true);
      const MEDIA_EVENTS = ['loadedmetadata', 'resize', 'durationchange', 'play', 'playing', 'pause', 'ended', 'emptied', 'fullscreenchange', 'volumechange', 'enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged', 'seeked', 'progress', 'error'];
      for (const name of MEDIA_EVENTS) document.addEventListener(name, scheduleScan, true);
      document.addEventListener('visibilitychange', () => {
        if (document.hidden) stopSampling();
        else ensureSampling();
        report();
      });
      window.addEventListener('resize', scheduleScan, { passive: true });
      document.addEventListener('scroll', scheduleScan, { capture: true, passive: true });
      new MutationObserver(scheduleScan).observe(root, { childList: true, subtree: true });

      window.__streamyVideo = { configure, command };
      post({ kind: 'ready' });
      scan();
    })();
    """#
}

/// The accent colour used for the ambient fallback. Matches `StreamingService.accentColor`.
enum VideoAccent {
    static func hex(for service: StreamingService) -> String {
        switch service {
        case .netflix: "#E60A14"
        case .youtube: "#FF0000"
        case .sonyliv: "#F56B1C"
        case .primevideo: "#00A8E0"
        case .zee5: "#8230C7"
        case .jiohotstar: "#3354F2"
        case .fancode: "#E57925"
        default: "#808080"
        }
    }
}

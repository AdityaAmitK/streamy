import WebKit

/// The page-side half of the video features. Injected into each frame of every service at document end.
///
/// It finds the primary video (the largest visible one, preferring playing ones), reports its state to Swift,
/// and applies Zoom to Fill without reading video frames or changing player containers.
enum VideoScript {
    static let messageName = "streamyVideo"

    @MainActor
    static func userScript() -> WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient)
    }

    static let source = #"""
    (() => {
      if (window.__streamyVideo) return;

      const SCAN_DELAY_MS = 300;
      const REPORT_DELAY_MS = 150;
      const root = document.documentElement;
      const frameID = globalThis.crypto?.randomUUID?.() || Math.random().toString(36).slice(2);

      const sheetText = `
        html[data-streamy-fill] [data-streamy-primary] { object-fit: cover !important; }
        html[data-streamy-isolate], html[data-streamy-isolate] body { overflow: hidden !important; background: #000 !important; }
        html[data-streamy-isolate] body * { visibility: hidden !important; }
        html[data-streamy-isolate] [data-streamy-primary] { visibility: visible !important; }
        html[data-streamy-isolate] [data-streamy-primary] {
          position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important;
          max-width: none !important; max-height: none !important; margin: 0 !important; transform: none !important;
          translate: none !important; scale: none !important; rotate: none !important; zoom: 1 !important;
          z-index: 2147483647 !important; background: #000 !important; object-fit: contain !important;
        }
      `;
      installStyles(sheetText);

      const config = { fill: true, active: true, inlineFill: false, isolate: false };
      let primary = null;
      let fillStyles = null;
      const fillObserver = new MutationObserver(() => updateInlineFill());
      let scanTimer = 0;
      let reportTimer = 0;
      let lastReport = '';
      let stalls = 0;
      let waiting = false;
      let lastProgressReport = 0;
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

      function restoreInlineFill() {
        fillObserver.disconnect();
        if (!primary || !fillStyles) return;
        for (const [name, saved] of Object.entries(fillStyles)) {
          if (primary.style.getPropertyValue(name) !== saved.applied || primary.style.getPropertyPriority(name) !== 'important') continue;
          if (saved.value) primary.style.setProperty(name, saved.value, saved.priority);
          else primary.style.removeProperty(name);
        }
        fillStyles = null;
      }

      function updateInlineFill() {
        if (!primary) return;
        if (!config.fill || !config.inlineFill) { restoreInlineFill(); return; }
        // FanCode can size the video independently of its player box. Affect the video only;
        // never move/fix the player container or alter document scrolling.
        const overrides = { 'object-fit': 'cover', width: '100%', height: '100%', 'max-width': 'none', 'max-height': 'none' };
        if (!fillStyles) fillStyles = {};
        for (const [name, applied] of Object.entries(overrides)) {
          const value = primary.style.getPropertyValue(name);
          const priority = primary.style.getPropertyPriority(name);
          if (!fillStyles[name] || value !== applied || priority !== 'important') fillStyles[name] = { value, priority, applied };
          if (value !== applied || priority !== 'important') primary.style.setProperty(name, applied, 'important');
        }
        fillObserver.observe(primary, { attributes: true, attributeFilter: ['style'] });
      }

      // Ancestors with transforms, filters, containment, or their own stacking order trap a fixed-position
      // video inside the page layout. While isolated, those properties are neutralized and later restored.
      const ISOLATE_OVERRIDES = { transform: 'none', translate: 'none', scale: 'none', rotate: 'none', zoom: '1', filter: 'none', 'backdrop-filter': 'none', contain: 'none', 'container-type': 'normal', 'content-visibility': 'visible', 'will-change': 'auto', perspective: 'none', 'z-index': '2147483647', 'clip-path': 'none', mask: 'none' };
      let isolatedAncestors = [];
      function restoreIsolation() {
        for (const { element, saved } of isolatedAncestors) {
          for (const [name, value] of Object.entries(saved)) {
            if (value.value) element.style.setProperty(name, value.value, value.priority);
            else element.style.removeProperty(name);
          }
        }
        isolatedAncestors = [];
      }
      function updateIsolation() {
        restoreIsolation();
        // Only the frame that owns the video hides its page; a parent page keeps its embedded player visible.
        root.toggleAttribute('data-streamy-isolate', config.isolate && !!primary);
        if (!config.isolate || !primary) return;
        for (let element = primary.parentElement; element && element !== root; element = element.parentElement) {
          const saved = {};
          for (const [name, value] of Object.entries(ISOLATE_OVERRIDES)) {
            saved[name] = { value: element.style.getPropertyValue(name), priority: element.style.getPropertyPriority(name) };
            element.style.setProperty(name, value, 'important');
          }
          isolatedAncestors.push({ element, saved });
        }
      }

      function detach() {
        restoreIsolation();
        restoreInlineFill();
        if (primary) primary.removeAttribute('data-streamy-primary');
        primary = null;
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
        // Netflix's player names the title and episode in its overlay rather than in page metadata.
        const playerTitle = Array.from(document.querySelector('[data-uia="video-title"]')?.children || [])
          .map(node => node.textContent.trim()).filter(Boolean).join(' · ');
        const pageTitle = metadata?.title || playerTitle || document.querySelector('meta[property="og:title"]')?.content || document.title;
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
        updateInlineFill();
        if (config.isolate && (!primary !== !root.hasAttribute('data-streamy-isolate') || (primary && !isolatedAncestors.length))) updateIsolation();
        const nextKey = primary ? location.href + '|' + primary.currentSrc : '';
        if (mediaKey !== nextKey) { mediaKey = nextKey; mediaIsLive = false; stalls = 0; waiting = false; }
        scheduleReport();
      }

      function scheduleScan() {
        if (!scanTimer) scanTimer = setTimeout(scan, SCAN_DELAY_MS);
      }

      function configure(next) {
        if (typeof next.active === 'boolean') config.active = next.active;
        if (typeof next.fill === 'boolean') config.fill = next.fill;
        if (typeof next.inlineFill === 'boolean') config.inlineFill = next.inlineFill;
        if (typeof next.isolate === 'boolean') config.isolate = next.isolate;
        root.toggleAttribute('data-streamy-fill', config.fill);
        updateIsolation();
        scan();
      }

      async function command(action, value) {
        if (!primary && action !== 'exitFullscreen') return 'No accessible video was found. Use the service’s player controls.';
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
              else return 'This player does not offer Picture in Picture. Use Mini-player to keep watching in a small floating window.';
              break;
            case 'exitFullscreen':
              if (document.fullscreenElement) await document.exitFullscreen();
              else if (primary?.webkitPresentationMode === 'fullscreen') primary.webkitSetPresentationMode('inline');
              break;
            case 'fullscreen':
              if (document.fullscreenElement) await document.exitFullscreen();
              else await (primary.parentElement || primary).requestFullscreen();
              break;
            default: return 'Unsupported playback action.';
          }
          report();
          return null;
        } catch (_) {
          if (action === 'pip') return 'This service blocks Picture in Picture. Use Mini-player to keep watching in a small floating window.';
          return 'The service did not allow this action. Use its player controls.';
        }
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

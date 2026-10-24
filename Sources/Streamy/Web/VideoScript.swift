import WebKit

/// The page-side half of the video features. Injected into the main frame of every service at document end.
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
        WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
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

      const sheetText = `
        html[data-streamy-fill] [data-streamy-primary] { object-fit: cover !important; }
        html[data-streamy-ambient] [data-streamy-container] { background: transparent !important; isolation: isolate !important; }
        html[data-streamy-ambient] [data-streamy-container="static"] { position: relative !important; }
      `;
      installStyles(sheetText);

      const config = { fill: false, ambient: false, accent: '#808080' };
      let primary = null;
      let container = null;
      let canvas = null;
      let context = null;
      let sampleTimer = 0;
      let scanTimer = 0;
      let reportTimer = 0;
      let lastReport = '';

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
      }

      function hasSignal(pixels) {
        let bright = 0;
        for (let i = 0; i < pixels.length; i += 4) {
          if (pixels[i] + pixels[i + 1] + pixels[i + 2] > 45) bright++;
        }
        return bright > (pixels.length / 4) * 0.02;
      }

      function sample() {
        if (!canvas || !primary || primary.paused || primary.ended || document.hidden) {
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
        }
        if (!live) context.clearRect(0, 0, SAMPLE_WIDTH, SAMPLE_HEIGHT);
        canvas.style.background = live ? 'none' : gradient();
        canvas.style.opacity = live ? LIVE_OPACITY : FALLBACK_OPACITY;
      }

      function ensureSampling() {
        if (!canvas || sampleTimer || !primary || primary.paused || primary.ended || document.hidden) return;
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
        return {
          kind: 'state',
          hasVideo: !!video,
          videoWidth: video ? video.videoWidth : 0,
          videoHeight: video ? video.videoHeight : 0,
          playing: !!video && !video.paused && !video.ended,
          inFullscreen: !!document.fullscreenElement,
        };
      }

      function report() {
        const body = snapshot();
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
          if (primary) primary.setAttribute('data-streamy-primary', '');
        }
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
        if (typeof next.fill === 'boolean') config.fill = next.fill;
        if (typeof next.ambient === 'boolean') config.ambient = next.ambient;
        if (typeof next.accent === 'string') config.accent = next.accent;
        root.toggleAttribute('data-streamy-fill', config.fill);
        root.toggleAttribute('data-streamy-ambient', config.ambient);
        if (!config.ambient) unmountAmbient();
        if (canvas) canvas.style.background = gradient();
        scan();
      }

      const MEDIA_EVENTS = ['loadedmetadata', 'resize', 'durationchange', 'play', 'playing', 'pause', 'ended', 'emptied', 'fullscreenchange'];
      for (const name of MEDIA_EVENTS) document.addEventListener(name, scheduleScan, true);
      document.addEventListener('visibilitychange', () => {
        if (document.hidden) stopSampling();
        else ensureSampling();
      });
      window.addEventListener('resize', scheduleScan, { passive: true });
      document.addEventListener('scroll', scheduleScan, { capture: true, passive: true });
      new MutationObserver(scheduleScan).observe(root, { childList: true, subtree: true });

      window.__streamyVideo = { configure };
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
        }
    }
}

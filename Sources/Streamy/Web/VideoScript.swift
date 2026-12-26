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

    static let fullscreenRouteName = "streamyFullscreen"

    /// Runs in the page's world so provider full-screen buttons reach Streamy. Requests without a user gesture,
    /// or ones Streamy does not handle, continue to WebKit unchanged.
    @MainActor
    static func fullscreenRouteScript() -> WKUserScript {
        WKUserScript(source: fullscreenRouteSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    static let fullscreenRouteSource = #"""
    (() => {
      const handler = window.webkit?.messageHandlers?.streamyFullscreen;
      if (!handler || window.__streamyFullscreenRoute) return;
      window.__streamyFullscreenRoute = true;

      // In Safari, JioHotstar takes its player out of the page before asking for full screen and puts it back only once
      // `fullscreenchange` reports its own element. Streamy's window is not page full screen, so report it here;
      // otherwise the player never returns and the screen stays black.
      const reports = /(^|\.)(jio)?hotstar\.com$/i.test(location.hostname);
      let presented = null;
      const present = element => {
        if (!reports || presented === element) return;
        const target = element || presented;
        presented = element;
        (target.isConnected ? target : document).dispatchEvent(new Event('fullscreenchange', { bubbles: true }));
      };
      if (reports) {
        for (const name of ['fullscreenElement', 'webkitFullscreenElement', 'webkitCurrentFullScreenElement']) {
          const native = Object.getOwnPropertyDescriptor(Document.prototype, name)?.get;
          if (native) Object.defineProperty(document, name, { configurable: true, get: () => presented || native.call(document) });
        }
        for (const name of ['exitFullscreen', 'webkitExitFullscreen', 'webkitCancelFullScreen']) {
          const native = document[name];
          if (typeof native === 'function') document[name] = () =>
            presented ? handler.postMessage('exit').then(() => present(null)) : native.call(document);
        }
        // Streamy calls this when its window closes by any other route, such as Escape.
        window.__streamyFullscreenEnded = () => present(null);
      }

      const wrap = (prototype, name) => {
        const original = prototype?.[name];
        if (typeof original !== 'function') return;
        prototype[name] = function (...args) {
          if (presented) return Promise.resolve();
          if (document.fullscreenElement || document.webkitFullscreenElement || !navigator.userActivation?.isActive)
            return original.apply(this, args);
          // The element the provider would show full screen holds its controls; the page script can use it as the player.
          document.querySelector('[data-streamy-fullscreen-target]')?.removeAttribute('data-streamy-fullscreen-target');
          this.setAttribute('data-streamy-fullscreen-target', '');
          return handler.postMessage('toggle').then(
            reply => {
              if (reply === 'native') return original.apply(this, args);
              present(this);
              // Full screen was started from Streamy's own menu, so this request ended it. Report both, or the player
              // the page just removed would not come back.
              if (reply === 'exited') setTimeout(() => present(null), 150);
            },
            () => original.apply(this, args));
        };
      };
      wrap(Element.prototype, 'requestFullscreen');
      wrap(Element.prototype, 'webkitRequestFullscreen');
      wrap(Element.prototype, 'webkitRequestFullScreen');
      wrap(HTMLVideoElement.prototype, 'webkitEnterFullscreen');
      wrap(HTMLVideoElement.prototype, 'webkitEnterFullScreen');

      // Page-world native player bridge for Netflix Cadmium & YouTube #movie_player.
      document.addEventListener('streamy-native-sync', event => {
        const detail = event?.detail;
        if (!detail || !detail.action) return;
        let handled = false;
        try {
          const vp = window.netflix?.appContext?.state?.playerApp?.getAPI?.()?.videoPlayer;
          if (vp && typeof vp.getAllPlayerSessionIds === 'function') {
            const ids = vp.getAllPlayerSessionIds() || [];
            const id = ids.find(s => typeof s === 'string' && s.startsWith('watch')) || ids[0];
            const player = id ? vp.getVideoPlayerBySessionId(id) : null;
            if (player) {
              if (detail.action === 'seek' && typeof player.seek === 'function') {
                player.seek(Math.round(Math.max(0, detail.position || 0) * 1000));
                handled = true;
              } else if (detail.action === 'play' && typeof player.play === 'function') {
                player.play();
                handled = true;
              } else if (detail.action === 'pause' && typeof player.pause === 'function') {
                player.pause();
                handled = true;
              }
            }
          }
          if (!handled) {
            const yt = document.getElementById('movie_player');
            if (yt) {
              if (detail.action === 'seek' && typeof yt.seekTo === 'function') {
                yt.seekTo(Math.max(0, detail.position || 0), true);
                handled = true;
              } else if (detail.action === 'play' && typeof yt.playVideo === 'function') {
                yt.playVideo();
                handled = true;
              } else if (detail.action === 'pause' && typeof yt.pauseVideo === 'function') {
                yt.pauseVideo();
                handled = true;
              }
            }
          }
        } catch (_) {}
        if (handled) document.documentElement.setAttribute('data-streamy-native-handled', '1');
      });
    })();
    """#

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
        html[data-streamy-isolate] body *:not([data-streamy-player], [data-streamy-player] *, [data-streamy-primary]) { visibility: hidden !important; }
        html[data-streamy-isolate=""] [data-streamy-primary], html[data-streamy-isolate] [data-streamy-player] { visibility: visible !important; }
        html[data-streamy-isolate] [data-streamy-player] {
          position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important;
          max-width: none !important; max-height: none !important; margin: 0 !important; border: 0 !important;
          padding: 0 !important; z-index: 2147483647 !important; background: #000 !important;
        }
        html[data-streamy-isolate=""] [data-streamy-player] [data-streamy-primary] { z-index: auto !important; }
        html[data-streamy-isolate=""] [data-streamy-primary] {
          position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important;
          max-width: none !important; max-height: none !important; margin: 0 !important; transform: none !important;
          translate: none !important; scale: none !important; rotate: none !important; zoom: 1 !important;
          z-index: 2147483647 !important; background: #000 !important; object-fit: contain !important;
        }
        html[data-streamy-isolate=""][data-streamy-isolate-fill] [data-streamy-primary] { object-fit: cover !important; }
      `;
      installStyles(sheetText);

      const config = { fill: true, active: true, inlineFill: false, isolate: false, isolateFill: false, isolatePlayer: false };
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
        if (style.display === 'none' || Number(style.opacity) === 0) return 0;
        const width = Math.min(rect.right, window.innerWidth) - Math.max(rect.left, 0);
        const height = Math.min(rect.bottom, window.innerHeight) - Math.max(rect.top, 0);
        const area = width > 0 && height > 0 ? width * height : 0;
        // Isolation hides everything outside the player, including a player-sized video the provider switches to
        // (an ad ending, the next episode). Still count that one, or full screen stays black on the old video.
        if (style.visibility === 'hidden' &&
            !(root.hasAttribute('data-streamy-isolate') && area >= window.innerWidth * window.innerHeight / 2)) return 0;
        return area;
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

      // Ancestors with transforms, filters, containment, clipping, or their own stacking order trap a fixed-position
      // video inside the page layout. While isolated, those properties are neutralized and later restored.
      const ISOLATE_OVERRIDES = { transform: 'none', translate: 'none', scale: 'none', rotate: 'none', zoom: '1', filter: 'none', 'backdrop-filter': 'none', contain: 'none', 'container-type': 'normal', 'content-visibility': 'visible', 'will-change': 'auto', perspective: 'none', 'z-index': '2147483647', 'clip-path': 'none', mask: 'none', overflow: 'visible', 'border-radius': '0' };
      // Between the pinned player and the video, providers keep their own aspect-ratio boxes (YouTube's player
      // stays 16:9 inside a taller screen, lifting its controls). Stretch those boxes to the player too.
      const PLAYER_PATH_OVERRIDES = { width: '100%', height: '100%', 'max-width': 'none', 'max-height': 'none', 'min-height': '0', padding: '0', margin: '0' };
      let isolatedAncestors = [];
      let player = null;
      // The last player pinned in this full-screen session, for when the page is measured mid-resize.
      let lastPlayer = null;
      // The provider's page is already a full-window player, so it is shown as it is.
      let pageFills = false;
      // An embedded frame that isolates its video asks this document to pin the frame element itself.
      let isolatingFrame = null;
      let notifiedParent = false;
      const parentOf = node => node.parentElement || node.getRootNode?.().host || null;

      // The provider's player box: the highest ancestor that still closely wraps the video, so its controls stay usable.
      function findPlayer() {
        // Pin YouTube's own player, never a box around it: YouTube moves the player between containers when its layout
        // changes width, which would leave an empty box over the video. Its inline pixel sizes also lag behind a resize,
        // so measuring from the video can find no player at all.
        const known = primary.closest('.html5-video-player');
        if (known) return known;
        const video = primary.getBoundingClientRect();
        const area = video.width * video.height;
        let found = null;
        for (let element = parentOf(primary); element && element !== root && element !== document.body; element = parentOf(element)) {
          const box = element.getBoundingClientRect();
          if (box.left > video.left + 2 || box.top > video.top + 2 || box.right < video.right - 2 || box.bottom < video.bottom - 2) continue;
          if (box.width * box.height > area * 1.5) break;
          found = element;
        }
        if (found) return found;
        const target = document.querySelector('[data-streamy-fullscreen-target]');
        return [target, lastPlayer].find(element => element?.isConnected && element !== primary && element !== root &&
          element !== document.body && element.contains(primary)) || null;
      }

      // JioHotstar lays its player out over the whole window, with controls and spare videos beside the
      // video's own box. Pinning that box would hide them, and a larger window is all full screen needs.
      function fillsPage() {
        const video = primary.getBoundingClientRect();
        return video.left <= 2 && video.top <= 2 && video.right >= window.innerWidth - 2 && video.bottom >= window.innerHeight - 2;
      }

      // The page moved the video or its player since the last isolation, so the wrong elements are pinned or restyled.
      function isolationMoved() {
        let element = parentOf(primary);
        for (const ancestor of isolatedAncestors) {
          if (ancestor.element !== element) return true;
          element = parentOf(element);
        }
        return false;
      }

      function endIsolation() {
        pageFills = false;
        lastPlayer = null;
        document.querySelector('[data-streamy-fullscreen-target]')?.removeAttribute('data-streamy-fullscreen-target');
      }

      function notifyParent(isolated) {
        if (window === window.top || notifiedParent === isolated) return;
        notifiedParent = isolated;
        try { window.parent.postMessage({ streamyIsolateFrame: isolated }, '*'); } catch (_) {}
      }
      window.addEventListener('message', event => {
        if (typeof event.data?.streamyIsolateFrame !== 'boolean') return;
        const frame = Array.from(document.querySelectorAll('iframe, frame')).find(element => element.contentWindow === event.source);
        if (!frame) return;
        if (event.data.streamyIsolateFrame) isolatingFrame = frame;
        else if (isolatingFrame === frame) isolatingFrame = null;
        else return;
        updateIsolation();
      });
      window.addEventListener('pagehide', () => notifyParent(false));

      function restoreIsolation() {
        for (const { element, saved } of isolatedAncestors) {
          for (const [name, value] of Object.entries(saved)) {
            if (value.value) element.style.setProperty(name, value.value, value.priority);
            else element.style.removeProperty(name);
          }
        }
        isolatedAncestors = [];
        if (player) player.removeAttribute('data-streamy-player');
        player = null;
        root.removeAttribute('data-streamy-isolate');
      }
      function updateIsolation() {
        restoreIsolation();
        // Swift isolates only the frame that owns the active video; its parents pin the frame element instead.
        const anchor = isolatingFrame?.isConnected ? isolatingFrame : (config.isolate ? primary : null);
        notifyParent(!!anchor);
        if (!config.isolate || !config.isolatePlayer) endIsolation();
        if (!anchor) return;
        if (anchor === primary && config.isolatePlayer) {
          pageFills ||= !primary.closest('.html5-video-player') && fillsPage();
          if (pageFills) return;
        }
        // Measure before isolating: the page's own layout identifies the player box.
        player = anchor === isolatingFrame ? anchor : (config.isolatePlayer ? findPlayer() : null);
        if (player) {
          player.setAttribute('data-streamy-player', '');
          if (player !== isolatingFrame) lastPlayer = player;
        }
        // "frame" pins only the embedded frame; this document's own video stays hidden.
        root.setAttribute('data-streamy-isolate', anchor === isolatingFrame ? 'frame' : '');
        // Rounded overflow clips (YouTube's player) still crop a fixed video in WebKit; cross shadow roots too.
        for (let element = anchor === primary ? parentOf(primary) : anchor; element && element !== root; element = parentOf(element)) {
          const saved = {};
          // Inside the pinned player, keep the provider's stacking so its controls stay above the video.
          const insidePlayer = player && element !== player && player.contains(element);
          const overrides = insidePlayer ? { ...ISOLATE_OVERRIDES, ...PLAYER_PATH_OVERRIDES } : ISOLATE_OVERRIDES;
          for (const [name, value] of Object.entries(overrides)) {
            if (insidePlayer && name === 'z-index') continue;
            saved[name] = { value: element.style.getPropertyValue(name), priority: element.style.getPropertyPriority(name) };
            element.style.setProperty(name, value, 'important');
          }
          isolatedAncestors.push({ element, saved });
        }
        // Players place their controls from script on resize, and pinning resizes the player without one.
        if (config.isolatePlayer) setTimeout(() => window.dispatchEvent(new Event('resize')), 0);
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
        // Hotstar uses a finite sentinel duration for live channels instead of Infinity.
        if (video && (video.duration === Infinity ||
            ((location.hostname === 'hotstar.com' || location.hostname.endsWith('.hotstar.com') ||
              location.hostname === 'jiohotstar.com' || location.hostname.endsWith('.jiohotstar.com')) &&
             location.pathname.endsWith('/live/watch')))) mediaIsLive = true;
        const rangeCount = video?.seekable.length || 0;
        const seekableStart = rangeCount ? video.seekable.start(0) : null;
        const seekableEnd = rangeCount && (!mediaIsLive || video.seekable.end(rangeCount - 1) <= video.currentTime + 86400)
          ? video.seekable.end(rangeCount - 1) : null;
        const resolveImageURL = (raw) => {
          if (!raw || typeof raw !== 'string') return '';
          const trimmed = raw.trim();
          if (!trimmed || trimmed.startsWith('blob:') || trimmed.startsWith('data:')) return '';
          try {
            const parsed = new URL(trimmed, location.href);
            return parsed.protocol === 'https:' ? parsed.href : '';
          } catch (_) { return ''; }
        };
        const metadata = navigator.mediaSession?.metadata;
        let mediaSessionArtwork = '';
        if (Array.isArray(metadata?.artwork) && metadata.artwork.length) {
          let bestScore = -1;
          for (const item of metadata.artwork) {
            const src = resolveImageURL(item?.src);
            if (!src) continue;
            const m = String(item?.sizes || '').match(/(\d+)\s*x\s*(\d+)/i);
            const score = m ? (parseInt(m[1], 10) * parseInt(m[2], 10)) : 0;
            if (score >= bestScore) { bestScore = score; mediaSessionArtwork = src; }
          }
        }
        let ytThumb = '';
        if (location.hostname.endsWith('youtube.com')) {
          const vid = new URLSearchParams(location.search).get('v') ||
            (location.pathname.match(/^\/(?:shorts|live|embed)\/([A-Za-z0-9_-]{11})/) || [])[1];
          if (vid) ytThumb = `https://i.ytimg.com/vi/${vid}/hqdefault.jpg`;
        }
        let ldTitle = '', ldImage = '';
        for (const script of document.querySelectorAll('script[type="application/ld+json"]')) {
          try {
            const parsed = JSON.parse(script.textContent || '');
            const items = Array.isArray(parsed) ? parsed : [parsed];
            for (const obj of items) {
              if (!ldTitle && typeof obj?.name === 'string' && obj.name.trim()) ldTitle = obj.name.trim();
              if (!ldImage) {
                const rawImg = typeof obj?.thumbnailUrl === 'string' ? obj.thumbnailUrl
                  : (Array.isArray(obj?.thumbnailUrl) ? obj.thumbnailUrl[0]
                  : (typeof obj?.image === 'string' ? obj.image
                  : (Array.isArray(obj?.image) ? (typeof obj.image[0] === 'string' ? obj.image[0] : obj.image[0]?.url) : obj?.image?.url)));
                ldImage = resolveImageURL(rawImg);
              }
            }
          } catch (_) {}
          if (ldTitle && ldImage) break;
        }
        const artwork = mediaSessionArtwork
          || resolveImageURL(video?.poster)
          || ytThumb
          || ldImage
          || resolveImageURL(document.querySelector('meta[property="og:image:secure_url"]')?.content)
          || resolveImageURL(document.querySelector('meta[property="og:image"]')?.content)
          || resolveImageURL(document.querySelector('meta[name="twitter:image"]')?.content)
          || resolveImageURL(document.querySelector('link[rel="image_src"]')?.href)
          || '';
        // OTT players often show the active title/episode in player DOM overlays rather than document.title.
        const netflixTitle = Array.from(document.querySelector('[data-uia="video-title"]')?.children || [])
          .map(node => node.textContent.trim()).filter(Boolean).join(' · ');
        const primeTitle = [
          document.querySelector('.atvwebplayersdk-title-text')?.textContent?.trim(),
          document.querySelector('.atvwebplayersdk-subtitle-text')?.textContent?.trim()
        ].filter(Boolean).join(' · ');
        const domTitle = netflixTitle || primeTitle
          || document.querySelector('[data-testid="player-title"], [class*="player-title"], [class*="PlayerTitle"], h1.ytd-watch-metadata yt-formatted-string, #title h1 yt-formatted-string')?.textContent?.trim()
          || '';
        const msTitle = [metadata?.title?.trim(), metadata?.artist?.trim()].filter((s, i) => s && (i === 0 || (s !== metadata?.title?.trim() && s.length < 60 && !/^(netflix|prime video|jiohotstar|hotstar|sonyliv|zee5|youtube)$/i.test(s)))).join(' · ');
        const pageTitle = msTitle || domTitle || ldTitle || document.querySelector('meta[property="og:title"]')?.content?.trim() || document.title;
        const area = video ? visibleArea(video) : 0;
        const viewport = Math.max(1, window.innerWidth * window.innerHeight);
        return {
          kind: 'state', frameID, area, coverage: Math.round(Math.min(1, area / viewport) * 100) / 100,
          hasVideo: !!video,
          videoWidth: video ? video.videoWidth : 0,
          videoHeight: video ? video.videoHeight : 0,
          playing: !!video && !video.paused && !video.ended,
          inFullscreen: !!document.fullscreenElement,
          position: video && Number.isFinite(video.currentTime) ? video.currentTime : 0,
          duration: video && Number.isFinite(video.duration) ? video.duration : 0,
          isLive: mediaIsLive, isAd: Boolean(video?.closest?.('.ad-showing, .ad-interrupting')), seekableStart, seekableEnd, errorCode: video?.error?.code ?? null,
          buffered, droppedFrames: quality?.droppedVideoFrames ?? null,
          totalFrames: quality?.totalVideoFrames ?? null, stalls,
          waiting: !!video && !video.paused && !video.ended && (waiting || video.readyState < 3),
          pageURL: location.href, pageTitle,
          ended: !!video?.ended, volume: video?.volume ?? 1, muted: !!video?.muted,
          playbackRate: video && Number.isFinite(video.playbackRate) && video.playbackRate > 0 ? video.playbackRate : 1,
          canPictureInPicture: !!video && (!!document.pictureInPictureEnabled || !!video.webkitSupportsPresentationMode?.('picture-in-picture')),
          pictureInPicture: !!document.pictureInPictureElement || video?.webkitPresentationMode === 'picture-in-picture',
          hasCaptions: tracks.length > 0, captionsEnabled: tracks.some(t => t.mode === 'showing'), artwork,
          intentSerial,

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
        if (config.isolate && !pageFills && !isolatingFrame && (!primary !== !root.hasAttribute('data-streamy-isolate') || (primary && (!isolatedAncestors.length || isolationMoved())))) updateIsolation();
        const nextKey = primary ? location.href + '|' + primary.currentSrc : '';
        if (mediaKey !== nextKey) { mediaKey = nextKey; mediaChangedAt = Date.now(); mediaIsLive = false; stalls = 0; waiting = false; }
        scheduleReport();
      }

      // Suspended (background) sources skip layout work; configure() rescans when they become active.
      function scheduleScan() {
        if (!scanTimer && config.active) scanTimer = setTimeout(scan, SCAN_DELAY_MS);
      }

      function configure(next) {
        if (typeof next.active === 'boolean') config.active = next.active;
        if (typeof next.fill === 'boolean') config.fill = next.fill;
        if (typeof next.inlineFill === 'boolean') config.inlineFill = next.inlineFill;
        if (typeof next.isolate === 'boolean') config.isolate = next.isolate;
        if (typeof next.isolateFill === 'boolean') config.isolateFill = next.isolateFill;
        if (typeof next.isolatePlayer === 'boolean') config.isolatePlayer = next.isolatePlayer;
        root.toggleAttribute('data-streamy-fill', config.fill);
        root.toggleAttribute('data-streamy-isolate-fill', config.isolateFill);
        updateIsolation();
        scan();
      }

      let applyingSync = 0;
      let intentSerial = 0;
      let lastTrustedInputAt = 0;
      let mediaChangedAt = Date.now();
      for (const ev of ['pointerdown', 'keydown']) {
        window.addEventListener(ev, e => { if (e.isTrusted) lastTrustedInputAt = Date.now(); }, true);
      }

      function nativeAction(action, position) {
        try {
          document.documentElement.removeAttribute('data-streamy-native-handled');
          document.dispatchEvent(new CustomEvent('streamy-native-sync', { detail: { action, position } }));
          const ok = document.documentElement.getAttribute('data-streamy-native-handled') === '1';
          document.documentElement.removeAttribute('data-streamy-native-handled');
          return ok;
        } catch (_) {
          return false;
        }
      }

      async function sync(payload) {
        if (!primary || !payload) return { ok: false };
        applyingSync++;
        try {
          const wantPlaying = !!payload.playing;
          const wantPos = Number(payload.position);
          const wantRate = Number(payload.rate);
          const isLive = !!payload.isLive || mediaIsLive;

          if (Number.isFinite(wantRate) && wantRate >= 0.25 && wantRate <= 4 && Math.abs(primary.playbackRate - wantRate) > 0.01) {
            primary.playbackRate = wantRate;
          }
          if (!isLive && Number.isFinite(wantPos) && wantPos >= 0 && Math.abs(primary.currentTime - wantPos) > 1.2) {
            if (!nativeAction('seek', wantPos)) {
              if (primary.seekable.length) {
                const end = primary.seekable.end(primary.seekable.length - 1);
                primary.currentTime = Math.min(end, Math.max(primary.seekable.start(0), wantPos));
              }
            }
          }
          if (wantPlaying) {
            if (!nativeAction('play', 0)) {
              try { await primary.play(); } catch (_) {}
            }
          } else {
            if (!nativeAction('pause', 0)) {
              primary.pause();
            }
          }
          report();
          return { ok: true, playing: !primary.paused && !primary.ended, position: primary.currentTime };
        } finally {
          setTimeout(() => { applyingSync = Math.max(0, applyingSync - 1); }, 400);
        }
      }

      async function command(action, value) {
        if (!primary && action !== 'exitFullscreen') return 'No accessible video was found. Use the service’s player controls.';
        const isUserPlayback = ['toggle', 'play', 'pause', 'seek', 'position', 'live', 'rate'].includes(action);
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
              const clamped = Math.min(end, Math.max(primary.seekable.start(0), target));
              if (!nativeAction('seek', clamped)) primary.currentTime = clamped;
              break;
            }
            case 'live':
              if (!mediaIsLive || !primary.seekable.length) return 'This player does not expose a live seek range.';
              const liveEnd = primary.seekable.end(primary.seekable.length - 1);
              if (!Number.isFinite(liveEnd) || liveEnd > primary.currentTime + 86400) return 'The live edge is not available yet. Use the service’s LIVE control.';
              primary.currentTime = Math.max(primary.seekable.start(primary.seekable.length - 1), liveEnd - 1);
              await primary.play();
              break;
            case 'volume': primary.volume = Math.min(1, Math.max(0, value)); primary.muted = false; break;
            case 'mute': primary.muted = !primary.muted; break;
            case 'rate': primary.playbackRate = Math.min(4, Math.max(0.25, value || 1)); break;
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
          if (isUserPlayback) intentSerial++;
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
      for (const event of ['play', 'pause', 'seeking']) document.addEventListener(event, e => {
        if (e.target !== primary) return;
        const inNativeChrome = document.pictureInPictureElement === primary ||
          primary.webkitPresentationMode === 'picture-in-picture' ||
          primary.webkitPresentationMode === 'fullscreen';
        const recentInput = Date.now() - lastTrustedInputAt <= 1200;
        const settledAfterLoad = Date.now() - mediaChangedAt > 1800;
        if (applyingSync === 0 && (inNativeChrome || (recentInput && settledAfterLoad))) {
          intentSerial++;
        }
        if (event !== 'seeking') waiting = false;
        report();
      }, true);
      for (const event of ['playing', 'canplay', 'seeked', 'ended']) document.addEventListener(event, e => {
        if (e.target === primary) { waiting = false; report(); }
      }, true);
      const MEDIA_EVENTS = ['loadedmetadata', 'resize', 'durationchange', 'play', 'playing', 'pause', 'ended', 'emptied', 'fullscreenchange', 'volumechange', 'ratechange', 'enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged', 'seeked', 'progress', 'error'];
      for (const name of MEDIA_EVENTS) document.addEventListener(name, scheduleScan, true);
      document.addEventListener('visibilitychange', () => {
        report();
      });
      window.addEventListener('resize', scheduleScan, { passive: true });
      document.addEventListener('scroll', scheduleScan, { capture: true, passive: true });
      new MutationObserver(scheduleScan).observe(root, { childList: true, subtree: true });

      // ZEE5's web player drops or double-handles keyboard shortcuts in WebKit when focus leaves its player wrapper.
      // Handle standard playback keys reliably in capture phase whenever a video is active and focus isn't in a text field.
      const host = (location.hostname || '').toLowerCase();
      if (host === 'zee5.com' || host.endsWith('.zee5.com')) {
        window.addEventListener('keydown', event => {
          if (!primary || event.metaKey || event.ctrlKey || event.altKey) return;
          const target = event.target;
          if (target instanceof HTMLElement) {
            const tag = target.tagName;
            if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || target.isContentEditable) return;
          }
          const key = event.key;
          const lower = key.length === 1 ? key.toLowerCase() : key;
          let handled = true;
          switch (lower) {
            case ' ':
            case 'k':
              void command('toggle');
              break;
            case 'ArrowLeft':
            case 'j':
              void command('seek', -10);
              break;
            case 'ArrowRight':
            case 'l':
              void command('seek', 10);
              break;
            case 'ArrowUp':
              void command('volume', Math.min(1, (primary.muted ? 0 : primary.volume) + 0.1));
              break;
            case 'ArrowDown':
              void command('volume', Math.max(0, primary.volume - 0.1));
              break;
            case 'm':
              void command('mute');
              break;
            case 'c':
              void command('captions');
              break;
            case 'f':
              if (window.webkit?.messageHandlers?.streamyFullscreen) {
                window.webkit.messageHandlers.streamyFullscreen.postMessage('toggle').then(
                  reply => { if (reply === 'native') void command('fullscreen'); },
                  () => { void command('fullscreen'); }
                );
              } else {
                void command('fullscreen');
              }
              break;
            default:
              handled = false;
          }
          if (handled) {
            event.preventDefault();
            event.stopImmediatePropagation();
          }
        }, true);
      }

      // ⇧> and ⇧< step the playback speed by 0.25× on every source. The keys reach whichever frame has focus, so a frame
      // without the video passes the step down to its child frames, where the player usually lives.
      let speedBadge = null;
      let speedBadgeTimer = 0;
      function showSpeed(rate) {
        if (!speedBadge) {
          speedBadge = document.createElement('div');
          Object.assign(speedBadge.style, {
            position: 'fixed', top: '12%', left: '50%', transform: 'translateX(-50%)', zIndex: '2147483647',
            padding: '8px 16px', borderRadius: '10px', background: 'rgba(0, 0, 0, 0.72)', color: '#fff',
            font: '600 20px -apple-system, BlinkMacSystemFont, sans-serif', pointerEvents: 'none', transition: 'opacity 0.2s',
          });
        }
        const host = document.fullscreenElement && !(document.fullscreenElement instanceof HTMLVideoElement)
          ? document.fullscreenElement : document.documentElement;
        if (speedBadge.parentNode !== host) host.appendChild(speedBadge);
        speedBadge.textContent = `${rate}×`;
        speedBadge.style.opacity = '1';
        clearTimeout(speedBadgeTimer);
        speedBadgeTimer = setTimeout(() => { speedBadge.style.opacity = '0'; }, 900);
      }
      function stepSpeed(direction) {
        const video = primary || findPrimary();
        if (!video) {
          for (let i = 0; i < window.frames.length; i++) {
            try { window.frames[i].postMessage({ streamySpeedStep: direction }, '*'); } catch (_) {}
          }
          return;
        }
        const next = Math.min(4, Math.max(0.25, Math.round((video.playbackRate + direction * 0.25) * 4) / 4));
        video.playbackRate = next;
        showSpeed(next);
      }
      window.addEventListener('message', event => {
        const direction = event.data?.streamySpeedStep;
        if (direction === 1 || direction === -1) stepSpeed(direction);
      });
      window.addEventListener('keydown', event => {
        if ((event.key !== '>' && event.key !== '<') || event.metaKey || event.ctrlKey || event.altKey) return;
        const target = event.target;
        if (target instanceof HTMLElement &&
            (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.tagName === 'SELECT' || target.isContentEditable)) return;
        stepSpeed(event.key === '>' ? 1 : -1);
        // Keep the page's own speed shortcut (YouTube's) from stepping a second time.
        event.preventDefault();
        event.stopImmediatePropagation();
      }, true);

      window.__streamyVideo = { configure, command, sync };
      post({ kind: 'ready' });
      scan();
    })();
    """#
}

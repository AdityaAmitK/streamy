// Streamy AdGuard Scriptlets (injected at document_start in page world on WebKit and main world on Electron).
// Handles first-party ad JSON pruning (YouTube, ZEE5, JioHotstar, FanCode) and residual ad-skip fallbacks.
// Note: SonyLIV relies strictly on AdGuard's google-ima3 redirect stub (no Response/JSON hooks) so OTP auth is untouched.
(() => {
  if (window.__streamyAdGuardInstalled) return;
  window.__streamyAdGuardInstalled = true;

  const host = (location.hostname || '').toLowerCase();
  const isYouTube = host === 'youtube.com' || host.endsWith('.youtube.com');
  const isZee5 = host === 'zee5.com' || host.endsWith('.zee5.com');
  const isHotstar = host === 'hotstar.com' || host.endsWith('.hotstar.com') || host === 'jiohotstar.com' || host.endsWith('.jiohotstar.com');
  const isFanCode = host === 'fancode.com' || host.endsWith('.fancode.com');

  const YT_AD_KEYS = ['adPlacements', 'playerAds', 'adSlots', 'adBreakHeartbeatParams'];
  const ZEE5_AD_KEYS = new Set([
    'ad_url', 'adUrl', 'ad_markers', 'adMarkers', 'ad_priority', 'adPriority',
    'ad_tag', 'adTag', 'adTagUrl', 'vmap_url', 'vmapUrl', 'vast_url', 'vastUrl',
    'ima_ad_tag', 'imaAdTag', 'preroll', 'midroll', 'postroll',
    'prerollAds', 'midrollAds', 'adBreaks', 'adPods', 'ad_config', 'adConfig',
    'ads_visibility', 'dai_asset_key', 'daiAssetKey', 'cuepoints', 'ad_server'
  ]);

  function pruneKeysShallow(obj, keys) {
    if (!obj || typeof obj !== 'object') return obj;
    for (const key of keys) {
      if (Object.prototype.hasOwnProperty.call(obj, key)) {
        try {
          if (Array.isArray(obj[key])) obj[key] = [];
          else delete obj[key];
        } catch (_) {}
      }
    }
    return obj;
  }

  function pruneZee5Deep(obj, depth = 0) {
    if (!obj || typeof obj !== 'object' || depth > 7) return obj;
    if (Array.isArray(obj)) {
      for (let i = 0; i < obj.length; i++) pruneZee5Deep(obj[i], depth + 1);
      return obj;
    }
    for (const key of Object.keys(obj)) {
      if (ZEE5_AD_KEYS.has(key)) {
        try {
          if (Array.isArray(obj[key])) obj[key] = [];
          else if (typeof obj[key] === 'boolean') obj[key] = false;
          else if (typeof obj[key] === 'string') obj[key] = '';
          else delete obj[key];
        } catch (_) {}
      } else {
        const val = obj[key];
        if (val && typeof val === 'object') pruneZee5Deep(val, depth + 1);
      }
    }
    return obj;
  }

  function pruneHotstarInterventions(data) {
    try {
      const wrappers = data?.success?.page?.spaces?.player?.widget_wrappers;
      if (!Array.isArray(wrappers)) return data;
      for (const w of wrappers) {
        const idata = w?.widget?.data?.intervention_data;
        if (!idata) continue;
        if (Array.isArray(idata.interventions)) {
          for (const item of idata.interventions) {
            if (item?.meta && 'preroll' in item.meta) delete item.meta.preroll;
          }
        }
        if (Array.isArray(idata.sources)) {
          for (const src of idata.sources) {
            if (src?.meta && 'midroll' in src.meta) delete src.meta.midroll;
          }
        }
      }
    } catch (_) {}
    return data;
  }

  function pruneYouTubePayload(data) {
    if (!data || typeof data !== 'object') return data;
    pruneKeysShallow(data, YT_AD_KEYS);
    if (data.playerResponse && typeof data.playerResponse === 'object') {
      pruneKeysShallow(data.playerResponse, YT_AD_KEYS);
    }
    if (Array.isArray(data)) {
      for (const item of data) {
        if (item && typeof item === 'object' && item.playerResponse) {
          pruneKeysShallow(item.playerResponse, YT_AD_KEYS);
        }
      }
    }
    return data;
  }

  if (isYouTube) {
    try {
      let currentPlayerResponse = pruneYouTubePayload(window.ytInitialPlayerResponse);
      Object.defineProperty(window, 'ytInitialPlayerResponse', {
        configurable: true,
        enumerable: true,
        get() { return currentPlayerResponse; },
        set(val) { currentPlayerResponse = pruneYouTubePayload(val); }
      });
    } catch (_) {}

    const origParse = JSON.parse;
    JSON.parse = function (...args) {
      const result = origParse.apply(this, args);
      if (result && typeof result === 'object') {
        if ('adPlacements' in result || 'playerAds' in result || 'adSlots' in result || 'playerResponse' in result) {
          pruneYouTubePayload(result);
        }
      }
      return result;
    };

    if (typeof Response !== 'undefined' && Response.prototype && Response.prototype.json) {
      const origJson = Response.prototype.json;
      Response.prototype.json = function (...args) {
        return origJson.apply(this, args).then((data) => pruneYouTubePayload(data));
      };
    }

    let wasAdShowing = false;
    let savedMuted = false;

    const handleYouTubeAd = () => {
      const player = document.getElementById('movie_player') || document.querySelector('.html5-video-player');
      const skipBtn = document.querySelector(
        '.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-ad-overlay-close-button'
      );
      if (skipBtn instanceof HTMLElement && skipBtn.offsetParent !== null) {
        skipBtn.click();
      }
      const adShowing = !!player && (
        player.classList.contains('ad-showing') ||
        player.classList.contains('ad-interrupting')
      );
      const video = player ? player.querySelector('video') : document.querySelector('video');
      if (adShowing && video instanceof HTMLVideoElement) {
        if (!wasAdShowing) {
          savedMuted = video.muted;
          wasAdShowing = true;
        }
        video.muted = true;
        if (Number.isFinite(video.duration) && video.duration > 0 && video.currentTime < video.duration - 0.1) {
          try { video.currentTime = video.duration; } catch (_) {}
        }
        if (video.paused) video.play().catch(() => {});
      } else if (wasAdShowing && video instanceof HTMLVideoElement) {
        wasAdShowing = false;
        video.muted = savedMuted;
      }
    };

    const startYouTubeObserver = () => {
      if (!document.documentElement) return;
      // YouTube changes classes many times a second during playback; check at most every 100 ms.
      let pending = 0;
      const obs = new MutationObserver(() => {
        if (!pending) pending = setTimeout(() => { pending = 0; handleYouTubeAd(); }, 100);
      });
      obs.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class'] });
      setInterval(handleYouTubeAd, 500);
    };

    if (document.documentElement) startYouTubeObserver();
    else document.addEventListener('DOMContentLoaded', startYouTubeObserver, { once: true });
  }

  if (isZee5) {
    // ZEE5 counts failed no-cors fetches and checks for an ad iframe even
    // after one failure. Answer only its top-level connectivity probes locally.
    // Script loads and ad delivery remain subject to the normal network rules.
    if (window === window.top && typeof window.fetch === 'function') {
      const probes = new Set([
        'https://pagead2.googlesyndication.com/pagead/show_ads.js',
        'https://googleads.g.doubleclick.net/pagead/id',
        'https://static.doubleclick.net/instream/ad_status.js',
        'https://imasdk.googleapis.com/js/sdkloader/ima3.js'
      ]);
      const originalFetch = window.fetch;
      window.fetch = function (input, init) {
        if (input instanceof Request && init?.mode === 'no-cors' &&
            (init.method ?? input.method) === 'GET' && probes.has(input.url)) {
          return Promise.resolve(new Response(null, { status: 204 }));
        }
        return originalFetch.apply(this, arguments);
      };
    }

    // Hook both JSON.parse (catches XHR + fetch) and Response.prototype.json for ZEE5 playback responses.
    const looksLikePlayback = (obj) =>
      obj && typeof obj === 'object' && (
        'video_details' in obj || 'assetDetails' in obj || 'keyOsDetails' in obj ||
        'ad_url' in obj || 'ad_markers' in obj || 'ad_priority' in obj || 'dai_asset_key' in obj ||
        'adBreaks' in obj || 'vmap_url' in obj
      );

    const origParse = JSON.parse;
    JSON.parse = function (...args) {
      const result = origParse.apply(this, args);
      if (looksLikePlayback(result)) pruneZee5Deep(result);
      return result;
    };

    if (typeof Response !== 'undefined' && Response.prototype && Response.prototype.json) {
      const origJson = Response.prototype.json;
      Response.prototype.json = function (...args) {
        return origJson.apply(this, args).then((data) => {
          if (looksLikePlayback(data)) pruneZee5Deep(data);
          return data;
        });
      };
    }

    // Fallback: mute + fast-forward any ad video container and click Skip Ad if an ad still slips through.
    const handleZee5Ad = () => {
      const skipBtn = document.querySelector(
        '[class*="skip-ad" i], [class*="skipAd" i], [data-testid*="skip" i], button[aria-label*="skip ad" i]'
      );
      if (skipBtn instanceof HTMLElement && skipBtn.offsetParent !== null) {
        skipBtn.click();
      }
      const adContainer = document.querySelector('div[playeradtag="ad"], [class*="ima-ad" i], [class*="ad-container" i]');
      const adVideo = adContainer?.querySelector('video');
      if (adVideo instanceof HTMLVideoElement) {
        adVideo.muted = true;
        if (Number.isFinite(adVideo.duration) && adVideo.duration > 0 && adVideo.currentTime < adVideo.duration - 0.1) {
          try { adVideo.currentTime = adVideo.duration; } catch (_) {}
        }
      }
    };
    setInterval(handleZee5Ad, 500);
  }

  if (isHotstar) {
    const origParse = JSON.parse;
    JSON.parse = function (...args) {
      const result = origParse.apply(this, args);
      if (result && typeof result === 'object' && result.success?.page?.spaces?.player) {
        pruneHotstarInterventions(result);
      }
      return result;
    };

    if (typeof Response !== 'undefined' && Response.prototype && Response.prototype.json) {
      const origJson = Response.prototype.json;
      Response.prototype.json = function (...args) {
        return origJson.apply(this, args).then((data) => {
          if (data && typeof data === 'object' && data.success?.page?.spaces?.player) {
            pruneHotstarInterventions(data);
          }
          return data;
        });
      };
    }
  }

  if (isFanCode) {
    const clickSkip = () => {
      const btn = document.querySelector(
        '[class*="skip-ad" i], [class*="skipAd" i], button[aria-label*="skip ad" i]'
      );
      if (btn instanceof HTMLElement && btn.offsetParent !== null) btn.click();
    };
    setInterval(clickSkip, 800);
  }
})();

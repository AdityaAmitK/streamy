import Foundation
import WebKit

/// Automatically skips YouTube Premium "Jump ahead" segments silently on macOS.
///
/// Uses only YouTube Premium's own `timelyActionsOverlayViewModel` data (and visible Jump ahead overlay button fallback)
/// without third-party sponsor databases or ad-blocking rules. Off by default.
enum YouTubeJumpAhead {
    static let enabledKey = "youtubeAutoJumpAhead"
    static let changed = Notification.Name("StreamyYouTubeAutoJumpAheadChanged")

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    @MainActor
    static func userScript() -> WKUserScript {
        let initial = isEnabled ? "true" : "false"
        let script = source.replacingOccurrences(of: "__INITIAL_ENABLED__", with: initial)
        return WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    @MainActor
    static func applyEnabledState(to webView: WKWebView?) {
        guard let webView else { return }
        let flag = isEnabled ? "true" : "false"
        webView.evaluateJavaScript("window.__streamySetAutoJumpAhead?.(\(flag));", in: nil, in: .page) { _ in }
    }

    private static let source = #"""
    (() => {
      if (!/(^|\.)youtube\.com$/i.test(location.hostname)) return;
      if (window.__streamyYouTubeJumpAhead) return;
      window.__streamyYouTubeJumpAhead = true;

      let enabled = __INITIAL_ENABLED__;
      let currentVideoId = null;
      let segments = [];
      let handledKeys = new Set();
      let lastSkipAt = 0;

      function getCurrentVideoId() {
        try {
          if (location.pathname !== '/watch') return null;
          return new URLSearchParams(location.search).get('v') || null;
        } catch (_) {
          return null;
        }
      }

      function syncVideoId() {
        const videoId = getCurrentVideoId();
        if (videoId === currentVideoId) return;
        currentVideoId = videoId;
        segments = [];
        handledKeys.clear();
      }

      function findTimelyActions(obj, out, seen, depth) {
        if (!obj || typeof obj !== 'object' || depth > 24 || seen.has(obj)) return;
        seen.add(obj);
        if (Array.isArray(obj)) {
          for (let i = 0; i < obj.length; i++) findTimelyActions(obj[i], out, seen, depth + 1);
          return;
        }
        for (const [key, val] of Object.entries(obj)) {
          if (key === 'timelyActions' && Array.isArray(val)) out.push(val);
          else findTimelyActions(val, out, seen, depth + 1);
        }
      }

      function extractSeekCommand(onTap) {
        if (!onTap || typeof onTap !== 'object') return null;
        const commands = onTap.serialCommand?.commands;
        if (Array.isArray(commands)) {
          for (const cmd of commands) {
            const seek = cmd?.innertubeCommand?.seekToVideoTimestampCommand || cmd?.seekToVideoTimestampCommand;
            if (seek) return seek;
          }
        }
        return onTap.innertubeCommand?.seekToVideoTimestampCommand || onTap.seekToVideoTimestampCommand || null;
      }

      function ingestPayload(data) {
        syncVideoId();
        if (!currentVideoId || !data || typeof data !== 'object') return;
        const lists = [];
        findTimelyActions(data, lists, new WeakSet(), 0);
        for (const list of lists) {
          for (const action of list) {
            const vm = action?.timelyActionViewModel;
            if (!vm) continue;
            if (vm.smartSkipMetadata?.loggingData?.isCounterfactual === true) continue;
            const seekCmd = extractSeekCommand(vm.rendererContext?.commandContext?.onTap);
            if (!seekCmd) continue;
            if (seekCmd.videoId && seekCmd.videoId !== currentVideoId) continue;
            const startMs = Number(vm.startTimeMilliseconds ?? vm.smartSkipMetadata?.loggingData?.startMilliseconds);
            const targetMs = Number(seekCmd.offsetFromVideoStartMilliseconds);
            const endMs = Number(vm.endTimeMilliseconds ?? targetMs);
            if (!Number.isFinite(startMs) || !Number.isFinite(targetMs) || targetMs <= startMs + 500) continue;
            const startSec = startMs / 1000;
            const targetSec = targetMs / 1000;
            const endSec = Number.isFinite(endMs) ? Math.max(endMs / 1000, startSec) : targetSec;
            const key = `${Math.round(startMs)}:${Math.round(targetMs)}`;
            if (!segments.some(s => s.key === key)) {
              segments.push({ startSec, endSec, targetSec, key });
            }
          }
        }
      }

      function refreshFromPage() {
        syncVideoId();
        if (!currentVideoId) return;
        try {
          const flexy = document.querySelector('ytd-watch-flexy');
          if (flexy?.data) ingestPayload(flexy.data);
        } catch (_) {}
        try {
          if (window.ytInitialData) ingestPayload(window.ytInitialData);
        } catch (_) {}
        try {
          const player = document.getElementById('movie_player');
          if (player && typeof player.getPlayerResponse === 'function') {
            ingestPayload(player.getPlayerResponse());
          }
        } catch (_) {}
      }

      function checkPlayback() {
        if (!enabled) return;
        syncVideoId();
        if (!currentVideoId) return;
        const player = document.getElementById('movie_player');
        const video = player?.querySelector('video');
        if (!video || video.paused || video.ended || video.seeking) return;
        if (Date.now() - lastSkipAt < 800) return;
        const t = video.currentTime;
        if (!Number.isFinite(t)) return;

        if (segments.length === 0) refreshFromPage();

        for (const seg of segments) {
          if (handledKeys.has(seg.key)) continue;
          const windowEnd = Math.max(seg.endSec, seg.targetSec - 0.5);
          if (t >= seg.startSec && t < seg.targetSec - 0.5 && t <= windowEnd) {
            handledKeys.add(seg.key);
            lastSkipAt = Date.now();
            try {
              if (typeof player.seekTo === 'function') player.seekTo(seg.targetSec, true);
              else video.currentTime = seg.targetSec;
            } catch (_) {
              video.currentTime = seg.targetSec;
            }
            return;
          }
        }

        // Fallback: if YouTube rendered a visible Jump ahead overlay button, click it silently.
        const overlay = player.querySelector('.ytp-timely-actions-overlay');
        if (overlay) {
          const btn = Array.from(overlay.querySelectorAll('button, [role="button"]')).find(el => {
            if (el.disabled || el.getAttribute('aria-disabled') === 'true') return false;
            const text = ((el.textContent || '') + ' ' + (el.getAttribute('aria-label') || '')).trim();
            if (!/\bjump ahead\b/i.test(text)) return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          });
          if (btn) {
            const insideHandled = segments.some(s => handledKeys.has(s.key) && t >= s.startSec - 1 && t < s.targetSec);
            if (!insideHandled) {
              lastSkipAt = Date.now();
              btn.click();
            }
          }
        }
      }

      // Hook fetch to capture YouTube Premium timelyActions on SPA video navigations.
      const originalFetch = window.fetch;
      if (typeof originalFetch === 'function') {
        window.fetch = function (...args) {
          const promise = originalFetch.apply(this, args);
          try {
            const url = typeof args[0] === 'string' ? args[0] : (args[0]?.url || '');
            if (url.includes('/youtubei/v1/next') || url.includes('/youtubei/v1/player')) {
              promise.then(res => {
                if (res && res.ok) res.clone().json().then(ingestPayload).catch(() => {});
              }).catch(() => {});
            }
          } catch (_) {}
          return promise;
        };
      }

      document.addEventListener('DOMContentLoaded', refreshFromPage, { once: true });
      document.addEventListener('yt-navigate-finish', () => {
        syncVideoId();
        refreshFromPage();
      });
      document.addEventListener('yt-page-data-updated', () => {
        syncVideoId();
        refreshFromPage();
      });
      document.addEventListener('timeupdate', event => {
        if (event.target instanceof HTMLVideoElement) checkPlayback();
      }, true);

      setInterval(checkPlayback, 500);

      window.__streamySetAutoJumpAhead = next => {
        enabled = Boolean(next);
        if (enabled) {
          refreshFromPage();
          checkPlayback();
        }
      };
    })();
    """#
}

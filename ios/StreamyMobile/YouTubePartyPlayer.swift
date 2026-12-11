import SwiftUI
import WebKit

/// Extracts an 11-character YouTube video ID from standard watch, short, live, embed, or youtu.be URLs.
enum YouTubePartyURL {
    private static let idPattern = try! NSRegularExpression(
        pattern: #"(?:youtube\.com/(?:watch\?.*v=|shorts/|live/|embed/)|youtu\.be/)([A-Za-z0-9_-]{11})"#
    )

    static func videoID(from urlString: String) -> String? {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            return nil
        }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = components.queryItems?.first(where: { $0.name == "v" })?.value,
           v.count == 11 {
            return v
        }
        let range = NSRange(urlString.startIndex..<urlString.endIndex, in: urlString)
        guard let match = idPattern.firstMatch(in: urlString, range: range),
              let idRange = Range(match.range(at: 1), in: urlString) else {
            return nil
        }
        return String(urlString[idRange])
    }

    static func canonicalURL(for videoID: String) -> URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)")!
    }
}

/// Inline YouTube IFrame Player synchronized bidirectionally with `WatchPartyStore`.
struct YouTubePartyPlayerView: UIViewRepresentable {
    let videoID: String
    let store: WatchPartyStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let controller = WKUserContentController()
        controller.add(context.coordinator, name: Coordinator.handlerName)
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

        context.coordinator.attach(webView: webView, initialVideoID: videoID)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.loadVideoIfNeeded(videoID)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.teardown(webView: webView)
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        nonisolated static let handlerName = "ytParty"
        static let sourceID = "ios-youtube-party"

        private let store: WatchPartyStore
        private weak var webView: WKWebView?
        private var loadedVideoID: String?
        private var playerReady = false
        private var isApplyingRemote = false
        private var ignoreLocalUntil: Date = .distantPast
        private var intentSerial = 0
        private var pendingApply: (playing: Bool, position: Double, rate: Double)?

        init(store: WatchPartyStore) {
            self.store = store
            super.init()
        }

        func attach(webView: WKWebView, initialVideoID: String) {
            self.webView = webView
            self.loadedVideoID = initialVideoID

            store.registerPlaybackHandler(id: Self.sourceID, open: nil) { [weak self] playing, positionSec, playbackRate in
                guard let self else { return false }
                return self.applyRemote(playing: playing, positionSec: positionSec, playbackRate: playbackRate)
            }

            let startSec = max(0, Int(store.expectedPositionSec()))
            let autoplay = store.party?.isPlaying == true ? 1 : 0
            let html = Self.playerHTML(videoID: initialVideoID, startSec: startSec, autoplay: autoplay)
            webView.loadHTMLString(html, baseURL: URL(string: "https://streamy.adityakinjawadekar.com/"))
            store.reportLocalPlaybackPage(YouTubePartyURL.canonicalURL(for: initialVideoID), sourceID: Self.sourceID)
        }

        func loadVideoIfNeeded(_ videoID: String) {
            guard videoID != loadedVideoID else { return }
            loadedVideoID = videoID
            store.reportLocalPlaybackPage(YouTubePartyURL.canonicalURL(for: videoID), sourceID: Self.sourceID)

            let startSec = max(0, store.expectedPositionSec())
            let shouldPlay = store.party?.isPlaying == true
            if playerReady {
                let js = "window.__streamyLoadVideo(\(Self.jsString(videoID)), \(startSec), \(shouldPlay ? "true" : "false"));"
                webView?.evaluateJavaScript(js, completionHandler: nil)
            } else {
                let html = Self.playerHTML(videoID: videoID, startSec: Int(startSec), autoplay: shouldPlay ? 1 : 0)
                webView?.loadHTMLString(html, baseURL: URL(string: "https://streamy.adityakinjawadekar.com/"))
            }
        }

        func teardown(webView: WKWebView) {
            store.reportLocalPlaybackEnded(sourceID: Self.sourceID)
            store.unregisterPlaybackHandler(id: Self.sourceID)
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
            webView.navigationDelegate = nil
            self.webView = nil
        }

        private func applyRemote(playing: Bool, positionSec: Double, playbackRate: Double) -> Bool {
            guard playerReady, let webView else {
                pendingApply = (playing, positionSec, playbackRate)
                return false
            }
            isApplyingRemote = true
            ignoreLocalUntil = Date().addingTimeInterval(1.1)
            let safePos = max(0, positionSec)
            let safeRate = max(0.25, min(2.0, playbackRate))
            let js = "window.__streamyApply(\(playing ? "true" : "false"), \(safePos), \(safeRate));"
            webView.evaluateJavaScript(js) { [weak self] _, _ in
                Task { @MainActor in self?.isApplyingRemote = false }
            }
            return true
        }

        nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == Self.handlerName,
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            nonisolated(unsafe) let payload = body
            Task { @MainActor in
                self.handleMessage(type: type, body: payload)
            }
        }

        private func handleMessage(type: String, body: [String: Any]) {
            switch type {
            case "ready":
                playerReady = true
                if let pending = pendingApply {
                    pendingApply = nil
                    _ = applyRemote(playing: pending.playing, positionSec: pending.position, playbackRate: pending.rate)
                } else if let party = store.party, party.isActive {
                    _ = applyRemote(playing: party.isPlaying, positionSec: store.expectedPositionSec(), playbackRate: party.playbackRate)
                }

            case "state", "time":
                guard let videoID = loadedVideoID else { return }
                let playing = body["playing"] as? Bool ?? false
                let buffering = body["buffering"] as? Bool ?? false
                let position = body["position"] as? Double ?? 0
                let duration = body["duration"] as? Double ?? 0
                let ended = body["ended"] as? Bool ?? false

                if ended {
                    if store.hasNextInQueue && store.canControlPlayback {
                        Task { await store.advanceQueue(fromItemId: store.party?.currentQueueItemId) }
                    }
                    return
                }

                let isLocalAction = type == "state" && !isApplyingRemote && Date() >= ignoreLocalUntil
                if isLocalAction {
                    intentSerial += 1
                }
                store.reportLocalPlayback(
                    url: YouTubePartyURL.canonicalURL(for: videoID),
                    title: store.party?.title,
                    playing: playing,
                    position: position,
                    duration: duration,
                    isAd: false,
                    buffering: buffering,
                    isLive: false,
                    intentSerial: intentSerial,
                    sourceID: Self.sourceID
                )

            default:
                break
            }
        }

        private static func jsString(_ value: String) -> String {
            let escaped = value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
            return "'\(escaped)'"
        }

        private static func playerHTML(videoID: String, startSec: Int, autoplay: Int) -> String {
            """
            <!doctype html>
            <html>
            <head>
              <meta charset="utf-8">
              <meta name="referrer" content="strict-origin-when-cross-origin">
              <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
              <style>
                html, body, #player { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; overflow: hidden; }
              </style>
            </head>
            <body>
              <div id="player"></div>
              <script src="https://www.youtube.com/iframe_api"></script>
              <script>
                let player = null;
                let remoteGuardUntil = 0;
                let lastReportedPos = 0;

                function post(msg) {
                  try { window.webkit.messageHandlers.ytParty.postMessage(msg); } catch (_) {}
                }

                function onYouTubeIframeAPIReady() {
                  player = new YT.Player('player', {
                    host: 'https://www.youtube.com',
                    videoId: \(jsString(videoID)),
                    playerVars: {
                      playsinline: 1,
                      autoplay: \(autoplay),
                      start: \(startSec),
                      rel: 0,
                      modestbranding: 1,
                      enablejsapi: 1,
                      origin: 'https://streamy.adityakinjawadekar.com',
                      widget_referrer: 'https://streamy.adityakinjawadekar.com'
                    },
                    events: {
                      onReady: function() {
                        post({ type: 'ready' });
                      },
                      onStateChange: function(e) {
                        if (!player || typeof player.getCurrentTime !== 'function') return;
                        const s = e.data;
                        const pos = Number(player.getCurrentTime() || 0);
                        const dur = Number(player.getDuration() || 0);
                        lastReportedPos = pos;
                        if (Date.now() < remoteGuardUntil && (s === YT.PlayerState.PLAYING || s === YT.PlayerState.PAUSED || s === YT.PlayerState.BUFFERING)) {
                          return;
                        }
                        post({
                          type: 'state',
                          playing: s === YT.PlayerState.PLAYING,
                          buffering: s === YT.PlayerState.BUFFERING,
                          ended: s === YT.PlayerState.ENDED,
                          position: pos,
                          duration: dur
                        });
                      }
                    }
                  });
                }

                window.__streamyApply = function(playing, positionSec, playbackRate) {
                  if (!player || typeof player.getCurrentTime !== 'function') return;
                  remoteGuardUntil = Date.now() + 900;
                  try {
                    const cur = Number(player.getCurrentTime() || 0);
                    if (Math.abs(cur - positionSec) > 1.25) {
                      player.seekTo(positionSec, true);
                    }
                    if (typeof player.setPlaybackRate === 'function' && Math.abs((player.getPlaybackRate() || 1) - playbackRate) > 0.05) {
                      player.setPlaybackRate(playbackRate);
                    }
                    const st = player.getPlayerState();
                    if (playing && st !== YT.PlayerState.PLAYING && st !== YT.PlayerState.BUFFERING) {
                      player.playVideo();
                    } else if (!playing && st === YT.PlayerState.PLAYING) {
                      player.pauseVideo();
                    }
                  } catch (_) {}
                };

                window.__streamyLoadVideo = function(videoId, startSec, shouldPlay) {
                  if (!player) return;
                  remoteGuardUntil = Date.now() + 1200;
                  try {
                    if (shouldPlay) {
                      player.loadVideoById({ videoId: videoId, startSeconds: startSec });
                    } else {
                      player.cueVideoById({ videoId: videoId, startSeconds: startSec });
                    }
                  } catch (_) {}
                };

                setInterval(function() {
                  if (!player || typeof player.getCurrentTime !== 'function') return;
                  const st = player.getPlayerState();
                  if (st !== YT.PlayerState.PLAYING && st !== YT.PlayerState.PAUSED) return;
                  const pos = Number(player.getCurrentTime() || 0);
                  const dur = Number(player.getDuration() || 0);
                  // Detect manual scrub while paused or playing (>2.2s jump)
                  const jumped = Math.abs(pos - lastReportedPos) > 2.2 && Date.now() >= remoteGuardUntil;
                  lastReportedPos = pos;
                  post({
                    type: jumped ? 'state' : 'time',
                    playing: st === YT.PlayerState.PLAYING,
                    buffering: false,
                    ended: false,
                    position: pos,
                    duration: dur
                  });
                }, 1000);
              </script>
            </body>
            </html>
            """
        }
    }
}

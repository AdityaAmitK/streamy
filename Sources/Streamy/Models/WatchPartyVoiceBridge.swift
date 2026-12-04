import Foundation
import Observation
import WebKit
#if os(macOS)
import AppKit
#else
import AVFoundation
import UIKit
#endif

/// Platform-agnostic WebRTC voice bridge for macOS and iOS.
///
/// Loads `https://streamy.adityakinjawadekar.com/voice-bridge.html` in a 1x1 window-attached `WKWebView` so
/// macOS and iOS join the exact same WebRTC Opus mesh as Streamy Web without shipping a native C++ WebRTC binary.
@MainActor
@Observable
final class WatchPartyVoiceBridge: NSObject {
    static var bridgeURL: URL {
        URL(string: "https://streamy.adityakinjawadekar.com/voice-bridge.html?v=\(Self.protocolVersion)")!
    }
    private static let allowedHost = "streamy.adityakinjawadekar.com"
    private static let allowedPath = "/voice-bridge.html"
    private static let handlerName = "streamyVoice"
    private static let protocolVersion = 1

    private(set) var isReady = false
    private(set) var isJoining = false
    private(set) var isJoined = false
    var wantsVoice: Bool { wantsJoin }
    private(set) var isMuted = false
    private(set) var isDeafened = false
    private(set) var error: String?
    private(set) var speakingPeers: Set<String> = []
    private(set) var peerStates: [String: String] = [:]

    @ObservationIgnored var onSignal: (@MainActor (_ toPeerId: String, _ kind: String, _ payload: String) -> Void)?
    /// Fires when the bridge finishes joining or leaves voice so presence is published only after mic capture succeeds.
    @ObservationIgnored var onJoinedChanged: (@MainActor (_ joined: Bool) -> Void)?

    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var bridgeProtocolVersion: Int?
    @ObservationIgnored private var myPeerId: String?
    @ObservationIgnored private var iceServers: [[String: Any]] = [
        ["urls": "stun:stun.l.google.com:19302"],
        ["urls": "stun:stun1.l.google.com:19302"],
    ]
    @ObservationIgnored private var wantsJoin = false
    @ObservationIgnored private var didDispatchJoin = false
    @ObservationIgnored private var loadTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var messageProxy: MessageProxy?

    private final class MessageProxy: NSObject, WKScriptMessageHandler {
        weak var owner: WatchPartyVoiceBridge?
        init(owner: WatchPartyVoiceBridge) { self.owner = owner }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            let isMain = message.frameInfo.isMainFrame
            let scheme = message.frameInfo.securityOrigin.protocol.lowercased()
            let host = message.frameInfo.securityOrigin.host.lowercased()
            guard isMain && scheme == "https" && host == WatchPartyVoiceBridge.allowedHost else { return }
            let body = message.body
            Task { @MainActor [weak owner] in
                owner?.handleScriptMessage(body)
            }
        }
    }

    func prepare(peerId: String) {
        myPeerId = peerId
        if let view = webView {
            attachToWindowIfNeeded()
            if !isReady {
                didDispatchJoin = false
                startLoadTimeout()
                view.load(URLRequest(url: Self.bridgeURL))
            }
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []

        let proxy = MessageProxy(owner: self)
        messageProxy = proxy
        config.userContentController.add(proxy, name: Self.handlerName)

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        view.isInspectable = true
        view.uiDelegate = self
        view.navigationDelegate = self
        #if os(macOS)
        view.alphaValue = 0.01
        #else
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        #endif
        webView = view
        attachToWindowIfNeeded()
        startLoadTimeout()
        view.load(URLRequest(url: Self.bridgeURL))
    }

    private func startLoadTimeout() {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self, !self.isReady else { return }
            self.isJoining = false
            self.wantsJoin = false
            self.didDispatchJoin = false
            self.error = "Voice bridge timed out. Check your connection and try again."
        }
    }

    func join(peerId: String, iceServers: [[String: Any]]? = nil) {
        error = nil
        myPeerId = peerId
        if let iceServers, !iceServers.isEmpty { self.iceServers = iceServers }
        wantsJoin = true
        isJoining = true
        didDispatchJoin = false
        configureAudioSession(active: true)
        prepare(peerId: peerId)
        if isReady {
            dispatchJoinOnce()
        }
    }

    func leave(notify: Bool = true) {
        let wasJoined = isJoined
        wantsJoin = false
        isJoining = false
        didDispatchJoin = false
        isJoined = false
        isMuted = false
        isDeafened = false
        speakingPeers.removeAll()
        peerStates.removeAll()
        evalCall("leave", arg: nil)
        configureAudioSession(active: false)
        if wasJoined && notify { onJoinedChanged?(false) }
    }

    func teardown() {
        loadTimeoutTask?.cancel(); loadTimeoutTask = nil
        leave(notify: false)
        if let view = webView {
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
            view.stopLoading()
            view.uiDelegate = nil
            view.navigationDelegate = nil
            view.removeFromSuperview()
        }
        webView = nil
        messageProxy = nil
        isReady = false
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        evalCall("setMuted", arg: muted)
    }

    func setDeafened(_ deafened: Bool) {
        isDeafened = deafened
        evalCall("setDeafened", arg: deafened)
    }

    func setPeers(_ peers: [String]) {
        guard isReady && isJoined else { return }
        evalCall("setPeers", arg: peers)
    }

    func handleIncomingSignal(id: String, fromPeerId: String, kind: String, payload: String) async -> Bool {
        guard isReady, isJoined, let webView else { return false }
        let signal = ["id": id, "fromPeerId": fromPeerId, "kind": kind, "payload": payload]
        // Legacy pages through v1 may accept a signal without returning an acknowledgment.
        let allowsLegacyAck = (bridgeProtocolVersion ?? 0) <= 1
        let script = """
            const bridge = window.streamyVoice ?? window.__streamyVoice;
            if (typeof bridge?.handleSignal !== "function") return false;
            const reply = await bridge.handleSignal(signal);
            return reply === undefined && allowsLegacyAck ? true : reply;
            """
        let call: @MainActor (String, [String: Any], WKFrameInfo?, WKContentWorld) async throws -> Any? = webView.callAsyncJavaScript
        let result = try? await call(script, ["signal": signal, "allowsLegacyAck": allowsLegacyAck], nil, .page)
        if let reply = result as? [String: Any] { return reply["ok"] as? Bool == true }
        return result as? Bool == true
    }

    private func dispatchJoinOnce() {
        guard !didDispatchJoin, let peerId = myPeerId else { return }
        didDispatchJoin = true
        evalCall("init", arg: [
            "peerId": peerId,
            "protocolVersion": Self.protocolVersion,
            "iceServers": iceServers,
        ])
        evalCall("setMuted", arg: isMuted)
        evalCall("setDeafened", arg: isDeafened)
        evalCall("join", arg: nil)
    }

    /// Attaches the 1x1 bridge web view to the main app window (never a transient sheet) so WebKit does not throttle capture.
    private func attachToWindowIfNeeded() {
        guard let view = webView else { return }
        #if os(macOS)
        let targetWindow = NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.canBecomeMain && !$0.isSheet && $0.isVisible })
            ?? NSApp.windows.first(where: { $0.canBecomeMain && !$0.isSheet })
        guard let host = targetWindow?.contentView else { return }
        if view.superview !== host {
            view.removeFromSuperview()
            // Keep the 1x1 bridge view inside the window bounds so WebKit does not treat it as occluded and suspend audio.
            view.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            host.addSubview(view)
        }
        #else
        guard view.superview == nil else { return }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        if let host = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first {
            view.frame = CGRect(x: -2, y: -2, width: 1, height: 1)
            host.addSubview(view)
        }
        #endif
    }

    private func evalCall(_ method: String, arg: Any?) {
        guard let webView else { return }
        let argJSON: String
        if let arg {
            if let bool = arg as? Bool {
                argJSON = bool ? "true" : "false"
            } else if let data = try? JSONSerialization.data(withJSONObject: arg, options: .fragmentsAllowed),
                      let str = String(data: data, encoding: .utf8) {
                argJSON = str
            } else {
                return
            }
        } else {
            argJSON = ""
        }
        webView.evaluateJavaScript("(window.streamyVoice ?? window.__streamyVoice)?.\(method)(\(argJSON));", completionHandler: nil)
    }

    private func handleScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "ready":
            bridgeProtocolVersion = dict["protocolVersion"] as? Int
            loadTimeoutTask?.cancel(); loadTimeoutTask = nil
            isReady = true
            if wantsJoin { dispatchJoinOnce() }
        case "signal":
            if wantsJoin, let toPeerId = dict["toPeerId"] as? String,
               let kind = dict["kind"] as? String,
               let payload = dict["payload"] as? String {
                onSignal?(toPeerId, kind, payload)
            }
        case "state":
            guard isReady, wantsJoin else { return }
            if let version = dict["protocolVersion"] as? Int { bridgeProtocolVersion = version }
            let wasJoined = isJoined
            if let joined = dict["joined"] as? Bool {
                isJoined = joined
                if joined { isJoining = false }
            }
            if let muted = dict["muted"] as? Bool { isMuted = muted }
            if let deafened = dict["deafened"] as? Bool { isDeafened = deafened }
            if let err = dict["error"] as? String, !err.isEmpty {
                error = err
                isJoining = false
            } else if let audioErr = dict["audioError"] as? String, !audioErr.isEmpty {
                error = "Voice audio blocked (\(audioErr))."
            } else if dict["error"] is NSNull {
                error = nil
            }
            if let peers = dict["peers"] as? [String: [String: Any]] {
                var nextStates: [String: String] = [:]
                var nextSpeaking: Set<String> = []
                for (pid, info) in peers {
                    if let st = info["state"] as? String { nextStates[pid] = st }
                    if let sp = info["speaking"] as? Bool, sp { nextSpeaking.insert(pid) }
                }
                if let myPeerId, (dict["speaking"] as? Bool ?? speakingPeers.contains(myPeerId)), isJoined {
                    nextSpeaking.insert(myPeerId)
                }
                peerStates = nextStates
                speakingPeers = nextSpeaking
                writeVoiceDiagnostics(peers: peers)
            }
            if !wasJoined && isJoined {
                onJoinedChanged?(true)
            } else if wasJoined && !isJoined {
                onJoinedChanged?(false)
            }
        case "speaking":
            if isJoined, let peerId = dict["peerId"] as? String, let speaking = dict["speaking"] as? Bool {
                if speaking { speakingPeers.insert(peerId) } else { speakingPeers.remove(peerId) }
            }
        default:
            break
        }
    }

    private func writeVoiceDiagnostics(peers: [String: [String: Any]]) {
        #if os(macOS)
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = appSupport.appendingPathComponent("Streamy", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload: [String: Any] = [
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "peerId": myPeerId ?? "",
            "joined": isJoined,
            "joining": isJoining,
            "muted": isMuted,
            "deafened": isDeafened,
            "error": error ?? "",
            "peers": peers,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: dir.appendingPathComponent("voice-diagnostics.json"), options: .atomic)
        }
        #endif
    }

    private func configureAudioSession(active: Bool) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if active {
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? session.setActive(true)
        } else {
            // Switch back to playback without deactivating the session so active video audio is not interrupted.
            try? session.setCategory(.playback, mode: .moviePlayback)
        }
        #endif
    }
}

extension WatchPartyVoiceBridge: WKUIDelegate, WKNavigationDelegate {
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        let wasJoined = isJoined
        isReady = false
        isJoined = false
        isJoining = wantsJoin
        didDispatchJoin = false
        speakingPeers.removeAll()
        peerStates.removeAll()
        if wasJoined { onJoinedChanged?(false) }
        if wantsJoin, let myPeerId { prepare(peerId: myPeerId) }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let isHTTPS = origin.protocol.lowercased() == "https"
        let host = origin.host.lowercased()
        let isMic = (type == .microphone)
        decisionHandler(frame.isMainFrame && isHTTPS && host == Self.allowedHost && isMic ? .grant : .deny)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == Self.allowedHost,
              url.path == Self.allowedPath else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            self.loadTimeoutTask?.cancel(); self.loadTimeoutTask = nil
            self.isJoining = false
            self.wantsJoin = false
            self.didDispatchJoin = false
            self.error = "Voice bridge failed: \(message)"
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            self.loadTimeoutTask?.cancel(); self.loadTimeoutTask = nil
            self.isJoining = false
            self.wantsJoin = false
            self.didDispatchJoin = false
            self.error = "Voice bridge unreachable: \(message)"
        }
    }
}

import Foundation
import Observation
import WebKit
#if os(iOS)
import AVFoundation
#endif

/// Platform-agnostic WebRTC voice bridge for macOS and iOS.
///
/// Loads `https://streamy.adityakinjawadekar.com/voice-bridge.html` in a lightweight `WKWebView` so
/// macOS and iOS join the exact same WebRTC Opus mesh as Streamy Web without shipping a native C++ WebRTC binary.
@MainActor
@Observable
final class WatchPartyVoiceBridge: NSObject {
    static let bridgeURL = URL(string: "https://streamy.adityakinjawadekar.com/voice-bridge.html")!
    private static let allowedHost = "streamy.adityakinjawadekar.com"
    private static let handlerName = "streamyVoice"

    private(set) var isReady = false
    private(set) var isJoined = false
    private(set) var isMuted = false
    private(set) var isDeafened = false
    private(set) var error: String?
    private(set) var speakingPeers: Set<String> = []
    private(set) var peerStates: [String: String] = [:]

    @ObservationIgnored var onSignal: (@MainActor (_ toPeerId: String, _ kind: String, _ payload: String) -> Void)?

    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var myPeerId: String?
    @ObservationIgnored private var pendingPeers: [String] = []
    @ObservationIgnored private var pendingSignals: [[String: Any]] = []
    @ObservationIgnored private var wantsJoin = false
    @ObservationIgnored private var messageProxy: MessageProxy?

    private final class MessageProxy: NSObject, WKScriptMessageHandler {
        weak var owner: WatchPartyVoiceBridge?
        init(owner: WatchPartyVoiceBridge) { self.owner = owner }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            Task { @MainActor [weak owner] in
                owner?.handleScriptMessage(message.body)
            }
        }
    }

    func prepare(peerId: String) {
        myPeerId = peerId
        guard webView == nil else { return }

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
        view.uiDelegate = self
        view.navigationDelegate = self
        webView = view
        view.load(URLRequest(url: Self.bridgeURL))
    }

    func join(peerId: String, peers: [String]) {
        error = nil
        myPeerId = peerId
        pendingPeers = peers
        wantsJoin = true
        configureAudioSession(active: true)
        prepare(peerId: peerId)
        if isReady {
            flushJoin()
        }
    }

    func leave() {
        wantsJoin = false
        isJoined = false
        isMuted = false
        isDeafened = false
        speakingPeers.removeAll()
        peerStates.removeAll()
        pendingPeers = []
        pendingSignals = []
        evalCall("leave", arg: nil)
        configureAudioSession(active: false)
    }

    func teardown() {
        leave()
        if let view = webView {
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
            view.stopLoading()
            view.uiDelegate = nil
            view.navigationDelegate = nil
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
        pendingPeers = peers
        guard isReady && isJoined else { return }
        evalCall("setPeers", arg: peers)
    }

    func handleIncomingSignal(id: String, fromPeerId: String, kind: String, payload: String) {
        let dict: [String: Any] = ["id": id, "fromPeerId": fromPeerId, "kind": kind, "payload": payload]
        guard isReady && isJoined else {
            pendingSignals.append(dict)
            if pendingSignals.count > 100 { pendingSignals.removeFirst(pendingSignals.count - 100) }
            return
        }
        evalCall("handleSignal", arg: dict)
    }

    private func flushJoin() {
        guard let peerId = myPeerId else { return }
        evalCall("init", arg: [
            "peerId": peerId,
            "iceServers": [
                ["urls": "stun:stun.l.google.com:19302"],
                ["urls": "stun:stun1.l.google.com:19302"],
            ],
        ])
        evalCall("join", arg: nil)
        if !pendingPeers.isEmpty {
            evalCall("setPeers", arg: pendingPeers)
        }
        let queued = pendingSignals
        pendingSignals = []
        for signal in queued {
            evalCall("handleSignal", arg: signal)
        }
    }

    private func evalCall(_ method: String, arg: Any?) {
        guard let webView else { return }
        let argJSON: String
        if let arg {
            if let bool = arg as? Bool {
                argJSON = bool ? "true" : "false"
            } else if let data = try? JSONSerialization.data(withJSONObject: arg, options: []),
                      let str = String(data: data, encoding: .utf8) {
                argJSON = str
            } else {
                return
            }
        } else {
            argJSON = ""
        }
        let js = "window.__streamyVoice && window.__streamyVoice.\(method)(\(argJSON));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func handleScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "ready":
            isReady = true
            if wantsJoin { flushJoin() }
        case "signal":
            if let toPeerId = dict["toPeerId"] as? String,
               let kind = dict["kind"] as? String,
               let payload = dict["payload"] as? String {
                onSignal?(toPeerId, kind, payload)
            }
        case "state":
            if let joined = dict["joined"] as? Bool { isJoined = joined }
            if let muted = dict["muted"] as? Bool { isMuted = muted }
            if let deafened = dict["deafened"] as? Bool { isDeafened = deafened }
            if let err = dict["error"] as? String, !err.isEmpty {
                error = err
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
                peerStates = nextStates
                speakingPeers = nextSpeaking
            }
        case "speaking":
            if let peerId = dict["peerId"] as? String, let speaking = dict["speaking"] as? Bool {
                if speaking { speakingPeers.insert(peerId) } else { speakingPeers.remove(peerId) }
            }
        default:
            break
        }
    }

    private func configureAudioSession(active: Bool) {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if active {
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers])
            try? session.setActive(true)
        } else {
            try? session.setCategory(.playback, mode: .moviePlayback)
        }
        #endif
    }
}

extension WatchPartyVoiceBridge: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor @Sendable (WKPermissionDecision) -> Void
    ) {
        let host = origin.host.lowercased()
        let isMic = (type == .microphone)
        decisionHandler(host == Self.allowedHost && isMic ? .grant : .deny)
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in self.error = "Voice bridge failed: \(message)" }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in self.error = "Voice bridge unreachable: \(message)" }
    }
}

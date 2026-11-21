import AVFoundation
import SwiftUI
import UIKit
import WebKit

/// Plays a service's own website inside Streamy, signed in with the person's own account, instead of handing the
/// title to the service's app. Uses the system WebKit, so protected video plays through FairPlay as in Safari.
///
/// Every service shares one persistent website data store: sign in once per service inside Streamy and it stays
/// signed in. Each service can be switched back to its own app in Settings, and the player always offers
/// "Open in <Service> App" for titles that won't play on the web.
@MainActor @Observable
final class InAppPlayer {
    static let shared = InAppPlayer()

    struct Session: Identifiable {
        let id = UUID()
        let url: URL
        let service: StreamingService?
    }

    /// The title playing in Streamy, shown full screen over the app.
    var session: Session?

    private static let disabledKey = "appOnlyServices"

    /// Services the person chose to open in their own app instead.
    private(set) var appOnly: Set<String> = Set((UserDefaults.standard.string(forKey: disabledKey) ?? "").split(separator: ",").map(String.init)) {
        didSet { UserDefaults.standard.set(appOnly.sorted().joined(separator: ","), forKey: Self.disabledKey) }
    }

    func playsInStreamy(_ service: StreamingService) -> Bool { !appOnly.contains(service.rawValue) }

    func setPlaysInStreamy(_ on: Bool, for service: StreamingService) {
        var services = appOnly
        if on { services.remove(service.rawValue) } else { services.insert(service.rawValue) }
        appOnly = services
    }

    /// Opens the link in Streamy when it belongs to a service set to play here; returns false otherwise.
    func open(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        let service = StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
        guard let service, playsInStreamy(service) else { return false }
        // Film and series sound plays with the ring/silent switch on silent, as in the services' own apps.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        session = Session(url: url, service: service)
        return true
    }

    /// Hands the current title to the service's own app.
    func openInServiceApp(_ url: URL) {
        session = nil
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { UIApplication.shared.open(url) }
        }
    }

    /// One store for every service, kept across launches, so sign-ins persist.
    static let dataStore = WKWebsiteDataStore.default()
}

/// The full-screen player: the service's page with a slim bar for closing, reloading and handing off.
struct InAppPlayerScreen: View {
    let session: InAppPlayer.Session
    @State private var model = PlayerPageModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            bar
            ZStack {
                PlayerWebView(url: session.url, model: model)
                if model.isLoading && model.progress < 0.15 {
                    ProgressView().controlSize(.large)
                }
            }
        }
        .background(.black)
        .preferredColorScheme(.dark)
        .statusBarHidden(model.isFullscreen)
    }

    private var bar: some View {
        HStack(spacing: 14) {
            Button { dismiss() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)) }
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)
            Button { model.webView?.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(!model.canGoBack)
                .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 1) {
                Text(session.service?.displayName ?? "Streamy").font(.subheadline.weight(.semibold))
                if !model.title.isEmpty { Text(model.title).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            Button { model.webView?.reload() } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("Reload")
            if let service = session.service {
                Button {
                    InAppPlayer.shared.openInServiceApp(model.webView?.url ?? session.url)
                } label: {
                    Label("Open in \(service.displayName) App", systemImage: "arrow.up.forward.app")
                        .labelStyle(.iconOnly)
                }
                .accessibilityLabel("Open in \(service.displayName) App")
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black)
        .overlay(alignment: .bottom) {
            ProgressView(value: model.progress).progressViewStyle(.linear).tint(.white.opacity(0.6))
                .opacity(model.isLoading ? 1 : 0)
        }
    }
}

@MainActor @Observable
final class PlayerPageModel {
    var title = ""
    var progress = 0.0
    var isLoading = true
    var canGoBack = false
    var isFullscreen = false
    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored var observations: [NSKeyValueObservation] = []
}

private struct PlayerWebView: UIViewRepresentable {
    let url: URL
    let model: PlayerPageModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = InAppPlayer.dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        // The services' desktop sites play in the browser; their phone sites only point to the app.
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.preferences.isElementFullscreenEnabled = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = ServiceWebController.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = true
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.backgroundColor = .black
        webView.isOpaque = false
        model.webView = webView
        model.observations = [
            webView.observe(\.title) { view, _ in MainActor.assumeIsolated { model.title = view.title ?? "" } },
            webView.observe(\.estimatedProgress) { view, _ in MainActor.assumeIsolated { model.progress = view.estimatedProgress } },
            webView.observe(\.isLoading) { view, _ in MainActor.assumeIsolated { model.isLoading = view.isLoading } },
            webView.observe(\.canGoBack) { view, _ in MainActor.assumeIsolated { model.canGoBack = view.canGoBack } },
            webView.observe(\.fullscreenState) { view, _ in MainActor.assumeIsolated { model.isFullscreen = view.fullscreenState != .notInFullscreen } },
        ]
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Stop sound immediately when the player closes.
        webView.pauseAllMediaPlayback()
        webView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        /// Links that would leave the page for an app store or another app stay out of the player; the person can
        /// still choose "Open in … App" from the bar.
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let scheme = navigationAction.request.url?.scheme?.lowercased() else { return .cancel }
            if scheme == "https" || scheme == "http" || scheme == "about" || scheme == "blob" || scheme == "data" { return .allow }
            return .cancel
        }

        /// Pop-ups (sign-in windows, "watch now" links opened in a new tab) load in the same page.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
            return nil
        }
    }
}

import AVFoundation
import AVKit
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

    private static let enabledKey = "inStreamyServices"

    /// Services the person chose to play inside Streamy. Off by default: titles open in each service's own app.
    private(set) var inStreamy: Set<String> = Set((UserDefaults.standard.string(forKey: enabledKey) ?? "").split(separator: ",").map(String.init)) {
        didSet { UserDefaults.standard.set(inStreamy.sorted().joined(separator: ","), forKey: Self.enabledKey) }
    }

    func playsInStreamy(_ service: StreamingService) -> Bool { inStreamy.contains(service.rawValue) }

    func setPlaysInStreamy(_ on: Bool, for service: StreamingService) {
        var services = inStreamy
        if on { services.insert(service.rawValue) } else { services.remove(service.rawValue) }
        inStreamy = services
    }

    /// Opens the link in Streamy when it belongs to a service set to play here; returns false otherwise.
    func open(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        let service = StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
        guard let service, playsInStreamy(service) else { return false }
        // Film and series sound plays with the ring/silent switch on silent, as in the services' own apps.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        session = Session(url: Self.playbackURL(for: url, service: service), service: service)
        return true
    }

    /// Always opens HTTPS Watch Party URLs inside Streamy's in-app player so bidirectional playback sync works on iOS.
    func openForWatchParty(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let service = StreamingService.allCases.first(where: { $0.owns(host: url.host ?? "") }) else { return false }
        let target = Self.playbackURL(for: url, service: service)
        // Preserve .playAndRecord while a Watch Party voice call is live so the mic is never interrupted.
        if !WatchPartyStore.shared.voice.isJoined && !WatchPartyStore.shared.voice.isJoining {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        }
        session = Session(url: target, service: service)
        return true
    }

    /// Starts the title straight away where the service has a playback address for it (Netflix title pages need a
    /// click on Play; /watch/<id> plays).
    static func playbackURL(for url: URL, service: StreamingService) -> URL {
        let parts = url.pathComponents
        if service == .netflix, let index = parts.firstIndex(of: "title"), index + 1 < parts.count, parts[index + 1].allSatisfy(\.isNumber) {
            return URL(string: "https://www.netflix.com/watch/\(parts[index + 1])") ?? url
        }
        return url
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

/// The full-screen player. The service's page shows while the person signs in or picks what to watch; once a
/// full-length video plays, only that video shows, full screen, under Streamy's own controls ("video mode").
/// The service's page keeps decoding it (FairPlay through WebKit), so protected titles play as they do in Safari.
struct InAppPlayerScreen: View {
    let session: InAppPlayer.Session
    @State private var model = PlayerPageModel()
    @State private var hotstarFPS = HotstarFairPlayController()
    @State private var forceWebPlayer = false
    @State private var controlsVisible = true
    @State private var hideControls: Task<Void, Never>?
    @State private var scrubbing: Double?
    @State private var partyHandlerID = "ios-inapp-\(UUID().uuidString)"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var usesNativeYouTube: Bool {
        !forceWebPlayer && session.service == .youtube && YouTubeStreamResolver.videoID(from: session.url) != nil
    }

    var body: some View {
        Group {
            if usesNativeYouTube {
                YouTubeNativePlayerScreen(url: session.url) { forceWebPlayer = true }
            } else {
                webAndFairPlayBody
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            guard !usesNativeYouTube else { return }
            let sessionURL = session.url
            WatchPartyStore.shared.registerPlaybackHandler(id: partyHandlerID) { [model, hotstarFPS] playing, position, rate in
                let activeURL = model.webView?.url ?? sessionURL
                if let nativePlayer = hotstarFPS.nativePlayer {
                    guard WatchPartyStore.shared.matchesPartyMedia(activeURL) else { return false }
                    let currentSec = nativePlayer.currentTime().seconds
                    if !currentSec.isFinite || abs(currentSec - position) > 1.5 {
                        let cm = CMTime(seconds: max(0, position), preferredTimescale: 600)
                        nativePlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    let targetRate = Float(min(4.0, max(0.25, rate > 0 ? rate : 1.0)))
                    if playing { nativePlayer.playImmediately(atRate: targetRate) } else { nativePlayer.pause() }
                    return true
                }
                guard model.hasVideo,
                      WatchPartyStore.shared.matchesPartyMedia(model.webView?.url ?? sessionURL) else { return false }
                if abs(model.position - position) > 1.5 {
                    model.command("position", value: position)
                }
                if rate > 0 {
                    model.setPlaybackRate(rate)
                }
                if playing && !model.playing {
                    model.command("play")
                } else if !playing && model.playing {
                    model.command("pause")
                }
                return true
            }
        }
        .task(id: hotstarFPS.nativePlayer.map(ObjectIdentifier.init)) {
            model.suppressWatchPartyReports = (hotstarFPS.nativePlayer != nil)
            guard !usesNativeYouTube, let nativePlayer = hotstarFPS.nativePlayer else { return }
            let streamURL = model.webView?.url ?? session.url
            while !Task.isCancelled && hotstarFPS.nativePlayer === nativePlayer {
                let pos = nativePlayer.currentTime().seconds
                let dur = nativePlayer.currentItem?.duration.seconds ?? 0
                let safePos = pos.isFinite ? max(0, pos) : 0
                let safeDur = dur.isFinite ? max(0, dur) : 0
                let playing = nativePlayer.timeControlStatus != .paused
                WatchPartyStore.shared.reportLocalPlayback(url: streamURL, playing: playing, position: safePos, duration: safeDur)
                try? await Task.sleep(for: .seconds(1))
            }
            model.suppressWatchPartyReports = (hotstarFPS.nativePlayer != nil)
        }
        .onDisappear {
            if !usesNativeYouTube {
                WatchPartyStore.shared.unregisterPlaybackHandler(id: partyHandlerID)
            }
        }
        .onDisappear { hotstarFPS.stopNative() }
    }

    private var webAndFairPlayBody: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                VStack(spacing: 0) {
                    if !model.videoMode && hotstarFPS.nativePlayer == nil { pageBar }
                    PlayerWebView(
                        url: session.url,
                        model: model,
                        hotstarFPS: session.service != .youtube ? hotstarFPS : nil
                    )
                    .ignoresSafeArea(edges: model.videoMode ? .all : [])
                    .opacity(hotstarFPS.nativePlayer == nil ? 1 : 0)
                }
                if let nativePlayer = hotstarFPS.nativePlayer {
                    NativeAVPlayerView(player: nativePlayer) {
                        hotstarFPS.stopNative()
                        dismiss()
                    }
                    .ignoresSafeArea()
                } else if model.videoMode {
                    // Taps anywhere show or hide the controls; the page underneath never receives them.
                    Color.clear.contentShape(.rect).ignoresSafeArea()
                        .onTapGesture { controlsVisible ? (controlsVisible = false) : revealControls() }
                        .accessibilityHidden(true)
                    if controlsVisible { videoControls.transition(.opacity) }
                    if model.waiting { ProgressView().controlSize(.large).tint(.white) }
                } else if model.isLoading && model.progress < 0.15 {
                    ProgressView().controlSize(.large)
                }
            }
            .onAppear {
                hotstarFPS.serviceHostSuffixes = session.service?.allowedHostSuffixes ?? []
                model.setLandscape(isLandscape)
            }
            .onChange(of: isLandscape) { _, landscape in
                model.setLandscape(landscape)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: controlsVisible)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: model.videoMode)
        .statusBarHidden((model.videoMode && !controlsVisible) || hotstarFPS.nativePlayer != nil)
        .persistentSystemOverlays((model.videoMode && !controlsVisible) || hotstarFPS.nativePlayer != nil ? .hidden : .automatic)
        .onChange(of: model.videoMode) { _, on in if on { revealControls() } }
        .onChange(of: model.playing) { _, playing in if playing { revealControls() } else { hideControls?.cancel(); controlsVisible = true } }
        .onChange(of: hotstarFPS.state) { _, newState in
            if case .playingNative = newState {
                model.webView?.pauseAllMediaPlayback()
            }
        }
    }

    // MARK: Page

    private var pageBar: some View {
        HStack(spacing: 14) {
            Button { dismiss() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)) }
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)
            Button { model.webView?.goBack() } label: { Image(systemName: "chevron.backward") }
                .disabled(!model.canGoBack)
                .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 1) {
                Text(session.service?.displayName ?? "Streamy").font(.subheadline.weight(.semibold))
                Text(hotstarFPS.diagnostic ?? (model.hasVideo ? "Video mode starts when the title plays" : "Sign in or choose what to watch"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button { model.toggleDesktopFit() } label: {
                Image(systemName: model.desktopFit ? "plus.magnifyingglass" : "minus.magnifyingglass")
            }
            .accessibilityLabel(model.desktopFit ? "Zoom In" : "Zoom Out to Fit")
            Button { model.webView?.reload() } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("Reload")
            appButton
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

    @ViewBuilder private var appButton: some View {
        if let service = session.service {
            Button {
                InAppPlayer.shared.openInServiceApp(model.webView?.url ?? session.url)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .accessibilityLabel("Open in \(service.displayName) App")
        }
    }

    // MARK: Video mode

    private var videoControls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)

                if model.canPictureInPicture {
                    Button { model.command("pip") } label: {
                        Image(systemName: "pip.enter")
                            .font(.body)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Picture in Picture")
                }

                AirPlayButton()
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())

                Spacer(minLength: 12)

                if model.hasCaptions {
                    Button {
                        model.command("captions")
                        revealControls()
                    } label: {
                        Image(systemName: model.captionsEnabled ? "captions.bubble.fill" : "captions.bubble")
                            .font(.body)
                            .frame(width: 36, height: 36)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel(model.captionsEnabled ? "Turn Off Subtitles" : "Turn On Subtitles")
                }

                Menu {
                    Menu("Playback Speed") {
                        ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            Button {
                                model.setPlaybackRate(rate)
                                revealControls()
                            } label: {
                                if abs(model.playbackRate - rate) < 0.01 {
                                    Label("\(rate.formatted())×", systemImage: "checkmark")
                                } else {
                                    Text("\(rate.formatted())×")
                                }
                            }
                        }
                    }
                    Button("Show Service Page", systemImage: "rectangle.on.rectangle") { model.setVideoMode(false) }
                    if let service = session.service {
                        Button("Open in \(service.displayName) App", systemImage: "arrow.up.forward.app") {
                            InAppPlayer.shared.openInServiceApp(model.webView?.url ?? session.url)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("More Options")
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 32)
            .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom))

            Spacer()

            HStack(spacing: 56) {
                if !model.isLive {
                    Button { model.command("seek", value: -10); revealControls() } label: { Image(systemName: "gobackward.10") }
                        .accessibilityLabel("Back 10 Seconds")
                }
                Button { model.command("toggle"); revealControls() } label: {
                    Image(systemName: model.playing ? "pause.fill" : "play.fill").font(.system(size: 46))
                        .frame(width: 64, height: 64)
                }
                .accessibilityLabel(model.playing ? "Pause" : "Play")
                if !model.isLive {
                    Button { model.command("seek", value: 10); revealControls() } label: { Image(systemName: "goforward.10") }
                        .accessibilityLabel("Forward 10 Seconds")
                }
            }
            .font(.system(size: 30))

            Spacer()

            timeline
                .padding(.horizontal, 24)
                .padding(.top, 40)
                .padding(.bottom, 16)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    @ViewBuilder private var timeline: some View {
        if model.isLive {
            HStack {
                Label("Live", systemImage: "dot.radiowaves.left.and.right").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Go Live") { model.command("live") }.font(.subheadline.weight(.semibold))
            }
        } else if model.duration > 0 {
            VStack(spacing: 6) {
                Slider(value: Binding(get: { scrubbing ?? model.position }, set: { scrubbing = $0 }),
                       in: 0...max(model.duration, 1)) { editing in
                    if editing { hideControls?.cancel() }
                    else if let target = scrubbing { model.command("position", value: target); scrubbing = nil; revealControls() }
                }
                .tint(.white)
                .accessibilityLabel("Playback Position")
                .accessibilityValue(Self.time(scrubbing ?? model.position))
                HStack {
                    Text(Self.time(scrubbing ?? model.position))
                    Spacer()
                    Text("−" + Self.time(max(0, model.duration - (scrubbing ?? model.position))))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    private func revealControls() {
        controlsVisible = true
        hideControls?.cancel()
        guard model.playing else { return }
        hideControls = Task {
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled, scrubbing == nil else { return }
            controlsVisible = false
        }
    }

    private static func time(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemBlue
        picker.prioritizesVideoDevices = true
        return picker
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// The page and its main video, as reported by `VideoScript` running in every frame.
@MainActor @Observable
final class PlayerPageModel {
    var title = ""
    var progress = 0.0
    var isLoading = true
    var canGoBack = false

    var hasVideo = false
    var playing = false
    var waiting = false
    var position = 0.0
    var duration = 0.0
    var isLive = false
    var canPictureInPicture = false
    var hasCaptions = false
    var captionsEnabled = false
    var playbackRate = 1.0
    /// Only the video shows, under Streamy's controls.
    private(set) var videoMode = false
    /// Zooms a desktop site out to fit an iPhone screen so login modals and sidebars stay reachable.
    private(set) var desktopFit = false
    /// Fill edge-to-edge across the notch only in landscape.
    private var isLandscape = false
    /// The person chose to see the page: don't switch back on by itself for this video.
    @ObservationIgnored private var pageChosenFor: String?
    /// Tracks which video already had default subtitles enabled so user toggles are respected.
    @ObservationIgnored private var captionsAutoEnabledFor: String?
    @ObservationIgnored private var videoKey = ""
    @ObservationIgnored private var frame: WKFrameInfo?
    @ObservationIgnored private var frameArea = 0.0
    @ObservationIgnored weak var webView: WKWebView?
    @ObservationIgnored var observations: [NSKeyValueObservation] = []
    @ObservationIgnored var suppressWatchPartyReports = false

    /// A state report from one frame. The frame with the largest video owns the player.
    func receive(_ state: [String: Any], from frame: WKFrameInfo) {
        let number = { (key: String) -> Double in
            guard let value = state[key] as? Double, value.isFinite else { return 0 }
            return max(0, value)
        }
        let hasVideo = state["hasVideo"] as? Bool ?? false
        let area = number("area")
        let sameFrame = self.frame.map { $0.isMainFrame == frame.isMainFrame && $0.request.url == frame.request.url } ?? true
        guard hasVideo ? (sameFrame || area >= frameArea) : sameFrame else { return }
        self.frame = hasVideo ? frame : nil
        frameArea = hasVideo ? area : 0
        self.hasVideo = hasVideo
        playing = state["playing"] as? Bool ?? false
        waiting = state["waiting"] as? Bool ?? false
        position = number("position")
        duration = number("duration")
        isLive = state["isLive"] as? Bool ?? false
        canPictureInPicture = state["canPictureInPicture"] as? Bool ?? false
        hasCaptions = state["hasCaptions"] as? Bool ?? false
        captionsEnabled = state["captionsEnabled"] as? Bool ?? false
        if let pageTitle = state["pageTitle"] as? String, !pageTitle.isEmpty { title = pageTitle }

        let key = (state["pageURL"] as? String ?? "") + "|" + String(Int(duration))
        if key != videoKey { videoKey = key }
        // The title itself, not a muted preview or a short trailer: playing with sound, long or live.
        let muted = state["muted"] as? Bool ?? false
        let feature = hasVideo && (isLive || duration >= 240) && !muted && number("coverage") > 0.2
        if feature && playing && !videoMode && pageChosenFor != videoKey { setVideoMode(true) }
        if !hasVideo && videoMode { setVideoMode(false) }
        if videoMode && hasCaptions && !captionsEnabled && captionsAutoEnabledFor != videoKey {
            captionsAutoEnabledFor = videoKey
            command("captions")
        }
        if hasVideo && !suppressWatchPartyReports {
            let pageURL = (state["pageURL"] as? String).flatMap(URL.init(string:)) ?? webView?.url
            let isAd = state["isAd"] as? Bool ?? false
            WatchPartyStore.shared.reportLocalPlayback(url: pageURL, playing: playing, position: position, duration: duration, isAd: isAd)
        }
    }

    func setLandscape(_ landscape: Bool) {
        guard landscape != isLandscape else { return }
        isLandscape = landscape
        if videoMode { applyVideoScriptConfig() }
    }

    func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        command("rate", value: rate)
    }

    func setVideoMode(_ on: Bool) {
        guard on != videoMode else { return }
        videoMode = on
        if !on { pageChosenFor = videoKey }
        webView?.scrollView.contentInsetAdjustmentBehavior = on ? .never : .automatic
        applyVideoScriptConfig()
    }

    private func applyVideoScriptConfig() {
        let shouldFill = videoMode && isLandscape
        let config: [String: Any] = ["isolate": videoMode, "isolatePlayer": false, "isolateFill": shouldFill, "fill": shouldFill, "active": true]
        webView?.callAsyncJavaScript("window.__streamyVideo?.configure(config)", arguments: ["config": config],
                                     in: nil, in: .defaultClient, completionHandler: nil)
    }

    func toggleDesktopFit() {
        desktopFit.toggle()
        applyDesktopFit()
    }

    func applyDesktopFit() {
        let content = desktopFit
            ? "width=1024, initial-scale=0.38, minimum-scale=0.25, maximum-scale=3.0, user-scalable=yes"
            : "width=device-width, initial-scale=1.0, minimum-scale=0.25, maximum-scale=3.0, user-scalable=yes"
        let js = """
        (() => {
          let meta = document.querySelector('meta[name="viewport"]');
          if (!meta) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta); }
          meta.setAttribute('content', content);
        })();
        """
        webView?.callAsyncJavaScript(js, arguments: ["content": content], in: nil, in: .page, completionHandler: nil)
    }

    func command(_ action: String, value: Double = 0) {
        webView?.callAsyncJavaScript("return await window.__streamyVideo?.command(action, value)",
                                     arguments: ["action": action, "value": value],
                                     in: frame, in: .defaultClient, completionHandler: nil)
    }
}

private final class VideoMessages: NSObject, WKScriptMessageHandler {
    weak var model: PlayerPageModel?
    init(model: PlayerPageModel) { self.model = model }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], body["kind"] as? String == "state" else { return }
        let frame = message.frameInfo
        MainActor.assumeIsolated { model?.receive(body, from: frame) }
    }
}

private final class HotstarFairPlayMessages: NSObject, WKScriptMessageHandler {
    weak var controller: HotstarFairPlayController?
    init(controller: HotstarFairPlayController) { self.controller = controller }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        MainActor.assumeIsolated { self.controller?.receive(body) }
    }
}

private struct PlayerWebView: UIViewRepresentable {
    let url: URL
    let model: PlayerPageModel
    let hotstarFPS: HotstarFairPlayController?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = InAppPlayer.dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.allowsPictureInPictureMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        // Allow pinch-to-zoom even when desktop sites set user-scalable=no (essential for login/OTP modals on iPhone).
        configuration.ignoresViewportScaleLimits = true
        // The services' desktop sites play in the browser; their phone sites only point to the app.
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.preferences.isElementFullscreenEnabled = true
        // Finds the main video in every frame, reports it, and isolates it for video mode (shared with the Mac).
        let scriptConfig = "window.__streamyVideo?.configure({ fill: false, inlineFill: false, active: true });"
        configuration.userContentController.addUserScript(VideoScript.userScript())
        configuration.userContentController.addUserScript(WKUserScript(source: scriptConfig, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
        configuration.userContentController.add(VideoMessages(model: model), contentWorld: .defaultClient, name: VideoScript.messageName)
        if let hotstarFPS {
            configuration.userContentController.addUserScript(HotstarFairPlayProbe.userScript())
            configuration.userContentController.add(HotstarFairPlayMessages(controller: hotstarFPS), contentWorld: .page, name: HotstarFairPlayProbe.messageName)
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        let adGuardSetup = AdGuardBlocker.shared.attach(to: webView)
        webView.customUserAgent = ServiceWebController.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.isInspectable = true
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.backgroundColor = .black
        webView.isOpaque = false
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        model.webView = webView
        model.observations = [
            webView.observe(\.estimatedProgress) { view, _ in MainActor.assumeIsolated { model.progress = view.estimatedProgress } },
            webView.observe(\.isLoading) { view, _ in MainActor.assumeIsolated { model.isLoading = view.isLoading } },
            webView.observe(\.canGoBack) { view, _ in MainActor.assumeIsolated { model.canGoBack = view.canGoBack } },
        ]
        if let adGuardSetup {
            Task { @MainActor [weak webView] in
                await adGuardSetup.value
                webView?.load(URLRequest(url: url))
            }
        } else {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // Stop sound immediately when the player closes.
        webView.pauseAllMediaPlayback()
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: VideoScript.messageName, contentWorld: .defaultClient)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: HotstarFairPlayProbe.messageName, contentWorld: .page)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        /// Links that would leave the page for an app store or another app stay out of the player; the person can
        /// still choose "Open in … App".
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

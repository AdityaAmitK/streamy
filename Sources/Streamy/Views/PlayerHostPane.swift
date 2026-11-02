import AppKit
import SwiftUI

/// Shown in Streamy's window for a source that plays in the Streamy Player window (Chromium engine).
/// The video itself is never drawn here: macOS cannot embed another process's view, so this pane is the
/// source's status and remote control, and the player window is its screen.
struct PlayerHostPane: View {
    let store: WebViewStore
    let controller: ServiceWebController
    private var host: PlayerHost { PlayerHost.shared }
    private var video: VideoState { controller.video }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                switch host.phase {
                case .busy: busy
                case .failed(let message): failed(message)
                default:
                    if host.isRunning { nowPlaying } else { closed }
                }
                footnote
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(.horizontal, 32).padding(.vertical, 40)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
    }

    // MARK: Sections

    private var header: some View {
        HStack(spacing: 14) {
            ServiceBadge(service: controller.service, size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(controller.service.displayName).font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    if host.phase == .starting || host.phase == .preparingDRM || controller.isLoading && host.isRunning {
                        ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                    }
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
        }
    }

    private var status: String {
        switch host.phase {
        case .starting: return "Opening Streamy Player…"
        case .preparingDRM: return "Preparing protected playback…"
        case .busy: return "Streamy Player is open on its own"
        case .failed: return "Streamy Player could not open"
        case .stopped: return "Streamy Player is closed"
        case .ready:
            if !host.windowVisible { return "The player window is closed" }
            if video.playing { return "Playing in the Streamy Player window" }
            return "In the Streamy Player window"
        }
    }

    private var nowPlaying: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                ContentArtwork(url: video.artwork, service: controller.service)
                    .frame(width: 176, height: 99)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 6) {
                    Text(video.pageTitle.isEmpty ? controller.title : video.pageTitle)
                        .font(.headline).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    if video.hasVideo {
                        if video.isLive { LivePlaybackStatus(video: video) { store.playbackCommand("live") } }
                        else if video.duration > 0 {
                            Text("\(Self.format(video.position)) of \(Self.format(video.duration))")
                                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(controller.currentURL.host ?? "").font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }
            if video.hasVideo { transport }
            HStack(spacing: 10) {
                Button { store.showPlayerWindow() } label: { Label("Show Player Window", systemImage: "macwindow") }
                    .buttonStyle(.borderedProminent)
                Spacer(minLength: 8)
                iconButton("chevron.left", "Back", enabled: controller.canGoBack) { store.goBack() }
                iconButton("chevron.right", "Forward", enabled: controller.canGoForward) { store.goForward() }
                iconButton("arrow.clockwise", "Reload") { store.reload() }
            }
        }
        .padding(18)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.08)) }
    }

    private var transport: some View {
        HStack(spacing: 14) {
            iconButton("gobackward.10", "Back 10 seconds", enabled: !video.isLive || video.canGoLive) { store.playbackCommand("seek", value: -10) }
            Button { store.playbackCommand("toggle") } label: {
                Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.title2)
                    .contentTransition(.symbolEffect(.replace)).frame(width: 32, height: 32)
            }
            .help(video.playing ? "Pause" : "Play").accessibilityLabel(video.playing ? "Pause" : "Play")
            iconButton("goforward.10", "Forward 10 seconds", enabled: !video.isLive || video.canGoLive) { store.playbackCommand("seek", value: 10) }
            iconButton(video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", video.muted ? "Unmute" : "Mute") { store.playbackCommand("mute") }
            Spacer(minLength: 8)
            if video.canPictureInPicture {
                iconButton("pip.enter", "Picture in Picture") { store.playbackCommand("pip") }
            }
            iconButton(video.inFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       video.inFullscreen ? "Exit Full Screen Video" : "Full Screen Video") { store.toggleFullScreen() }
        }
        .buttonStyle(.borderless)
        .font(.body.weight(.medium))
    }

    private var closed: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(controller.service.displayName) opens in its own player window, with the same page you left.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Button { controller.showPlayerWindow() } label: { Label("Open Player", systemImage: "play.rectangle") }
                .buttonStyle(.borderedProminent)
        }
    }

    private var busy: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Another copy of Streamy Player is already open. It uses the same \(controller.service.displayName) sign-in, and only one copy can use it at a time. Quit that copy, then try again.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Try Again") { retry() }.buttonStyle(.borderedProminent)
                Button("Show the Other Copy") { host.showStandalone() }
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Try Again") { retry() }.buttonStyle(.borderedProminent)
                Button("Use the Built-in Player") { PlaybackEngine.set(.webkit, for: controller.service) }
                    .help("Plays \(controller.service.displayName) in Streamy’s window with WebKit. Full screen then stays below the camera housing.")
            }
        }
    }

    private var footnote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(controller.service.displayName) plays in Streamy Player, a Chromium player bundled with Streamy, so full-screen video can cover the whole display, including beside the camera. It keeps its own sign-in, separate from Streamy’s other sources. Zoom to Fill and Full Screen Video Around Notch apply there.")
            if let drm = host.drm {
                Text(drmLine(drm)).help(PlayerHost.hasProductionSignature
                    ? "Widevine runs with a castLabs EVS production VMP signature."
                    : "Widevine runs with castLabs’ development VMP signature. Some license servers refuse it; a production signature needs a castLabs EVS account.")
            }
        }
        .font(.subheadline).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Helpers

    private func drmLine(_ drm: PlayerHost.DRMStatus) -> String {
        if let error = drm.error { return "Widevine unavailable: \(error)" }
        return "Widevine \(drm.version ?? "installed") · \(PlayerHost.hasProductionSignature ? "production" : "development") signature"
    }

    private func retry() {
        host.resetForRetry()
        controller.present(frame: store.mainWindow?.frame)
    }

    private func iconButton(_ symbol: String, _ label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 26).contentShape(Rectangle()) }
            .buttonStyle(.borderless)
            .disabled(!enabled)
            .help(label).accessibilityLabel(label)
    }

    private static func format(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(max(0, seconds.rounded(.down))).formatted(.time(pattern: pattern))
    }
}

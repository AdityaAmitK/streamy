import AppKit
import SwiftUI

/// Bottom transport overlay for the selected source. Primary transport is centered; secondary
/// actions live in the overflow menu. Dark material keeps it legible over any video frame.
struct PlaybackControls: View {
    let store: WebViewStore
    let onToggleSidebar: () -> Void
    let onExitViewing: () -> Void
    var isViewing = true
    var sidebarVisible = false
    var onFocusChanged: (Bool) -> Void = { _ in }
    @FocusState private var focusedControl: String?
    @State private var scrubPosition: Double?
    @State private var scrubbing = false

    private var video: VideoState { store.selectedController.video }
    /// A finite duration means a seekable timeline; live or unreported streams report zero.
    private var hasTimeline: Bool { !video.isLive && video.duration > 0 }

    var body: some View {
        VStack(spacing: 6) {
            if video.isLive {
                LivePlaybackStatus(video: video) { store.playbackCommand("live") }
            } else if hasTimeline { timeline }
            ViewThatFits(in: .horizontal) {
                controls(compact: store.miniPlayer)
                controls(compact: true)
            }
        }
        .padding(.horizontal, 14).padding(.top, hasTimeline ? 10 : 8).padding(.bottom, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.08)) }
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback controls")
        // Holding the slider produces no hover events, so report it to keep the overlay from auto-hiding mid-drag.
        .onChange(of: focusedControl) { _, value in onFocusChanged(value != nil || scrubbing) }
        .onChange(of: scrubbing) { _, value in onFocusChanged(value || focusedControl != nil) }
        .onDisappear { onFocusChanged(false) }
    }

    private var timeline: some View {
        let shown = scrubPosition ?? video.position
        return HStack(spacing: 10) {
            Text(Self.format(shown)).frame(minWidth: 44, alignment: .trailing)
            // Dragging previews locally and seeks once on release; keyboard steps seek immediately.
            Slider(value: Binding(get: { scrubPosition ?? video.position }, set: { value in
                if scrubbing { scrubPosition = value } else { store.playbackCommand("position", value: value) }
            }), in: 0...max(video.duration, 1)) { editing in
                scrubbing = editing
                if !editing, let target = scrubPosition {
                    store.playbackCommand("position", value: target)
                }
                if !editing { scrubPosition = nil }
            }
            .controlSize(.small)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(Self.format(shown)) of \(Self.format(video.duration))")
            .focused($focusedControl, equals: "timeline")
            Text("-" + Self.format(max(0, video.duration - shown))).frame(minWidth: 50, alignment: .leading)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 12) {
                iconButton("sidebar.left", label: sidebarVisible ? "Hide navigation" : "Show navigation", focus: "navigation", action: onToggleSidebar)
                if !compact {
                    Text(store.selectedController.title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                } else if !video.isLive && !hasTimeline && video.position > 0 {
                    Text(video.timeLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 18) {
                iconButton("gobackward.10", label: "Back 10 seconds", focus: "back") { store.playbackCommand("seek", value: -10) }
                Button { store.playbackCommand("toggle") } label: {
                    Image(systemName: video.playing ? "pause.fill" : "play.fill").font(.title2)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                }
                .help(video.playing ? "Pause" : "Play").accessibilityLabel(video.playing ? "Pause" : "Play")
                .focused($focusedControl, equals: "play")
                iconButton("goforward.10", label: "Forward 10 seconds", focus: "forward") { store.playbackCommand("seek", value: 10) }
            }
            .fixedSize()

            HStack(spacing: 10) {
                if !compact && !video.isLive && !hasTimeline && video.position > 0 {
                    Text(video.timeLabel).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                iconButton(video.muted || video.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                           label: video.muted ? "Unmute" : "Mute", focus: "mute") { store.playbackCommand("mute") }
                if !compact {
                    Slider(value: Binding(get: { video.muted ? 0 : video.volume }, set: { store.playbackCommand("volume", value: $0) }), in: 0...1)
                        .controlSize(.small).frame(width: 72)
                        .accessibilityLabel("Volume").focused($focusedControl, equals: "volume")
                }
                optionsMenu
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.primary)
    }

    private var optionsMenu: some View {
        Menu {
            Button(isViewing ? "Exit Viewing Mode" : "Enter Viewing Mode", action: onExitViewing)
            Divider()
            Button(video.captionsEnabled ? "Hide Captions" : "Show Captions") { store.playbackCommand("captions") }.disabled(!video.hasCaptions)
            if video.isLive {
                Button("Go Live") { store.playbackCommand("live") }.disabled(!video.canGoLive)
            }
            Button("Retry Playback") { store.selectedController.retryPlayback() }
            Button("Picture in Picture") { store.playbackCommand("pip") }.disabled(!video.canPictureInPicture)
            Button(store.miniPlayer ? "Exit Mini-player" : "Mini-player") { store.toggleMiniPlayer() }
            Button("Full Screen Video") { store.playbackCommand("fullscreen") }
            Divider()
            Toggle("Zoom to Fill", isOn: Binding(get: { store.selectedController.fillsVideo }, set: { store.setFillsVideo($0) }))
            WatchalongMenu(store: store)
            Button("Playback Quality…") { store.showsDiagnostics = true }
            Button("Open in Safari") { store.openCurrentInSafari() }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help("More playback options").accessibilityLabel("More playback options")
        .focused($focusedControl, equals: "options")
    }

    private func iconButton(_ symbol: String, label: String, focus: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.medium)).frame(width: 26, height: 26)
        }
        .help(label).accessibilityLabel(label)
        .focused($focusedControl, equals: focus)
    }

    private static func format(_ seconds: Double) -> String {
        let pattern: Duration.TimeFormatStyle.Pattern = seconds >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(max(0, seconds.rounded(.down))).formatted(.time(pattern: pattern))
    }
}

struct PlaybackDiagnostics: View {
    let store: WebViewStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let controller = store.selectedController
        let video = controller.video
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Playback Quality").font(.title2.bold()); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            Text(controller.service.displayName).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 36, verticalSpacing: 10) {
                row("Video resolution", video.resolution)
                row("Buffered ahead", video.hasVideo ? String(format: "%.1f seconds", video.buffered) : "Not reported")
                row("Dropped / total frames", video.droppedFrames.map { "\($0) / \(video.totalFrames ?? 0)" } ?? "Not reported")
                row("Buffering events", video.hasVideo ? "\(video.stalls) during this video" : "Not reported")
                row("Playback", video.waiting ? "Waiting for data" : video.playing ? "Playing" : "Paused or unavailable")
                row("Bitrate / HDR / DRM limit", "Not exposed by this player")
            }
            Divider()
            if controller.service.qualityPreference == .best, video.videoHeight > 0, video.videoHeight < 720, video.position > 30 {
                Label("The player is currently reporting a frame smaller than 720p. Check the service’s quality settings or compare in Safari.", systemImage: "info.circle").font(.callout)
            }
            QualitySettings(service: controller.service)
            Text(controller.service.compatibilityGuidance).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Resolution is the video’s intrinsic frame size, not a measure of bitrate or visual sharpness. Ads and previews can also report video data. Embedded or protected players may expose no data.")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Button("Compare in Safari") { store.openCurrentInSafari() }
                if controller.service == .netflix {
                    Link("Netflix UHD requirements", destination: URL(string: "https://help.netflix.com/en/node/55764")!)
                }
            }
        }.padding(24).frame(width: 540)
    }
    private func row(_ name: String, _ value: String) -> some View {
        GridRow { Text(name).foregroundStyle(.secondary); Text(value).textSelection(.enabled) }
    }
}

struct QualitySettings: View {
    let service: StreamingService
    @State private var preference: QualityPreference = .best
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Quality preference", selection: $preference) {
                ForEach(QualityPreference.allCases) { Text($0.title).tag($0) }
            }
            Text(preference.guidance).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Saved as your target. Streamy cannot change this player’s quality automatically.").font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let url = service.qualitySettingsURL { Button("Open Playback Settings") { ExternalLinks.openInSafari(url) } }
        }
        .onAppear { preference = service.qualityPreference }
        .onChange(of: preference) { _, value in UserDefaults.standard.set(value.rawValue, forKey: service.qualityKey) }
    }
}

/// Keeps the same player and window when entering mini-player mode.
struct ViewingWindowMode: NSViewRepresentable {
    let mini: Bool
    func makeNSView(context: Context) -> ModeView { let view = ModeView(); view.mini = mini; return view }
    func updateNSView(_ view: ModeView, context: Context) { view.mini = mini; view.apply() }
    final class ModeView: NSView {
        var mini = false
        private var applied = false
        private var originalFrame: NSRect?
        private var originalMinSize: NSSize?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        func apply() {
            guard let window, mini != applied else { return }
            guard !window.styleMask.contains(.fullScreen) else { return }
            applied = mini
            if mini {
                originalFrame = window.frame; originalMinSize = window.minSize
                window.minSize = NSSize(width: 480, height: 300)
                window.level = .floating
                let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
                window.setFrame(NSRect(x: visible.maxX - 580, y: visible.minY + 24, width: 560, height: 360), display: true)
            } else {
                window.level = .normal
                if let originalMinSize { window.minSize = originalMinSize }
                if let originalFrame { window.setFrame(originalFrame, display: true) }
            }
        }
    }
}

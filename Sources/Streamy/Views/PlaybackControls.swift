import AppKit
import SwiftUI

struct PlaybackControls: View {
    let store: WebViewStore
    let onToggleSidebar: () -> Void
    let onExitViewing: () -> Void
    var isViewing = true
    var sidebarVisible = false
    var onFocusChanged: (Bool) -> Void = { _ in }
    @FocusState private var focusedControl: String?
    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls(compact: store.miniPlayer)
            controls(compact: true)
        }
        .onChange(of: focusedControl) { _, value in onFocusChanged(value != nil) }
        .onDisappear { onFocusChanged(false) }
    }
    private func controls(compact: Bool) -> some View {
        let video = store.selectedController.video
        return HStack(spacing: 14) {
            Button(action: onToggleSidebar) { Image(systemName: "sidebar.left").frame(minWidth: 24, minHeight: 24) }.help(sidebarVisible ? "Hide navigation" : "Show navigation").accessibilityLabel(sidebarVisible ? "Hide navigation" : "Show navigation").focused($focusedControl, equals: "navigation")
            if !compact { Text(store.selectedController.title).lineLimit(1).frame(maxWidth: 220, alignment: .leading) }
            Spacer(minLength: 0)
            Button { store.playbackCommand("seek", value: -10) } label: { Image(systemName: "gobackward.10").frame(minWidth: 24, minHeight: 24) }.help("Back 10 seconds").accessibilityLabel("Back 10 seconds").focused($focusedControl, equals: "back")
            Button { store.playbackCommand("toggle") } label: { Image(systemName: video.playing ? "pause.fill" : "play.fill").frame(minWidth: 24, minHeight: 24) }.help(video.playing ? "Pause" : "Play").accessibilityLabel(video.playing ? "Pause" : "Play").focused($focusedControl, equals: "play")
            Button { store.playbackCommand("seek", value: 10) } label: { Image(systemName: "goforward.10").frame(minWidth: 24, minHeight: 24) }.help("Forward 10 seconds").accessibilityLabel("Forward 10 seconds").focused($focusedControl, equals: "forward")
            Text(video.timeLabel).monospacedDigit().font(.caption)
            Button { store.playbackCommand("mute") } label: { Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(minWidth: 24, minHeight: 24) }.help("Toggle mute").accessibilityLabel("Toggle mute").focused($focusedControl, equals: "mute")
            if !compact { Slider(value: Binding(get: { video.volume }, set: { store.playbackCommand("volume", value: $0) }), in: 0...1)
                .frame(width: 65).accessibilityLabel("Volume").focused($focusedControl, equals: "volume") }
            Menu {
                Button(isViewing ? "Exit viewing mode" : "Enter viewing mode", action: onExitViewing)
                Divider()
                Button("Playback quality…") { store.showsDiagnostics = true }
                Button(video.captionsEnabled ? "Hide captions" : "Show captions") { store.playbackCommand("captions") }.disabled(!video.hasCaptions)
                Divider()
                Button("Picture in Picture") { store.playbackCommand("pip") }.disabled(!video.canPictureInPicture)
                Button(store.miniPlayer ? "Exit Mini-player" : "Mini-player") { store.toggleMiniPlayer() }
                Button("Full Screen") { store.playbackCommand("fullscreen") }
                Button("Open in Safari") { store.openCurrentInSafari() }
            } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 24, minHeight: 24) }.menuStyle(.borderlessButton).fixedSize().help("Viewing options").accessibilityLabel("Viewing options").focused($focusedControl, equals: "options")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback controls")
    }
}

struct PlaybackDiagnostics: View {
    let store: WebViewStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let controller = store.selectedController
        let video = controller.video
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Playback quality").font(.title2.bold()); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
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
            Text(controller.service.compatibilityGuidance).font(.callout)
            Text("Resolution is the video’s intrinsic frame size, not a measure of bitrate or visual sharpness. Ads and previews can also report video data. Embedded or protected players may expose no data.")
                .font(.caption).foregroundStyle(.secondary)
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
            Text("Saved as your target. Streamy cannot change this player’s quality automatically.").font(.caption).foregroundStyle(.secondary)
            if let url = service.qualitySettingsURL { Button("Open playback settings") { ExternalLinks.openInSafari(url) } }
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

import AppKit
import SwiftUI

/// Reuses the source's persistent web view in either the split or a separate window.
struct WatchalongPane<Accessory: View>: View {
    let controller: ServiceWebController
    let onClose: () -> Void
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ServiceBadge(service: controller.service, size: 18)
                Text(controller.service.displayName).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Button { controller.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!controller.canGoBack).help("Back").accessibilityLabel("Back")
                Button { controller.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!controller.canGoForward).help("Forward").accessibilityLabel("Forward")
                Menu {
                    Button(controller.video.playing ? "Pause" : "Play") { controller.command("toggle") }
                    Button(controller.video.muted ? "Unmute" : "Mute") { controller.command("mute") }
                    Button("Reload") { controller.retryPlayback() }
                    Toggle("Zoom to Fill", isOn: Binding(get: { controller.fillsVideo }, set: { controller.setFillsVideo($0) }))
                    Button("Open in Safari") { controller.pauseMedia(); ExternalLinks.openInSafari(controller.currentURL) }
                } label: { Image(systemName: "speaker.wave.2") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Watchalong playback and audio").accessibilityLabel("Watchalong playback and audio")
                accessory
                Button(action: onClose) { Image(systemName: "xmark") }
                    .help("Close watchalong").accessibilityLabel("Close watchalong")
            }
            .buttonStyle(.borderless).padding(.horizontal, 12).frame(height: 40)
            Divider()
            WebViewContainer(webView: controller.webView, allowsWindowTransfer: true)
                .overlay {
                    if controller.playbackIssue != nil || controller.isRecovering {
                        PlaybackRecoveryBanner(controller: controller, onOpenInSafari: { ExternalLinks.openInSafari(controller.recoveryURL) }).padding(12)
                    }
                }
        }
    }
}

struct WatchalongMenu: View {
    let store: WebViewStore
    var body: some View {
        Menu {
            Menu(store.companionService == nil ? "Add Watchalong" : "Change Watchalong Source") {
                // Sources that play in Streamy Player have no page to place beside this one.
                ForEach(store.services.filter { store.canWatchalong($0) }) { service in
                    Button(service.displayName) { store.startWatchalong(service) }
                }
            }
            .disabled(store.showsLibrary)
            if store.companionService != nil {
                Divider()
                if store.companionDetached {
                    Button("Return to Split View") { store.returnWatchalongToSplit() }.disabled(!store.canMoveWatchalong)
                } else {
                    Button("Open in Separate Window") { store.detachWatchalong() }.disabled(!store.canMoveWatchalong)
                }
                Menu("Move Watchalong to Display") {
                    ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { _, screen in
                        Button(screen.localizedName) { store.detachWatchalong(to: screen) }
                    }
                }
                .disabled(!store.canMoveWatchalong)
                Button("Close Watchalong") { store.endWatchalong() }
            }
        } label: {
            Label("Watchalong", systemImage: "rectangle.split.2x1")
        }
        .help("Watch a match and another source together")
    }
}

@MainActor
final class WatchalongWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?
    private let onActivate: () -> Void
    private let onFullscreenTransition: (Bool) -> Void

    init(controller: ServiceWebController, onClose: @escaping () -> Void, onActivate: @escaping () -> Void, onFullscreenTransition: @escaping (Bool) -> Void) {
        self.onFullscreenTransition = onFullscreenTransition
        self.onActivate = onActivate
        self.onClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Watchalong · \(controller.service.displayName)"
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary, .fullScreenDisallowsTiling]
        window.minSize = NSSize(width: 360, height: 300)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: WatchalongPane(controller: controller, onClose: onClose) { EmptyView() })
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func show(on screen: NSScreen?) {
        if let screen, let window {
            let area = screen.visibleFrame
            let size = NSSize(width: min(1100, area.width), height: min(750, area.height))
            window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                                   width: size.width, height: size.height), display: true)
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { onActivate() }

    func windowWillEnterFullScreen(_ notification: Notification) { onFullscreenTransition(true) }
    func windowWillExitFullScreen(_ notification: Notification) { onFullscreenTransition(true) }
    func windowDidEnterFullScreen(_ notification: Notification) { onFullscreenTransition(false) }
    func windowDidExitFullScreen(_ notification: Notification) { onFullscreenTransition(false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { onFullscreenTransition(false) }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { onFullscreenTransition(false) }
    func windowWillClose(_ notification: Notification) { onFullscreenTransition(false); onClose?() }
}

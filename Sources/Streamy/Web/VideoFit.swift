import AppKit
import WebKit

/// The primary video of a service as last reported by `VideoScript`.
struct VideoState: Equatable, Sendable {
    var frameID = ""
    var area = 0.0
    var hasVideo = false
    var videoWidth = 0
    var videoHeight = 0
    var playing = false
    var inFullscreen = false
    var position = 0.0
    var duration = 0.0
    var isLive = false
    var seekableStart: Double?
    var seekableEnd: Double?
    var errorCode: Int?
    var buffered = 0.0
    var droppedFrames: Int?
    var totalFrames: Int?
    var stalls = 0
    var waiting = false
    var ended = false
    var volume = 1.0
    var muted = false
    var pictureInPicture = false
    var canPictureInPicture = false
    var hasCaptions = false
    var captionsEnabled = false
    var pageURL: URL?
    var pageTitle = ""
    var artwork: URL?

    var resolution: String { videoWidth > 0 && videoHeight > 0 ? "\(videoWidth) × \(videoHeight)" : "Not reported" }
    var liveDelay: Double? { isLive ? seekableEnd.map { max(0, $0 - position) } : nil }
    var atLiveEdge: Bool { liveDelay.map { $0 <= 3 } ?? false }
    var canGoLive: Bool { isLive && (seekableEnd ?? 0) > (seekableStart ?? 0) }
    var timeLabel: String {
        if isLive {
            guard let delay = liveDelay else { return "Live" }
            return delay <= 3 ? "Live" : "−\(Int(delay))s from live"
        }
        return Duration.seconds(position).formatted(.time(pattern: .hourMinuteSecond))
    }


    /// Width divided by height of the video's intrinsic frame, or nil before metadata has loaded.
    var aspectRatio: CGFloat? {
        guard videoWidth > 0, videoHeight > 0 else { return nil }
        return CGFloat(videoWidth) / CGFloat(videoHeight)
    }
}

/// A decoded message from the page script.
enum VideoMessage: Sendable {
    case ready
    case state(VideoState)

    init?(body: Any) {
        guard let dictionary = body as? [String: Any], let kind = dictionary["kind"] as? String else { return nil }
        switch kind {
        case "ready":
            self = .ready
        case "state":
            self = .state(VideoState(
                frameID: dictionary["frameID"] as? String ?? "",
                area: Self.seconds(dictionary["area"]),
                hasVideo: dictionary["hasVideo"] as? Bool ?? false,
                videoWidth: dictionary["videoWidth"] as? Int ?? 0,
                videoHeight: dictionary["videoHeight"] as? Int ?? 0,
                playing: dictionary["playing"] as? Bool ?? false,
                inFullscreen: dictionary["inFullscreen"] as? Bool ?? false,
                position: Self.seconds(dictionary["position"]),
                duration: Self.seconds(dictionary["duration"]),
                isLive: dictionary["isLive"] as? Bool ?? false,
                seekableStart: Self.optionalSeconds(dictionary["seekableStart"]),
                seekableEnd: Self.optionalSeconds(dictionary["seekableEnd"]),
                errorCode: dictionary["errorCode"] as? Int,
                buffered: Self.seconds(dictionary["buffered"]),
                droppedFrames: dictionary["droppedFrames"] as? Int,
                totalFrames: dictionary["totalFrames"] as? Int,
                stalls: max(0, dictionary["stalls"] as? Int ?? 0),
                waiting: dictionary["waiting"] as? Bool ?? false,
                ended: dictionary["ended"] as? Bool ?? false,
                volume: min(1, Self.seconds(dictionary["volume"])),
                muted: dictionary["muted"] as? Bool ?? false,
                pictureInPicture: dictionary["pictureInPicture"] as? Bool ?? false,
                canPictureInPicture: dictionary["canPictureInPicture"] as? Bool ?? false,
                hasCaptions: dictionary["hasCaptions"] as? Bool ?? false,
                captionsEnabled: dictionary["captionsEnabled"] as? Bool ?? false,
                pageURL: (dictionary["pageURL"] as? String).flatMap(URL.init(string:)),
                pageTitle: dictionary["pageTitle"] as? String ?? "",
                artwork: (dictionary["artwork"] as? String).flatMap { value in
                    guard let url = URL(string: value), url.scheme == "https" else { return nil }
                    return url
                }
            ))
        default:
            return nil
        }
    }
    private static func optionalSeconds(_ value: Any?) -> Double? {
        guard let number = value as? Double, number.isFinite, number >= 0 else { return nil }
        return number
    }
    private static func seconds(_ value: Any?) -> Double {
        guard let number = value as? Double, number.isFinite else { return 0 }
        return max(0, number)
    }
}

/// Receives script messages without retaining the controller. `WKUserContentController` keeps its handlers alive,
/// so holding the controller strongly here would create a cycle through the web view.
final class VideoMessageProxy: NSObject, WKScriptMessageHandler {
    private weak var target: ServiceWebController?

    init(target: ServiceWebController) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // WebKit delivers script messages on the main thread.
        guard let parsed = VideoMessage(body: message.body) else { return }
        MainActor.assumeIsolated {
            target?.receiveVideo(parsed, frame: message.frameInfo)
        }
    }
}

/// Answers the page-world full-screen shim: "handled" when Streamy presented the video, otherwise "native".
final class FullscreenRouteProxy: NSObject, WKScriptMessageHandlerWithReply {
    private weak var target: ServiceWebController?

    init(target: ServiceWebController) {
        self.target = target
        super.init()
    }

    @MainActor
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        (target?.routePageFullscreen() == true ? "handled" : "native", nil)
    }
}

/// Persisted video preferences. Zoom to Fill is per service; the others apply to every service.
enum VideoPreferences {
    static let autoFitKey = "videoAutoFitWindow"
    static let entireDisplayKey = "videoUsesEntireDisplay"

    static var usesEntireDisplay: Bool {
        get { UserDefaults.standard.object(forKey: entireDisplayKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: entireDisplayKey) }
    }

    static func fillKey(for service: StreamingService) -> String {
        "videoFill.\(service.rawValue)"
    }

    static var autoFitWindow: Bool {
        get { UserDefaults.standard.object(forKey: autoFitKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: autoFitKey) }
    }
}

/// Presentation options are app-wide, so only the focused edge-to-edge player may hide the menu bar.
@MainActor
enum ImmersiveVideoPresentation {
    private static let windows = NSHashTable<NSWindow>.weakObjects()
    private static var observers: [NSObjectProtocol] = []
    private static var savedOptions: NSApplication.PresentationOptions?
    private static let managedOptions: NSApplication.PresentationOptions = [
        .hideMenuBar, .autoHideMenuBar, .hideDock, .autoHideDock, .autoHideToolbar
    ]

    static func setEnabled(_ enabled: Bool, for window: NSWindow) {
        if enabled { windows.add(window) }
        else { windows.remove(window) }
        if observers.isEmpty {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                    Task { @MainActor in update() }
                })
            }
        }
        update()
    }

    private static func update() {
        let immersive = NSApp.isActive && windows.allObjects.contains { $0.isKeyWindow }
        var options = NSApp.presentationOptions
        if immersive {
            if savedOptions == nil { savedOptions = options.intersection(managedOptions) }
            options.subtract(managedOptions)
            // Unlike autoHideMenuBar, edge-hover cannot reveal the menu bar over the video.
            options.formUnion([.hideMenuBar, .hideDock])
        } else if let saved = savedOptions {
            options.subtract(managedOptions)
            options.formUnion(saved)
            if !options.contains(.fullScreen) { options.remove(.autoHideToolbar) }
            savedOptions = nil
        } else { return }
        if NSApp.presentationOptions != options { NSApp.presentationOptions = options }
    }
}

/// Borderless, like IINA's legacy full screen: no AppKit full-screen Space, so the frame is not
/// limited to the display's safe area and can include the pixels beside the camera housing.
final class EdgeToEdgeVideoWindow: NSWindow {
    var onExit: (() -> Void)?
    var onKey: (() -> Void)?

    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        backgroundColor = .black
        isReleasedWhenClosed = false
        animationBehavior = .none
        tabbingMode = .disallowed
        // Appear over the source window even when it is in its own full-screen Space.
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func becomeKey() { super.becomeKey(); onKey?() }

    override func sendEvent(_ event: NSEvent) {
        // Escape (as in WebKit's full screen) and Full Screen Video's ⌥⌘F exit before the page can consume them.
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.type == .keyDown, (event.keyCode == 53 && modifiers.isEmpty) ||
            (event.charactersIgnoringModifiers?.lowercased() == "f" && modifiers == [.command, .option]) {
            onExit?()
            return
        }
        super.sendEvent(event)
    }
}

/// Resizes the window so the web view matches a video's aspect ratio.
enum WindowFitter {
    /// Keeps the web view's current width and adjusts its height. If that height does not fit on screen,
    /// the width is reduced instead. The window's top edge stays put. Returns false when nothing changed.
    @MainActor
    @discardableResult
    static func fit(webView: WKWebView, aspectRatio: CGFloat) -> Bool {
        guard aspectRatio > 0, webView.fullscreenState == .notInFullscreen,
              let window = webView.window,
              !window.styleMask.contains(.fullScreen),
              let contentView = window.contentView,
              let screen = window.screen ?? NSScreen.main else { return false }

        let webSize = webView.frame.size
        guard webSize.width > 0, webSize.height > 0 else { return false }
        let contentSize = contentView.bounds.size
        // Everything in the content view that is not the web view, such as the sidebar.
        let insetWidth = contentSize.width - webSize.width
        let insetHeight = contentSize.height - webSize.height
        // Everything outside the content view, such as the title bar and window border.
        let frame = window.frame
        let frameWidth = frame.width - contentSize.width
        let frameHeight = frame.height - contentSize.height

        let visible = screen.visibleFrame
        let maxWebHeight = visible.height - frameHeight - insetHeight
        var webWidth = webSize.width
        var webHeight = webWidth / aspectRatio
        if webHeight > maxWebHeight {
            webHeight = max(maxWebHeight, 1)
            webWidth = webHeight * aspectRatio
        }

        let newWidth = webWidth + insetWidth + frameWidth
        let newHeight = webHeight + insetHeight + frameHeight
        var newFrame = NSRect(x: frame.minX, y: frame.maxY - newHeight, width: newWidth, height: newHeight)
        if newFrame.maxX > visible.maxX { newFrame.origin.x = visible.maxX - newFrame.width }
        newFrame.origin.x = max(newFrame.origin.x, visible.minX)
        newFrame.origin.y = max(newFrame.origin.y, visible.minY)

        guard abs(newFrame.width - frame.width) > 1 || abs(newFrame.height - frame.height) > 1 else { return false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().setFrame(newFrame, display: true)
        }
        return true
    }
}

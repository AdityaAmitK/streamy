import AppKit
import WebKit

/// The primary video of a service as last reported by `VideoScript`.
struct VideoState: Equatable, Sendable {
    var frameID = ""
    var area = 0.0
    /// The share of its frame's viewport the video covers (0...1).
    var coverage = 0.0
    var hasVideo = false
    var videoWidth = 0
    var videoHeight = 0
    var playing = false
    var inFullscreen = false
    var position = 0.0
    var duration = 0.0
    var isLive = false
    var isAd = false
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
    var playbackRate = 1.0
    var pictureInPicture = false
    var canPictureInPicture = false
    var hasCaptions = false
    var captionsEnabled = false
    var pageURL: URL?
    var pageTitle = ""
    var artwork: URL?
    var intentSerial = 0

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
                coverage: min(1, Self.seconds(dictionary["coverage"])),
                hasVideo: dictionary["hasVideo"] as? Bool ?? false,
                videoWidth: dictionary["videoWidth"] as? Int ?? 0,
                videoHeight: dictionary["videoHeight"] as? Int ?? 0,
                playing: dictionary["playing"] as? Bool ?? false,
                inFullscreen: dictionary["inFullscreen"] as? Bool ?? false,
                position: Self.seconds(dictionary["position"]),
                duration: Self.seconds(dictionary["duration"]),
                isLive: dictionary["isLive"] as? Bool ?? false,
                isAd: dictionary["isAd"] as? Bool ?? false,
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
                playbackRate: max(0.25, min(4.0, (dictionary["playbackRate"] as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1.0)),
                pictureInPicture: dictionary["pictureInPicture"] as? Bool ?? false,
                canPictureInPicture: dictionary["canPictureInPicture"] as? Bool ?? false,
                hasCaptions: dictionary["hasCaptions"] as? Bool ?? false,
                captionsEnabled: dictionary["captionsEnabled"] as? Bool ?? false,
                pageURL: (dictionary["pageURL"] as? String).flatMap(URL.init(string:)),
                pageTitle: dictionary["pageTitle"] as? String ?? "",
                artwork: (dictionary["artwork"] as? String).flatMap { value in
                    guard let url = URL(string: value), url.scheme == "https" else { return nil }
                    return url
                },
                intentSerial: (dictionary["intentSerial"] as? NSNumber)?.intValue ?? 0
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

/// Answers the page-world full-screen shim: "entered" or "exited" when Streamy handled the request, otherwise "native".
final class FullscreenRouteProxy: NSObject, WKScriptMessageHandlerWithReply {
    private weak var target: ServiceWebController?

    init(target: ServiceWebController) {
        self.target = target
        super.init()
    }

    @MainActor
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) async -> (Any?, String?) {
        guard let target else { return ("native", nil) }
        if message.body as? String == "exit" {
            target.exitDisplayFullscreen()
            return ("exited", nil)
        }
        guard target.routePageFullscreen() else { return ("native", nil) }
        return (target.fillsDisplay ? "entered" : "exited", nil)
    }
}

/// Persisted video preferences. Zoom to Fill is per service; the others apply to every service.
enum VideoPreferences {
    static let entireDisplayKey = "videoUsesEntireDisplay"

    static var usesEntireDisplay: Bool {
        get { UserDefaults.standard.object(forKey: entireDisplayKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: entireDisplayKey) }
    }

    static func fillKey(for service: StreamingService) -> String {
        "videoFill.\(service.rawValue)"
    }
}

/// Borderless, like IINA's legacy full screen: no AppKit full-screen Space, so the frame is not
/// limited to the display's safe area and can include the pixels beside the camera housing.
final class EdgeToEdgeVideoWindow: NSWindow {
    /// Above menu titles and status items, so the strip beside the camera housing shows video.
    private static let coverLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    private let displayNumber: NSNumber?
    private var focusObservers: [(NotificationCenter, NSObjectProtocol)] = []
    var onExit: (() -> Void)?
    var onKey: (() -> Void)?

    init(screen: NSScreen) {
        displayNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        backgroundColor = .black
        isReleasedWhenClosed = false
        animationBehavior = .none
        tabbingMode = .disallowed
        // Cover system chrome only inside this display, without app-wide presentation flags.
        level = Self.coverLevel
        // Appear over the source window even when it is in its own full-screen Space.
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        let app = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(app, NSApplication.didBecomeActiveNotification), (app, NSApplication.didResignActiveNotification),
                               (workspace, NSWorkspace.didActivateApplicationNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateLevel() }
            }
            focusObservers.append((center, token))
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override func becomeKey() { super.becomeKey(); onKey?() }

    /// Ends this presentation. (Not `orderOut`, which AppKit also uses when hiding the app.)
    func dismiss() {
        for (center, token) in focusObservers { center.removeObserver(token) }
        focusObservers.removeAll()
        orderOut(nil)
    }

    /// Keep covering the menu bar while another display has focus, but step back to a normal window
    /// when the app the user switched to has a window on this display, so ⌘Tab never lands behind the video.
    private func updateLevel() {
        let cover = NSApp.isActive || !frontmostAppHasWindowOnThisDisplay()
        let target = cover ? Self.coverLevel : .normal
        if level != target { level = target }
    }

    private func frontmostAppHasWindowOnThisDisplay() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let displayNumber else { return false }
        let display = CGDisplayBounds(CGDirectDisplayID(displayNumber.uint32Value))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == app.processIdentifier,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds) else { return false }
            return rect.width > 1 && rect.height > 1 && rect.intersects(display)
        }
    }

    /// Display configuration changes must not move playback onto another display.
    func refitToOriginalDisplay() -> Bool {
        guard let displayNumber, let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber) == displayNumber
        }) else { return false }
        if frame != screen.frame { setFrame(screen.frame, display: true) }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged,
             .rightMouseDragged, .otherMouseDragged, .scrollWheel:
            // Never forward pointer events from outside this display into the web player.
            guard frame.contains(convertPoint(toScreen: event.locationInWindow)) else { return }
        default: break
        }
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

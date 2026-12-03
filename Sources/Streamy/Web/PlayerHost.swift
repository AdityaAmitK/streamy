import AppKit
import Observation

/// Which engine plays a source. WebKit (`ServiceWebController`'s WKWebView) is the default; the
/// bundled Chromium player (Streamy Player, castLabs ECS) is offered only for sources it was
/// accepted for, where WebKit's full screen cannot reach the strip beside the camera housing.
enum PlaybackEngine: String, Sendable {
    case webkit
    case chromium

    /// Sources with runtime evidence on the Chromium engine. Empty while all sources stay on WebKit
    /// (including JioHotstar, so native WebKit context menus, mini-player, and watchalong work).
    static let chromiumSources: [StreamingService] = []
    static let changed = Notification.Name("StreamyPlaybackEngineChanged")

    static func key(for service: StreamingService) -> String { "engine.\(service.rawValue)" }

    static func offersChoice(for service: StreamingService) -> Bool {
        chromiumSources.contains(service) && PlayerHost.isBundled
    }

    /// Chromium for an eligible source unless the user chose WebKit, and only when the player is bundled.
    static func engine(for service: StreamingService) -> PlaybackEngine {
        guard offersChoice(for: service) else { return .webkit }
        return PlaybackEngine(rawValue: UserDefaults.standard.string(forKey: key(for: service)) ?? "") ?? .chromium
    }

    @MainActor static func set(_ engine: PlaybackEngine, for service: StreamingService) {
        guard engine != Self.engine(for: service) else { return }
        UserDefaults.standard.set(engine.rawValue, forKey: key(for: service))
        NotificationCenter.default.post(name: changed, object: service)
        if chromiumSources.allSatisfy({ Self.engine(for: $0) == .webkit }) { PlayerHost.shared.stop() }
    }
}

/// The one owner of the bundled Streamy Player process (`Contents/Helpers/Streamy Player.app`).
///
/// Streamy launches it on demand as a child process and drives it over stdin/stdout with
/// line-delimited JSON (protocol 2, `player-host/src/control.ts`). Only Streamy holds the pipes; the
/// host quits when stdin closes, so it never outlives Streamy. The player shows video in its own
/// native window, because one process cannot embed another's view. Its Chromium profile
/// (`~/Library/Application Support/Streamy Player`) is separate from WebKit's: no cookies or tokens
/// are copied in either direction.
@MainActor @Observable
final class PlayerHost {
    static let shared = PlayerHost()
    static let protocolVersion = 2
    static let bundleIdentifier = "com.aditya.streamy.player"

    enum Phase: Equatable {
        case stopped
        case starting
        case preparingDRM
        case ready
        /// A standalone Streamy Player holds the shared profile; Chromium cannot open it twice.
        case busy
        case failed(String)
    }

    struct DRMStatus: Equatable, Sendable {
        var version: String?
        var status: String?
        var error: String?
    }

    private(set) var phase: Phase = .stopped
    private(set) var drm: DRMStatus?
    private(set) var engineVersion: String?
    private(set) var windowVisible = false

    nonisolated static var executableURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Streamy Player.app/Contents/MacOS/Electron")
    }
    nonisolated static var isBundled: Bool { FileManager.default.isExecutableFile(atPath: executableURL.path) }

    /// True when the bundled player carries a castLabs EVS production VMP signature (from its build-info.json).
    static let hasProductionSignature: Bool = {
        let file = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Streamy Player.app/Contents/Resources/app/build-info.json")
        guard let data = try? Data(contentsOf: file),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vmp = info["vmp"] as? String else { return false }
        return vmp.hasPrefix("castLabs EVS production")
    }()

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var input: FileHandle?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var helloReceived = false
    @ObservationIgnored private var exitIsExpected = false
    /// Lines written before `hello` (the host may still be starting or lose the profile lock).
    @ObservationIgnored private var queued: [Data] = []
    @ObservationIgnored private var helloTimeout: Task<Void, Never>?
    /// A launch requested this turn; `open` before it starts replaces the first page instead of loading twice.
    @ObservationIgnored private var pendingLaunch: (source: StreamingService, url: URL, frame: NSRect?)?
    /// Events for a source go to the controller that last presented or opened it (one Streamy window).
    @ObservationIgnored private var owners: [StreamingService: WeakController] = [:]
    /// The player's own last report per source, independent of which window's controller receives it.
    @ObservationIgnored private var playback: [StreamingService: (playing: Bool, pictureInPicture: Bool)] = [:]
    @ObservationIgnored private let writer = DispatchQueue(label: "com.aditya.streamy.player-host.writer")
    @ObservationIgnored private var terminateObserver: NSObjectProtocol?
    /// A launch the user asked to see: activate the player once its window first appears.
    @ObservationIgnored private var activateWhenShown = false

    private struct WeakController { weak var value: ServiceWebController? }

    private init() {
        // A write to a host that just exited must fail with EPIPE, not terminate Streamy.
        signal(SIGPIPE, SIG_IGN)
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PlayerHost.shared.stop() }
        }
    }

    var isRunning: Bool { process != nil }

    // MARK: Requests from controllers

    /// Shows `controller`'s source in the player window, launching the player if needed.
    func present(_ controller: ServiceWebController, initialURL: URL, frame: NSRect?) {
        claim(controller)
        if process == nil {
            activateWhenShown = true
            launch(source: controller.service, url: initialURL, frame: frame)
        } else {
            send(["type": "select", "source": controller.service.rawValue])
            send(["type": "show"])
        }
        bringToFront()
    }

    func open(_ controller: ServiceWebController, url: URL) {
        claim(controller)
        if pendingLaunch?.source == controller.service {
            pendingLaunch?.url = url
            return
        }
        if process == nil { launch(source: controller.service, url: url, frame: nil); return }
        send(["type": "open", "source": controller.service.rawValue, "url": url.absoluteString])
    }

    /// Commands for a player that is not running are dropped: there is nothing to pause or seek.
    /// They do not move event delivery to another window; only presenting or opening a page does.
    func command(_ controller: ServiceWebController, action: String, value: Double) {
        guard isRunning else { return }
        if owners[controller.service]?.value == nil { claim(controller) }
        if action == "fullscreen" { bringToFront() }
        send(["type": "command", "source": controller.service.rawValue, "action": action, "value": value.isFinite ? value : 0])
    }

    /// Pauses a source the player reports as playing (competing playback, Safari, closing a window).
    func pause(_ service: StreamingService, keepingPictureInPicture: Bool) {
        guard isRunning, let state = playback[service], state.playing,
              !(keepingPictureInPicture && state.pictureInPicture) else { return }
        send(["type": "command", "source": service.rawValue, "action": "pause", "value": 0])
    }

    func navigate(_ controller: ServiceWebController, action: String) {
        guard isRunning else { return }
        if owners[controller.service]?.value == nil { claim(controller) }
        send(["type": "navigate", "source": controller.service.rawValue, "action": action])
    }

    func setFill(_ enabled: Bool, for service: StreamingService) {
        guard isRunning else { return }
        send(["type": "setFill", "source": service.rawValue, "enabled": enabled])
    }

    func setUsesEntireDisplay(_ enabled: Bool) {
        guard isRunning else { return }
        send(["type": "setUsesEntireDisplay", "enabled": enabled])
    }

    func showWindow() {
        guard isRunning else { return }
        send(["type": "show"])
        bringToFront()
    }

    func hideWindow() {
        guard isRunning else { return }
        send(["type": "hide"])
    }

    /// A controller that no longer plays its source here (engine changed, or its window closed).
    func release(_ controller: ServiceWebController) {
        guard owners[controller.service]?.value === controller else { return }
        owners[controller.service] = nil
    }

    /// Activates the standalone Streamy Player that holds the profile, so the user can quit it.
    func showStandalone() {
        standaloneApplication()?.activate(from: .current, options: [])
    }

    /// Clears a busy or failed state so the next request launches again.
    func resetForRetry() {
        guard process == nil, phase != .stopped else { return }
        phase = .stopped
    }

    /// Asks the player to quit and closes its input; it also exits on its own when the input closes
    /// (which the system does for Streamy's open descriptors if Streamy itself exits first).
    func stop() {
        pendingLaunch = nil
        activateWhenShown = false
        guard let input else { return }
        exitIsExpected = true
        let line = Self.encode(["type": "quit"])
        writer.async {
            if let line { try? input.write(contentsOf: line) }
            try? input.close()
        }
        self.input = nil
    }

    // MARK: Process

    private func claim(_ controller: ServiceWebController) {
        owners[controller.service] = WeakController(value: controller)
    }

    private func standaloneApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .first { $0.processIdentifier != process?.processIdentifier && !$0.isTerminated }
    }

    private func launch(source: StreamingService, url: URL, frame: NSRect?) {
        guard pendingLaunch == nil else { pendingLaunch = (source, url, frame ?? pendingLaunch?.frame); return }
        guard Self.isBundled else {
            phase = .failed("Streamy Player is missing from this copy of Streamy. Rebuild the app with scripts/build-app.sh.")
            return
        }
        if standaloneApplication() != nil { phase = .busy; return }
        pendingLaunch = (source, url, frame)
        phase = .starting
        // Start at the end of this turn, so an `open` issued right after selecting the source becomes the first page.
        Task { @MainActor [weak self] in self?.startPendingLaunch() }
    }

    private func startPendingLaunch() {
        guard let request = pendingLaunch else { return }
        pendingLaunch = nil
        generation += 1
        let generation = generation
        helloReceived = false
        exitIsExpected = false
        queued = []
        drm = nil
        windowVisible = false

        let process = Process()
        process.executableURL = Self.executableURL
        var arguments = ["--streamy-control=stdio",
                         "--streamy-sources=" + PlaybackEngine.chromiumSources.filter { PlaybackEngine.engine(for: $0) == .chromium }.map(\.rawValue).joined(separator: ","),
                         "--source=" + request.source.rawValue]
        if request.source.owns(host: request.url.host ?? ""), request.url.scheme == "https" { arguments.append("--url=" + request.url.absoluteString) }
        if let frame = request.frame, let bounds = Self.electronBounds(for: frame) { arguments.append("--bounds=" + bounds) }
        process.arguments = arguments
        // Streamy's own launch environment is not the player's: never let it run as plain Node or inherit app identity.
        process.environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("ELECTRON_") && key != "NODE_OPTIONS" && key != "__CFBundleIdentifier"
        }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Self.logHandle()

        let reader = LineReader { line in
            guard let event = HostEvent(line: line) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { PlayerHost.shared.handle(event, generation: generation) } }
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; return }
            reader.consume(chunk)
        }
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            let reason = finished.terminationReason
            DispatchQueue.main.async { MainActor.assumeIsolated { PlayerHost.shared.exited(status: status, reason: reason, generation: generation) } }
        }
        do {
            try process.run()
        } catch {
            phase = .failed("Streamy Player could not start: \(error.localizedDescription)")
            return
        }
        self.process = process
        input = stdin.fileHandleForWriting
        helloTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, self.generation == generation, !self.helloReceived, let process = self.process else { return }
            self.phase = .failed("Streamy Player did not respond. Try again.")
            process.terminate()
        }
    }

    private func send(_ object: [String: Any]) {
        guard let line = Self.encode(object) else { return }
        guard helloReceived else { queued.append(line); return }
        guard let input else { return }
        // Off the main thread: a host that stops reading must never block the interface.
        writer.async { try? input.write(contentsOf: line) }
    }

    private func handle(_ event: HostEvent, generation: Int) {
        guard generation == self.generation else { return }
        switch event {
        case .hello(let version, let electron, let chrome):
            helloTimeout?.cancel()
            guard version == Self.protocolVersion else {
                phase = .failed("The bundled Streamy Player speaks protocol \(version); this Streamy needs \(Self.protocolVersion). Rebuild the app.")
                stop()
                return
            }
            helloReceived = true
            engineVersion = "Electron \(electron) (castLabs ECS), Chromium \(chrome)"
            phase = .preparingDRM
            // Streamy's preferences are authoritative and are applied before any queued page command.
            let preferences = [Self.encode(["type": "setUsesEntireDisplay", "enabled": VideoPreferences.usesEntireDisplay])] +
                PlaybackEngine.chromiumSources.map { service in
                    Self.encode(["type": "setFill", "source": service.rawValue,
                                 "enabled": UserDefaults.standard.object(forKey: VideoPreferences.fillKey(for: service)) as? Bool ?? true])
                }
            let lines = preferences.compactMap { $0 } + queued
            queued = []
            if let input { writer.async { for line in lines { try? input.write(contentsOf: line) } } }
        case .busy:
            exitIsExpected = true
            phase = .busy
        case .quitting:
            exitIsExpected = true
        case .drm(let status):
            drm = status
            if phase == .preparingDRM || phase == .starting { phase = .ready }
        case .window(let visible):
            windowVisible = visible
            if visible, activateWhenShown { activateWhenShown = false; bringToFront() }
        case .preference(let source, let fill, let entireDisplay):
            if let entireDisplay, entireDisplay != VideoPreferences.usesEntireDisplay {
                VideoPreferences.usesEntireDisplay = entireDisplay
            }
            if let source, let fill, let service = StreamingService(rawValue: source) {
                owners[service]?.value?.hostPreferredFill(fill)
                if owners[service]?.value == nil { UserDefaults.standard.set(fill, forKey: VideoPreferences.fillKey(for: service)) }
            }
        case .page(let source, let url, let title, let canGoBack, let canGoForward, let loading):
            owner(source)?.hostPage(url: url, title: title, canGoBack: canGoBack, canGoForward: canGoForward, loading: loading)
        case .video(let source, let state):
            if let service = StreamingService(rawValue: source) { playback[service] = (state.playing, state.pictureInPicture) }
            owner(source)?.hostVideo(state)
        case .presentation(let source, let mode):
            // One page presents at a time: every other source is inline.
            for (service, entry) in owners { entry.value?.hostPresentation(service.rawValue == source ? mode : "inline") }
        case .message(let source, let text):
            owner(source)?.showMessage(text)
        case .issue(let source, let text):
            owner(source)?.hostIssue(text)
        case .route(let source, let url):
            owner(source)?.hostRoute(url)
        case .error(let text):
            NSLog("Streamy Player protocol error: %@", text)
        }
    }

    private func owner(_ source: String) -> ServiceWebController? {
        StreamingService(rawValue: source).flatMap { owners[$0]?.value }
    }

    private func exited(status: Int32, reason: Process.TerminationReason, generation: Int) {
        guard generation == self.generation else { return }
        helloTimeout?.cancel()
        process = nil
        input = nil
        queued = []
        playback = [:]
        windowVisible = false
        // Stdout and termination arrive on different queues, so the `quitting` line may come after this (or be
        // lost if Electron exits before flushing). A clean exit is deliberate: crashes end in a signal or a failure status.
        let expected = exitIsExpected || (reason == .exit && status == 0)
        let started = helloReceived
        exitIsExpected = false
        helloReceived = false
        activateWhenShown = false
        var issue: String?
        switch phase {
        case .busy, .failed:
            break // Already explained (profile held elsewhere, protocol mismatch, or no response).
        default:
            if !started, status == 0, reason == .exit, standaloneApplication() != nil {
                // The profile lock was taken between our check and the player's start (its `busy` line may still follow).
                phase = .busy
            } else if expected {
                phase = .stopped
            } else {
                // A crash after it was working: the source's recovery banner offers Retry, which relaunches.
                let detail = reason == .uncaughtSignal ? "signal \(status)" : "status \(status)"
                NSLog("Streamy Player exited unexpectedly (%@)", detail)
                phase = started ? .stopped : .failed("Streamy Player stopped while starting (\(detail)). See ~/Library/Logs/Streamy/Streamy Player.log.")
                if started { issue = "Streamy Player stopped unexpectedly. Retry to reopen this title and restore its saved position." }
            }
        }
        // Pages, video, and presentation all ended with the process; no source may keep showing them.
        for entry in owners.values { entry.value?.hostStopped(issue: issue) }
    }

    private func bringToFront() {
        // Cooperative activation (macOS 14+): Streamy is active, so it may hand activation to its player.
        guard let pid = process?.processIdentifier, let app = NSRunningApplication(processIdentifier: pid) else { return }
        NSApp.yieldActivation(to: app)
        app.activate(from: .current, options: [])
    }

    // MARK: Helpers

    private nonisolated static func encode(_ object: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        data.append(0x0A)
        return data
    }

    /// NSWindow frames are bottom-left based on the primary display; Electron's are top-left based.
    private static func electronBounds(for frame: NSRect) -> String? {
        guard let primary = NSScreen.screens.first, frame.width >= 480, frame.height >= 300 else { return nil }
        let y = primary.frame.maxY - frame.maxY
        return [frame.minX, y, frame.width, frame.height].map { String(Int($0.rounded())) }.joined(separator: ",")
    }

    /// The player's stderr (Chromium and host logs) goes to ~/Library/Logs/Streamy/Streamy Player.log, replaced per launch.
    private static func logHandle() -> FileHandle {
        let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Streamy", isDirectory: true)
        let file = folder.appendingPathComponent("Streamy Player.log")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: file) else { return FileHandle.nullDevice }
        return handle
    }
}

/// Splits the player's stdout into lines. Pipe reads can end mid-line, so a partial line waits for the rest.
/// Only the stdout handle's serial readability queue calls `consume`.
private final class LineReader: @unchecked Sendable {
    private static let limit = 4 << 20
    private var buffer = Data()
    private let onLine: @Sendable (Data) -> Void

    init(onLine: @escaping @Sendable (Data) -> Void) { self.onLine = onLine }

    func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer = Data(buffer[buffer.index(after: newline)...])
            if !line.isEmpty, line.count <= Self.limit { onLine(Data(line)) }
        }
        // A line that never ends is not protocol; drop it rather than grow without bound.
        if buffer.count > Self.limit { buffer.removeAll() }
    }
}

/// One decoded protocol-2 event. Decoding happens off the main thread; values are plain and Sendable.
private enum HostEvent: Sendable {
    case hello(version: Int, electron: String, chrome: String)
    case busy
    case quitting
    case drm(PlayerHost.DRMStatus)
    case page(source: String, url: URL, title: String, canGoBack: Bool, canGoForward: Bool, loading: Bool)
    case video(source: String, state: VideoState)
    case presentation(source: String?, mode: String)
    case window(visible: Bool)
    case preference(source: String?, fill: Bool?, usesEntireDisplay: Bool?)
    case message(source: String, text: String)
    case issue(source: String, text: String)
    case route(source: String, url: URL)
    case error(String)

    init?(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        let source = object["source"] as? String
        switch type {
        case "hello":
            guard let version = object["protocol"] as? Int else { return nil }
            self = .hello(version: version, electron: object["electron"] as? String ?? "?", chrome: object["chrome"] as? String ?? "?")
        case "busy": self = .busy
        case "quitting": self = .quitting
        case "drm":
            let widevine = object["widevine"] as? [String: Any]
            self = .drm(PlayerHost.DRMStatus(version: widevine?["version"] as? String, status: widevine?["status"] as? String,
                                             error: object["error"] as? String))
        case "page":
            guard let source, let url = (object["url"] as? String).flatMap(URL.init(string:)) else { return nil }
            self = .page(source: source, url: url, title: object["title"] as? String ?? "",
                         canGoBack: object["canGoBack"] as? Bool ?? false, canGoForward: object["canGoForward"] as? Bool ?? false,
                         loading: object["loading"] as? Bool ?? false)
        case "video":
            guard let source, let body = object["state"], case .state(let state)? = VideoMessage(body: body) else { return nil }
            self = .video(source: source, state: state)
        case "presentation":
            self = .presentation(source: source, mode: object["mode"] as? String ?? "inline")
        case "window":
            self = .window(visible: object["visible"] as? Bool ?? false)
        case "preference":
            self = .preference(source: source, fill: object["fill"] as? Bool, usesEntireDisplay: object["usesEntireDisplay"] as? Bool)
        case "message":
            guard let source, let text = object["text"] as? String else { return nil }
            self = .message(source: source, text: text)
        case "issue":
            guard let source, let text = object["text"] as? String else { return nil }
            self = .issue(source: source, text: text)
        case "route":
            guard let source, let url = (object["url"] as? String).flatMap(URL.init(string:)) else { return nil }
            self = .route(source: source, url: url)
        case "error":
            self = .error(object["text"] as? String ?? "unknown")
        default:
            return nil
        }
    }
}

// streamy-display-cover: tells the player host whether its full-display video window may stay above
// the menu bar on one display. Ports `EdgeToEdgeVideoWindow.updateLevel` from the Swift app
// (Sources/Streamy/Web/VideoFit.swift): keep covering while the host is frontmost, or while the
// frontmost app has no window on this display; step back to a normal level otherwise, so ⌘Tab never
// lands behind the video. Electron exposes neither the frontmost app nor the window list.
//
// Usage: streamy-display-cover <CGDirectDisplayID> <host pid>
// Writes "cover" or "normal" lines to stdout when the answer changes. Exits when stdin closes.
import AppKit

@MainActor enum Probe {
    static var display: CGDirectDisplayID = 0
    static var hostPID: pid_t = 0
    static var lastAnswer: String?

    static func evaluate() {
        let answer: String
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != hostPID {
            answer = hasWindowOnDisplay(app) ? "normal" : "cover"
        } else {
            answer = "cover"
        }
        guard answer != lastAnswer else { return }
        lastAnswer = answer
        print(answer)
    }

    private static func hasWindowOnDisplay(_ app: NSRunningApplication) -> Bool {
        let bounds = CGDisplayBounds(display)
        // Owner PID, layer, and bounds are readable without Screen Recording permission.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { info in
            guard (info[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == app.processIdentifier,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let frame = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: frame) else { return false }
            return rect.width > 1 && rect.height > 1 && rect.intersects(bounds)
        }
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 3, let display = UInt32(arguments[1]), let hostPID = pid_t(arguments[2]) else {
    FileHandle.standardError.write(Data("usage: streamy-display-cover <display id> <host pid>\n".utf8))
    exit(64)
}
Probe.display = display
Probe.hostPID = hostPID
setvbuf(stdout, nil, _IOLBF, 0)

let observer = NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
) { _ in
    MainActor.assumeIsolated { Probe.evaluate() }
    // An app can activate first and bring its window onto this display a moment later.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { Probe.evaluate() } }
}

// The host owns this process; when its end of stdin closes, stop.
Thread.detachNewThread {
    while !FileHandle.standardInput.availableData.isEmpty {}
    exit(0)
}

Probe.evaluate()
withExtendedLifetime(observer) { RunLoop.main.run() }

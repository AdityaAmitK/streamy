import AppKit
import ObjectiveC

/// AppKit keeps titled windows below the menu bar, which leaves the strip beside the camera uncovered.
/// SwiftUI owns the main window's class, so the override is added there and applies only to windows that opt in.
@MainActor
extension NSWindow {
    private static var unconstrainedKey: UInt8 = 0
    private static var unconstrainableClasses: Set<ObjectIdentifier> = []

    var ignoresScreenConstraint: Bool {
        get { objc_getAssociatedObject(self, &Self.unconstrainedKey) as? Bool == true }
        set {
            if newValue { Self.allowUnconstrainedFrames(in: type(of: self)) }
            objc_setAssociatedObject(self, &Self.unconstrainedKey, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    private static func allowUnconstrainedFrames(in windowClass: NSWindow.Type) {
        guard unconstrainableClasses.insert(ObjectIdentifier(windowClass)).inserted else { return }
        let selector = #selector(NSWindow.constrainFrameRect(_:to:))
        guard let method = class_getInstanceMethod(windowClass, selector) else { return }
        typealias Constrain = @convention(c) (NSWindow, Selector, NSRect, NSScreen?) -> NSRect
        let original = unsafeBitCast(method_getImplementation(method), to: Constrain.self)
        let replacement: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { window, frame, screen in
            MainActor.assumeIsolated { window.ignoresScreenConstraint } ? frame : original(window, selector, frame, screen)
        }
        class_replaceMethod(windowClass, selector, imp_implementationWithBlock(replacement), method_getTypeEncoding(method))
    }
}

import Combine
import ConvexMobile
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// A device signed in to the person's Streamy account: a target for "Play On".
struct StreamyDevice: Decodable, Identifiable, Hashable, Sendable {
    let deviceId: String
    let name: String
    let model: String
    let platform: String
    let lastSeen: Double
    var id: String { deviceId }

    /// The SF Symbol for the kind of device.
    var symbol: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "ipados": "ipad"
        case "ios": "iphone"
        case "android": "smartphone"
        default: "display"
        }
    }
}

/// The account's devices, kept live from Convex, and this device's own entry (registered on each sign-in and launch,
/// with its push token so a closed app can be woken).
@MainActor @Observable
final class DeviceDirectory {
    static let shared = DeviceDirectory()
    /// Every signed-in device, including this one, most recently seen first.
    private(set) var devices: [StreamyDevice] = []
    /// The other devices, the ones a title can be sent to.
    var others: [StreamyDevice] { devices.filter { $0.deviceId != Self.thisDeviceID } }

    @ObservationIgnored private var subscription: AnyCancellable?
    @ObservationIgnored private var pushToken: String?

    /// Stable for this installation; a reinstall shows up as a new device.
    static let thisDeviceID: String = {
        let key = "streamyDeviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    private init() {
        AccountSync.shared.whenConnected { [weak self] in self?.connected() }
    }

    /// The APNs token from the app delegate; re-registers so pushes can reach this device.
    func setPushToken(_ token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        guard hex != pushToken else { return }
        pushToken = hex
        if AccountSync.shared.isRunning { Task { await register() } }
    }

    private func connected() {
        Task { await register() }
        watchDevices()
    }

    /// Keeps the device list live. A failed subscription ends for good, so it is started again after a pause while the
    /// account is still connected; otherwise "Play On" would lose its targets until the next launch.
    private func watchDevices() {
        guard let client = AccountSync.shared.client else { return }
        subscription = client.subscribe(to: "devices:list", yielding: [StreamyDevice].self)
            .receive(on: DispatchQueue.main)
            .sink(receiveCompletion: { [weak self] _ in
                MainActor.assumeIsolated {
                    AccountSync.shared.retrySoon { self?.watchDevices() }
                }
            }, receiveValue: { [weak self] list in MainActor.assumeIsolated { self?.devices = list } })
    }

    func register() async {
        guard let client = AccountSync.shared.client else { return }
        var device: [String: ConvexEncodable?] = ["deviceId": Self.thisDeviceID, "name": Self.name, "model": Self.model, "platform": Self.platform]
        if let pushToken, let topic = Bundle.main.bundleIdentifier {
            device["pushToken"] = pushToken
            device["pushService"] = "apns"
            device["pushTopic"] = topic
            device["pushEnvironment"] = Self.pushEnvironment
        }
        do { try await client.mutation("devices:register", with: device) }
        catch { AccountSync.log.error("Device registration failed: \(error.localizedDescription, privacy: .public)") }
    }

    /// Takes this device off the account (signing out), so others stop offering it.
    func unregister() async {
        subscription = nil
        devices = []
        try? await AccountSync.shared.client?.mutation("devices:remove", with: ["deviceId": Self.thisDeviceID])
    }

    /// Removes another (e.g. uninstalled or old) device from the account.
    func remove(_ device: StreamyDevice) async {
        guard device.deviceId != Self.thisDeviceID else { return }
        try? await AccountSync.shared.client?.mutation("devices:remove", with: ["deviceId": device.deviceId])
    }

    // MARK: This device

    private static var platform: String {
        #if os(macOS)
        "macos"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }
    private static var name: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }
    private static var model: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.model
        #endif
    }
    /// Matches the aps-environment the app was signed with: Xcode debug builds use the sandbox.
    private static var pushEnvironment: String {
        #if DEBUG && os(iOS)
        "development"
        #else
        "production"
        #endif
    }
}

/// "Play On": one device sends a title to another through the account. The target opens it straight away when
/// Streamy is open there; otherwise the backend pushes a notification that opens it when tapped.
@MainActor enum PlayRequests {
    struct Request: Decodable, Sendable {
        let id: String
        let title: String
        let url: String
        let createdAt: Double
    }

    /// How this device opens a title it receives; set by each app.
    static var open: ((URL) -> Void)?
    private static var subscription: AnyCancellable?
    /// Requests already opened here, so a notification tap and the live subscription never open one twice.
    private static var handled: Set<String> = []

    static func send(title: String, url: URL, to device: StreamyDevice) async throws {
        guard let client = AccountSync.shared.client else { return }
        try await client.mutation("play:send", with: ["targetDeviceId": device.deviceId, "fromDeviceId": DeviceDirectory.thisDeviceID,
                                                      "title": title, "url": url.absoluteString])
    }

    /// Starts watching for requests sent to this device whenever an account connects.
    static func startListening() {
        AccountSync.shared.whenConnected { watchRequests() }
    }

    /// Watches for requests to this device, starting again after a failure (see `DeviceDirectory.watchDevices`).
    private static func watchRequests() {
        guard let client = AccountSync.shared.client else { return }
        subscription = client.subscribe(to: "play:pending", with: ["deviceId": DeviceDirectory.thisDeviceID], yielding: [Request].self)
            .receive(on: DispatchQueue.main)
            .sink(receiveCompletion: { _ in
                MainActor.assumeIsolated { AccountSync.shared.retrySoon { watchRequests() } }
            }, receiveValue: { requests in
                MainActor.assumeIsolated {
                    for request in requests { handle(id: request.id, url: URL(string: request.url)) }
                }
            })
    }

    /// Opens a request once and clears it from the account.
    static func handle(id: String, url: URL?) {
        guard !handled.contains(id) else { return }
        handled.insert(id)
        if let url { open?(url) }
        Task { try? await AccountSync.shared.client?.mutation("play:done", with: ["id": id]) }
    }

    /// Reads a tapped push notification sent by the backend.
    static func handleNotification(_ userInfo: [AnyHashable: Any]) {
        guard let id = userInfo["playRequestId"] as? String else { return }
        handle(id: id, url: (userInfo["url"] as? String).flatMap(URL.init(string:)))
    }
}

import SwiftUI
import UIKit
import UserNotifications

/// Library data shared by every screen. The same model files as the Mac app, synced through iCloud.
@MainActor @Observable
final class MobileWorkspace {
    let favorites = FavoritesStore()
    let history = PlaybackHistory()
    let followed = FollowedSeriesStore()
    let destinations = StreamingDestinationsStore()
    let subscriptions = YouTubeSubscriptions()
    let devices = DeviceDirectory.shared
    let settingsSync = SyncedSettings()
    @ObservationIgnored lazy var catalog = CatalogStore(destinations: destinations, followed: followed)
    @ObservationIgnored lazy var cloud = CloudSync(sources: [favorites, history, followed, devices, settingsSync])

    /// Starts sync, lists this device as a "Play on" target and subscribes to its play requests.
    func start() async {
        await cloud.refresh()
        let device = UIDevice.current
        guard let id = device.identifierForVendor?.uuidString else { return }
        devices.register(StreamyDevice(id: id, name: device.name, model: device.model, lastSeen: Date()))
        try? await PlayRequests.subscribe(deviceID: id)
    }

    func refresh() async { await cloud.refresh() }
}

/// Opens a title in the streaming app installed on this device. Links the app claims (universal links) open it on the
/// title; anything else opens in Safari.
@MainActor enum NativePlayback {
    static func open(_ url: URL) {
        UIApplication.shared.open(url, options: [.universalLinksOnly: true]) { opened in
            if !opened { UIApplication.shared.open(url) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        application.registerForRemoteNotifications()
        return true
    }

    /// Tapping a "Play on this device" notification from the Mac opens the title in its streaming app.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        nonisolated(unsafe) let payload = info
        completionHandler()
        Task { @MainActor in
            if let url = await PlayRequests.link(fromNotification: payload) { NativePlayback.open(url) }
        }
    }

    /// Shows the request as a banner even when Streamy is open.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

@main
struct StreamyMobileApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var workspace = MobileWorkspace()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            AccountGate { RootView(workspace: workspace) }
                .task { await workspace.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await workspace.refresh() } }
                }
        }
    }
}

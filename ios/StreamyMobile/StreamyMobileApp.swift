import SwiftUI
import UIKit
import UserNotifications
import WebKit

/// Library data shared by every screen. The same model files as the Mac app, synced through the Streamy account.
@MainActor @Observable
final class MobileWorkspace {
    let favorites = FavoritesStore()
    let history = PlaybackHistory()
    let followed = FollowedSeriesStore()
    let destinations = StreamingDestinationsStore()
    let devices = DeviceDirectory.shared
    let settingsSync = SyncedSettings()
    @ObservationIgnored lazy var catalog = CatalogStore(destinations: destinations, followed: followed)

    init() {
        AccountSync.shared.configure(sources: [favorites, history, followed, settingsSync])
        StreamyAccount.shared.beforeSignOut = { await AccountSync.shared.prepareForSignOut() }
        // Deleting the account stops sync first, so nothing is sent to an account that is going away.
        StreamyAccount.shared.syncWhileDeleting = { resume in
            await AccountSync.shared.follow(account: resume ? StreamyAccount.shared.user?.id : nil)
        }
        StreamyAccount.shared.afterDelete = { [weak self] in self?.eraseDevice() }
        PlayRequests.open = { NativePlayback.open($0) }
        PlayRequests.startListening()
        WatchPartyStore.shared.onOpenMedia = { url, _ in NativePlayback.open(url) }
        RemotePlaybackController.shared.onStatesChanged = { LockScreenRemote.shared.sync($0) }
        RemotePlaybackController.shared.startWatchingStates()
        Self.removeYouTubeSession()
    }

    /// Earlier builds could sign in to YouTube inside the app to read subscriptions. That sign-in is gone, so the
    /// Google and YouTube session it left in WebKit's cookie store is removed once.
    private static func removeYouTubeSession() {
        let key = "removedYouTubeSession"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let store = WKWebsiteDataStore.default()
        let domains = ["youtube.com", "google.com"]
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let targets = records.filter { record in domains.contains { record.displayName == $0 || record.displayName.hasSuffix("." + $0) } }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: targets) {
                UserDefaults.standard.set(true, forKey: key)
            }
        }
    }

    /// After the account is deleted this device starts over as a fresh install: the library, watchlist, history,
    /// services, region, sports and setup are all removed, and the app returns to the welcome screen.
    private func eraseDevice() {
        AccountSync.shared.wipeLocalData()
        let defaults = UserDefaults.standard
        let removedYouTube = defaults.bool(forKey: "removedYouTubeSession")
        if let domain = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: domain) }
        defaults.set(removedYouTube, forKey: "removedYouTubeSession")
        URLCache.shared.removeAllCachedResponses()
    }

    /// Follows the signed-in account: its data syncs live, and this device is listed as a "Play On" target.
    func follow(account id: String?) async {
        if id != nil { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
        await AccountSync.shared.follow(account: id)
        if id != nil {
            WatchPartyStore.shared.startSavedRoomsSubscription()
        } else {
            LockScreenRemote.shared.sync(nil)
            WatchPartyStore.shared.teardownForSessionLoss()
            WatchPartyStore.shared.stopSavedRoomsSubscription()
        }
    }

    /// Pull to refresh: sends anything waiting and re-reads the account (it also updates live on its own).
    func refresh() async { await AccountSync.shared.syncNow() }
}

/// Opens a title in the streaming service's own app. Links the app claims (universal links) open it on the title;
/// without the app installed they open in Safari. Streamy never plays a service's video itself on iPhone and iPad.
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
        // The device token needs no permission; the alert permission is asked only once someone signs in, because only
        // "Play On" (sending a title from another signed-in device) notifies.
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { DeviceDirectory.shared.setPushToken(deviceToken) }
    }

    /// Tapping a "Play On" notification from another device opens the title in its streaming app.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let payload = response.notification.request.content.userInfo
        completionHandler()
        Task { @MainActor in PlayRequests.handleNotification(payload) }
    }

    /// While Streamy is open the live request already opened the title, so the banner is not shown.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}

@main
struct StreamyMobileApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var workspace = MobileWorkspace()

    var body: some Scene {
        WindowGroup {
            AccountGate { RootView(workspace: workspace) }
                .task(id: StreamyAccount.shared.user?.id) { await workspace.follow(account: StreamyAccount.shared.user?.id) }
        }
    }
}

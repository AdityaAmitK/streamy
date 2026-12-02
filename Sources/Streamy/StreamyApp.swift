import SwiftUI
import UserNotifications

@main
struct StreamyApp: App {
    @NSApplicationDelegateAdaptor(StreamyAppDelegate.self) private var appDelegate
    @State private var workspace = StreamyWorkspace()
    @AppStorage(LiveSportsStore.menuBarKey) private var menuBarSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""

    init() {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Restore the standard macOS fullscreen shortcut from our previous Fit Window override.
        var equivalents = UserDefaults.standard.dictionary(forKey: "NSUserKeyEquivalents") as? [String: String] ?? [:]
        for title in ["Enter Full Screen", "Exit Full Screen"] where equivalents[title] == "@~^f" { equivalents.removeValue(forKey: title) }
        UserDefaults.standard.set(equivalents, forKey: "NSUserKeyEquivalents")
        AdGuardBlocker.shared.warmUp()
    }

    var body: some Scene {
        WindowGroup("Streamy", id: "main", for: UUID.self) { $windowID in
            StreamyWindow(workspace: workspace, id: windowID ?? workspace.initialWindowID, restoresSession: windowID == nil)
                .id(windowID ?? workspace.initialWindowID)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            StreamyWindowCommands(workspace: workspace)
            UpdateCommands()
        }

        Settings {
            SettingsView(catalog: workspace.settingsCatalog, store: workspace.activeStore ?? workspace.settingsStore)
        }

        MenuBarExtra(
            isInserted: Binding(
                get: { menuBarSports && !favoriteTeamsRaw.isEmpty },
                set: { menuBarSports = $0 }
            )
        ) {
            LiveSportsMenuBarContent(
                sports: LiveSportsStore.shared,
                onOpen: { url, service in
                    NSApp.activate(ignoringOtherApps: true)
                    (workspace.activeStore ?? workspace.settingsStore).open(url, in: service)
                },
                onOpenStreamy: {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
                }
            )
        } label: {
            if let live = LiveSportsStore.shared.liveMatches.first {
                Label(live.tickerText, systemImage: live.sport.symbolName)
            } else {
                Image(systemName: "sportscourt")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct StreamyWindowCommands: Commands {
    let workspace: StreamyWorkspace
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: "main", value: workspace.newWindowID()) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(workspace.activeStore?.fullscreenTransitioning == true)
        }
        StreamyCommands(store: workspace.activeStore ?? workspace.settingsStore, favorites: workspace.favorites)
    }
}

struct StreamyCommands: Commands {
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage(VideoPreferences.entireDisplayKey) private var usesEntireDisplay = true

    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            Button("Close") { store.closeCurrent() }
                .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            ForEach(Array(StreamingService.ordered(serviceOrder).filter { store.services.contains($0) }.prefix(9).enumerated()), id: \.element) { index, service in
                Button(service.displayName) {
                    store.select(service)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { store.showsShortcuts = true }
                .keyboardShortcut("/", modifiers: .command)
        }

        CommandMenu("Navigate") {
            Button("Search Titles") { store.showSearch() }.keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Back") {
                store.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!store.navigationController.canGoBack)

            Button("Forward") {
                store.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!store.navigationController.canGoForward)

            Button("Reload") {
                store.reload()
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("Reload Ignoring Cache") {
                store.hardReload()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Divider()

            Button("Copy Link") {
                store.copyCurrentLink()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])

            Button("Add Current Page to Watchlist") {
                store.addCurrentPageToWatchlist(favorites)
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("Show Watchlist") {
                store.showWatchlist()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])

            Button("Show History") { store.showHistory() }
                .keyboardShortcut("y", modifiers: .command)

            Button("Home") { store.showHome() }
                .keyboardShortcut("0", modifiers: .command)
        }

        CommandMenu("Video") {
            if store.activeAbilities?.hasVideo != true {
                Button(store.showsLibrary
                       ? "Open a source and play a title to use video controls"
                       : "Play a video on this page to use video controls") {}
                    .disabled(true)
                Divider()
            }
            if store.selectedUsesPlayerHost {
                Button("Show Player Window") { store.showPlayerWindow() }
                Divider()
            }
            WatchalongMenu(store: store)
            Button("Watch Party…") { WatchPartyStore.shared.isPresented = true }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Divider()
            // Hiding Streamy cannot hide the separate player window, and music mode is a view of this window's page.
            Button("Play in Background") { NSApp.hide(nil) }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(store.selectedUsesPlayerHost)
            Button(store.musicMode ? "Exit Music Mode" : "Music Mode") { store.musicMode.toggle() }
                .disabled(store.activeAbilities?.hasVideo != true || store.fullscreenTransitioning || store.activeAbilities?.inFullscreen == true
                          || store.selectedUsesPlayerHost)
            Divider()
            Button("Full Screen Video") { store.toggleFullScreen() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(store.fullscreenTransitioning || !store.navigationController.abilities.hasVideo)
            Button("Full Screen Window") { store.toggleWindowFullScreen() }.disabled(store.fullscreenTransitioning)
            Toggle("Full Screen Video Around Notch", isOn: Binding(
                get: { usesEntireDisplay },
                set: { usesEntireDisplay = $0; store.setUsesEntireDisplay($0) }
            ))
            .disabled(store.fullscreenTransitioning)
            Button("Play / Pause") { store.playbackCommand("toggle") }.keyboardShortcut("p", modifiers: [.command, .option])
            Button("Back 10 Seconds") { store.playbackCommand("seek", value: -10) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Forward 10 Seconds") { store.playbackCommand("seek", value: 10) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Go Live") { store.playbackCommand("live") }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(store.activeAbilities?.canGoLive != true)
            Button("Retry Playback") { store.selectedController.retryPlayback() }
                .disabled(store.showsLibrary)
            Button("Picture in Picture") { store.playbackCommand("pip") }.disabled(store.activeAbilities?.canPictureInPicture != true)
            Button(store.miniPlayer ? "Exit Mini-player" : "Mini-player") { store.toggleMiniPlayer() }
                .disabled(store.activeAbilities?.hasVideo != true || store.selectedUsesPlayerHost)
            Button("Playback Quality…") { store.showsDiagnostics = true }
            Divider()
            Toggle("Zoom to Fill", isOn: Binding(
                get: { store.selectedController.fillsVideo },
                set: { store.setFillsVideo($0) }
            ))
            .keyboardShortcut("z", modifiers: [.command, .control])
            .disabled(store.activeAbilities?.hasVideo != true)
        }
    }
}

/// Registers for push so another device's "Play On" can reach this Mac, and shows those notifications.
final class StreamyAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        NSApplication.shared.registerForRemoteNotifications()
        _ = AppUpdates.shared
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { DeviceDirectory.shared.setPushToken(deviceToken) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        AccountSync.log.error("Mac push registration failed: \(error.localizedDescription, privacy: .public)")
    }

    /// While Streamy is open the live request already opened the title, so the banner is not shown.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let info = response.notification.request.content.userInfo
        completionHandler()
        Task { @MainActor in PlayRequests.handleNotification(info) }
    }
}

import SwiftUI

@main
struct StreamyApp: App {
    @State private var store = WebViewStore()
    @State private var favorites = FavoritesStore()

    init() {
        // ⌃⌘F is "Fit Window to Video"; move the system full-screen item to ⌥⌃⌘F (Globe+F still works).
        UserDefaults.standard.set(["Enter Full Screen": "@~^f", "Exit Full Screen": "@~^f"], forKey: "NSUserKeyEquivalents")
    }

    var body: some Scene {
        WindowGroup("Streamy") {
            ContentView(store: store, favorites: favorites)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            StreamyCommands(store: store, favorites: favorites)
        }

        Settings {
            SettingsView()
        }
    }
}

struct StreamyCommands: Commands {
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage(VideoPreferences.autoFitKey) private var autoFitWindow = false
    @AppStorage(VideoPreferences.ambientKey) private var ambientGlow = true

    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            Button("Close") { store.closeCurrent() }
                .keyboardShortcut("w", modifiers: .command)
        }

        CommandGroup(after: .sidebar) {
            ForEach(Array(StreamingService.ordered(serviceOrder).prefix(9).enumerated()), id: \.element) { index, service in
                Button(service.displayName) {
                    store.select(service)
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
        }

        CommandMenu("Navigate") {
            Button("Back") {
                store.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!store.selectedController.canGoBack)

            Button("Forward") {
                store.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!store.selectedController.canGoForward)

            Button("Reload") {
                store.reload()
            }
            .keyboardShortcut("r", modifiers: .command)

            Divider()

            Button("Copy Link") {
                store.copyCurrentLink()
            }
            .keyboardShortcut("l", modifiers: .command)

            Button("Add Current Page to Watchlist") {
                store.addCurrentPageToWatchlist(favorites)
            }
            .keyboardShortcut("d", modifiers: .command)

            Button("Show Watchlist") {
                store.showWatchlist()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])

            Button("Home") { store.showHome() }
                .keyboardShortcut("0", modifiers: .command)
        }

        CommandMenu("Video") {
            Toggle("Zoom to Fill", isOn: Binding(
                get: { store.selectedController.fillsVideo },
                set: { store.setFillsVideo($0) }
            ))
            .keyboardShortcut("z", modifiers: [.command, .control])
            .disabled(store.activeVideo?.hasVideo != true)

            Button("Fit Window to Video") { store.fitWindowToVideo() }
                .keyboardShortcut("f", modifiers: [.command, .control])
                .disabled(store.activeVideo?.aspectRatio == nil || store.activeVideo?.inFullscreen == true)

            Divider()

            Toggle("Auto-Fit Window to Video", isOn: $autoFitWindow)

            Toggle("Ambient Glow", isOn: Binding(
                get: { ambientGlow },
                set: { store.setAmbientGlow($0) }
            ))
        }
    }
}

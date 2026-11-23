import Sparkle
import SwiftUI

/// Keeps a shared copy of Streamy current. Sparkle checks the feed named by SUFeedURL in Info.plist (set by
/// scripts/build-app.sh), installs updates signed with the owner's update key, and offers to restart. Builds
/// without a feed, such as `swift run`, never check.
@MainActor final class AppUpdates {
    static let shared = AppUpdates()

    private let controller: SPUStandardUpdaterController?

    private init() {
        let hasFeed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
        controller = hasFeed ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil) : nil
    }

    var isAvailable: Bool { controller != nil }

    func checkNow() { controller?.checkForUpdates(nil) }
}

struct UpdateCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { AppUpdates.shared.checkNow() }
                .disabled(!AppUpdates.shared.isAvailable)
        }
    }
}

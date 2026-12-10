import SwiftUI

/// Every keyboard shortcut in one place, grouped by what the person is doing.
struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    static let groups: [(title: String, items: [(keys: String, action: String)])] = [
        ("Get Around", [("⌘K", "Search films, series, YouTube, and your library"), ("⌘0", "Home"), ("⇧⌘W", "Watchlist"), ("⌘Y", "History"),
                        ("⌘1 – ⌘9", "Open a source, in sidebar order"), ("⌘S", "Show or hide the sidebar"), ("⌘N", "New window")]),
        ("On a Page", [("⌘[  ⌘]", "Back and forward"), ("⌘R", "Reload"), ("⇧⌘R", "Reload ignoring cache"), ("⌘D", "Save the page to your Watchlist"), ("⇧⌘C", "Copy link"),
                       ("Right-click", "Playback, modes, and more for the video")]),
        ("Watching", [("⌥⌘P", "Play or pause"), ("⌥⌘←  ⌥⌘→", "Back or forward 10 seconds"), ("⇧<  ⇧>", "Slow down or speed up the video"),("⇧⌘F", "Viewing mode: hide the sidebar"),
                      ("⌥⌘F", "Full-screen video"), ("⌥⌘B", "Keep playing in the background"), ("⌥⌘L", "Jump to live")]),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(Self.groups, id: \.title) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.title).font(.headline).accessibilityAddTraits(.isHeader)
                            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 7) {
                                ForEach(group.items, id: \.keys) { item in
                                    GridRow {
                                        Text(item.keys).font(.body.monospaced().weight(.medium))
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                            .gridColumnAlignment(.trailing)
                                        Text(item.action)
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 520, height: 640)
    }
}

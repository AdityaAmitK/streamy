import SwiftUI

/// Everything played on the Mac (synced through the Streamy account). Tapping a title opens it in that service's app.
struct HistoryScreen: View {
    let workspace: MobileWorkspace
    @State private var query = ""

    private var history: PlaybackHistory { workspace.history }
    private var matches: [PlaybackItem] {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty else { return history.items }
        return history.items.filter { $0.displayTitle.localizedStandardContains(term) || $0.service.displayName.localizedStandardContains(term) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if history.items.isEmpty {
                    ContentUnavailableView {
                        Label("Nothing Played Yet", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text("Titles you open in a streaming app from Streamy appear here, so you can find them again.")
                    }
                } else {
                    list
                }
            }
            .libraryCanvas()
            .navigationTitle("History")
            .searchable(text: $query, prompt: "Search History")
            .refreshable { await workspace.refresh() }
        }
    }

    private var list: some View {
        let items = matches
        let continuing = items.filter(\.isInProgress)
        let rest = items.filter { !$0.isInProgress }
        return List {
            if items.isEmpty { ContentUnavailableView.search(text: query).listRowBackground(Color.clear) }
            if !continuing.isEmpty {
                Section("Continue Watching") { ForEach(continuing) { row($0) } }
            }
            if !rest.isEmpty {
                Section(continuing.isEmpty ? "Recently Played" : "Earlier") { ForEach(rest) { row($0) } }
            }
            if let error = history.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func status(_ item: PlaybackItem) -> String {
        var parts = [item.service.displayName]
        if let detail = item.displaySubtitle { parts.append(detail) }
        if item.completed { parts.append("Watched") }
        else if item.hasPlausibleDuration && item.isInProgress { parts.append(item.remainingMinutes) }
        parts.append(item.updatedAt.formatted(.relative(presentation: .named)))
        return parts.joined(separator: " · ")
    }

    private func row(_ item: PlaybackItem) -> some View {
        HStack(spacing: 8) {
            Button { NativePlayback.open(item.url) } label: {
                HStack(spacing: 14) {
                    Color.clear.frame(width: 112, height: 63)
                        .overlay { ContentArtwork(url: item.artwork, service: item.service) }
                        .clipShape(.rect(cornerRadius: 8, style: .continuous))
                        .overlay(alignment: .bottom) {
                            if item.isInProgress && item.hasPlausibleDuration {
                                ProgressLine(value: item.progress).padding(.horizontal, 6).padding(.bottom, 5).accessibilityHidden(true)
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(2)
                        HStack(spacing: 5) {
                            ServiceBadge(service: item.service, size: 14)
                            Text(status(item)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens in \(item.service.displayName)")
            if !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) {
                            Task { try? await PlayRequests.send(title: item.displayTitle, url: item.url, to: device) }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(item.displayTitle) on another device")
            }
        }
        .listRowBackground(Color.clear)
        .swipeActions(edge: .trailing) {
            Button("Remove", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { history.remove(item) } }
        }
        .contextMenu {
            Button("Play in \(item.service.displayName)", systemImage: "play.fill") { NativePlayback.open(item.url) }
            Button("Save to Watchlist", systemImage: "bookmark") {
                workspace.favorites.add(title: item.displayTitle, service: item.service, url: item.url, artwork: item.artwork)
            }
            .disabled(workspace.favorites.contains(url: item.url))
            PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
            ShareLink(item: item.url)
            Divider()
            Button("Remove from History", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { history.remove(item) } }
        }
        .accessibilityAction(named: "Remove from History") { history.remove(item) }
    }
}

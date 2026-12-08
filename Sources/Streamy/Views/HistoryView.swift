import AppKit
import SwiftUI

enum HistoryStatus: String, CaseIterable, Identifiable {
    case all, inProgress, finished
    var id: String { rawValue }
    var label: String {
        switch self { case .all: "All"; case .inProgress: "In Progress"; case .finished: "Finished" }
    }
}

/// Everything played in any source, newest first: unfinished titles to resume on top, then the rest by day.
struct HistoryView: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("historySource") private var sourceID = ""
    @AppStorage("historyStatus") private var status = HistoryStatus.all
    @State private var query = ""
    @State private var focusRequest = 0
    @State private var pageWidth: CGFloat = 0
    @State private var undoItem: PlaybackItem?
    @State private var confirmsClear = false
    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)]

    private var history: PlaybackHistory { store.history }
    /// Sources that appear in history, in the user's sidebar order.
    private var sources: [StreamingService] {
        let used = Set(history.items.map(\.service))
        return StreamingService.ordered(UserDefaults.standard.string(forKey: "serviceOrder") ?? "").filter(used.contains)
    }
    private var source: StreamingService? { sources.first { $0.rawValue == sourceID } }
    private var matching: [PlaybackItem] {
        let term = query.trimmingCharacters(in: .whitespaces)
        return history.items.filter { item in
            (source == nil || item.service == source)
                && (term.isEmpty || item.displayTitle.localizedStandardContains(term) || (item.displaySubtitle?.localizedStandardContains(term) ?? false))
        }
    }
    private var inProgress: [PlaybackItem] { matching.filter(\.isInProgress) }
    private var finished: [PlaybackItem] { matching.filter { !$0.isInProgress } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
        .libraryCanvas()
        .overlay(alignment: .bottom) { if let undoItem { undoToast(undoItem) } }
        .background {
            Button("Find in History") { focusRequest += 1 }.keyboardShortcut("f", modifiers: .command).hidden()
        }
        .confirmationDialog(source.map { "Clear \($0.displayName) history?" } ?? "Clear all history?", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button(source.map { "Clear \($0.displayName) History" } ?? "Clear History", role: .destructive) {
                withAnimation(.snappy) {
                    if let source { history.remove(service: source); sourceID = "" } else { history.clear() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Resume points for these titles will be forgotten. Your Watchlist is not affected.")
        }
        .navigationTitle("History")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("History").font(.largeTitle.weight(.bold)).accessibilityAddTraits(.isHeader)
                if !history.items.isEmpty {
                    Text("\(history.continuing.count) in progress · \(history.items.count) played").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if !history.items.isEmpty {
                    Button(source == nil ? "Clear History…" : "Clear \(source!.displayName) History…") { confirmsClear = true }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            if !history.items.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        filters
                        Spacer(minLength: 12)
                        searchField.frame(width: 220)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        filters
                        searchField.frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(.top, Layout.pageTop).padding(.bottom, 14)
        .pageColumn(in: pageWidth)
    }

    private var searchField: some View {
        NativeSearchField(text: $query, prompt: "Search History", focusRequest: focusRequest)
    }

    private var filters: some View {
        HStack(spacing: 12) {
            Picker("Status", selection: $status) {
                ForEach(HistoryStatus.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if sources.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        FilterChip(title: "All Sources", selected: source == nil) { sourceID = "" }
                        ForEach(sources) { service in
                            FilterChip(title: service.displayName, service: service, selected: source == service) { sourceID = service.rawValue }
                        }
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }

    @ViewBuilder private var content: some View {
        let showsProgress = status != .finished && !inProgress.isEmpty
        let showsFinished = status != .inProgress && !finished.isEmpty
        if history.items.isEmpty {
            ContentUnavailableView {
                Label("No History Yet", systemImage: "clock.arrow.circlepath")
            } description: {
                Text("Titles you play in any source appear here, so you can pick up where you left off.")
            } actions: {
                Button("Browse Home") { store.showHome() }.buttonStyle(.borderedProminent).controlSize(.large)
            }
            .frame(maxHeight: .infinity)
        } else if !showsProgress && !showsFinished {
            if !query.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                ContentUnavailableView {
                    Label(status == .inProgress ? "Nothing in Progress" : "No Matching Titles", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("Nothing matches the current filters.")
                } actions: {
                    Button("Show All") { status = .all; sourceID = ""; query = "" }
                }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                    if showsProgress {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader("In Progress", detail: "\(inProgress.count)")
                            grid(inProgress)
                        }
                    }
                    if showsFinished {
                        ForEach(days(finished), id: \.0) { day, items in
                            VStack(alignment: .leading, spacing: 12) {
                                SectionHeader(dayLabel(day))
                                grid(items)
                            }
                        }
                    }
                }
                .padding(.vertical, 22)
                .pageColumn(in: pageWidth)
            }
        }
    }

    private func grid(_ items: [PlaybackItem]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
            ForEach(items) { item in
                CardButton { open(item) } label: {
                    WideCard(title: item.displayTitle, subtitle: subtitle(item), artwork: item.artwork, service: item.service,
                             progress: item.isInProgress ? item.progress : nil, width: nil)
                }
                .help(item.displaySubtitle.map { "\(item.displayTitle) · \($0)" } ?? item.displayTitle)
                .contextMenu { menu(item) }
            }
        }
    }

    @ViewBuilder private func menu(_ item: PlaybackItem) -> some View {
        if item.isInProgress {
            Button("Resume", systemImage: "play.fill") { store.resume(item) }
            Button("Play from Start", systemImage: "backward.end") { store.open(item.url, in: item.service) }
        } else {
            Button("Play Again", systemImage: "play.fill") { store.open(item.url, in: item.service) }
        }
        PlayOnDeviceMenu(title: item.displayTitle, url: item.url)
        Button("Add to Watchlist", systemImage: "bookmark") {
            _ = favorites.add(title: item.displayTitle, service: item.service, url: item.url, artwork: item.artwork)
        }
        .disabled(favorites.contains(url: item.url))
        if !SharedWatchlistStore.shared.watchlists.isEmpty {
            Menu("Add to Shared Watchlist", systemImage: "person.2") {
                ForEach(SharedWatchlistStore.shared.watchlists.prefix(8)) { list in
                    Button(list.name) {
                        Task {
                            _ = await SharedWatchlistStore.shared.addItem(
                                watchlistID: list.id,
                                title: item.displayTitle,
                                url: item.url,
                                service: item.service,
                                posterURL: item.artwork
                            )
                        }
                    }
                }
            }
        }
        Button("Copy Link", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.url.absoluteString, forType: .string)
        }
        Divider()
        Button("Remove from History", systemImage: "trash", role: .destructive) {
            withAnimation(.snappy) { history.remove(item); undoItem = item }
        }
    }

    private func open(_ item: PlaybackItem) {
        if item.isInProgress { store.resume(item) } else { store.open(item.url, in: item.service) }
    }

    private func subtitle(_ item: PlaybackItem) -> String {
        let detail = item.displaySubtitle ?? item.service.displayName
        if item.isInProgress { return "\(detail) · \(item.remainingMinutes)" }
        return "\(detail) · \(item.updatedAt.formatted(date: .omitted, time: .shortened))"
    }

    private func days(_ items: [PlaybackItem]) -> [(Date, [PlaybackItem])] {
        let calendar = Calendar.current
        var order: [Date] = []
        var grouped: [Date: [PlaybackItem]] = [:]
        for item in items {
            let day = calendar.startOfDay(for: item.updatedAt)
            if grouped[day] == nil { order.append(day) }
            grouped[day, default: []].append(item)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    private func dayLabel(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: Date())).day, days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: Date())
        return sameYear ? day.formatted(.dateTime.weekday(.wide).day().month(.wide)) : day.formatted(date: .long, time: .omitted)
    }

    private func undoToast(_ item: PlaybackItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
            Text("Removed “\(item.displayTitle)”").font(.callout).lineLimit(1)
            Button("Undo") { withAnimation(.snappy) { history.restore(item); undoItem = nil } }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .keyboardShortcut("z", modifiers: .command)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.2), radius: 10, y: 3)
        .padding(.bottom, 20)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .task(id: item.id) {
            AccessibilityNotification.Announcement("Removed \(item.displayTitle). Press Command Z to undo.").post()
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.snappy) { if undoItem?.id == item.id { undoItem = nil } }
        }
    }
}

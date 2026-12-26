import AppKit
import SwiftUI

/// Compact pill switcher at the top of Watchlist: Personal + Shared Watchlists + New/Join menu.
struct WatchlistSwitcherBar: View {
    let shared: SharedWatchlistStore
    let personalCount: Int
    @Binding var showingNewSheet: Bool
    @Binding var showingJoinSheet: Bool

    private var inlineLists: [SharedWatchlistSummary] { Array(shared.watchlists.prefix(3)) }
    private var overflowLists: [SharedWatchlistSummary] { Array(shared.watchlists.dropFirst(3)) }

    var body: some View {
        HStack(spacing: 8) {
            switcherPill(
                title: "Personal",
                count: personalCount,
                isLive: false,
                isSelected: shared.selectedWatchlistID == nil
            ) {
                shared.selectWatchlist(nil)
            }

            ForEach(inlineLists) { list in
                switcherPill(
                    title: list.name,
                    count: list.toWatchCount,
                    isLive: list.isLive,
                    isSelected: shared.selectedWatchlistID == list.id
                ) {
                    shared.selectWatchlist(list.id)
                }
            }

            if !overflowLists.isEmpty {
                Menu {
                    ForEach(overflowLists) { list in
                        Button {
                            shared.selectWatchlist(list.id)
                        } label: {
                            HStack {
                                Text(list.name)
                                if list.isLive { Text("· Live") }
                                else if list.toWatchCount > 0 { Text("(\(list.toWatchCount))") }
                            }
                        }
                    }
                } label: {
                    let selectedOverflow = overflowLists.first { $0.id == shared.selectedWatchlistID }
                    HStack(spacing: 4) {
                        Text(selectedOverflow?.name ?? "More (\(overflowLists.count))")
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(selectedOverflow != nil ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
                    .foregroundStyle(selectedOverflow != nil ? Color.accentColor : Color.primary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if StreamyAccount.shared.user != nil {
                Menu {
                    Button("New Shared Watchlist…", systemImage: "plus") { showingNewSheet = true }
                    Button("Join with Code or Link…", systemImage: "person.badge.plus") { showingJoinSheet = true }
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Create or join a shared watchlist")
            }

            Spacer(minLength: 0)
        }
    }

    private func switcherPill(title: String, count: Int, isLive: Bool, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isLive {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                }
                Text(title).lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isSelected ? Color.accentColor.opacity(0.85) : .secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

/// Content view when a Shared Watchlist is active inside WatchlistView.
struct SharedWatchlistContentView: View {
    let list: SharedWatchlistSummary
    let shared: SharedWatchlistStore
    let pageWidth: CGFloat
    var currentPage: (title: String, url: URL, service: StreamingService, artwork: URL?)? = nil
    let onOpenURL: (URL, StreamingService) -> Void

    @State private var statusFilter: WatchlistStatus = .unwatched
    @State private var query = ""
    @State private var pasteURL = ""
    @State private var showingMembersPopover = false
    @State private var showingRenameAlert = false
    @State private var renameDraft = ""
    @State private var copiedInvite = false
    @State private var duplicateItem: SharedWatchlistItem?

    private let columns = [GridItem(.adaptive(minimum: 220, maximum: 320), spacing: 18, alignment: .top)]

    private var allItems: [SharedWatchlistItem] {
        switch statusFilter {
        case .unwatched: shared.toWatchItems(for: list.id)
        case .watched: shared.watchedItems(for: list.id)
        case .all: shared.toWatchItems(for: list.id) + shared.watchedItems(for: list.id)
        }
    }

    private var visibleItems: [SharedWatchlistItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return allItems }
        return allItems.filter {
            $0.title.lowercased().contains(q)
                || $0.addedByName.lowercased().contains(q)
                || $0.resolvedService.displayName.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            actionToolbar
            addLinkBar
                .padding(.bottom, 12)
                .pageColumn(in: pageWidth)
            if let dup = duplicateItem {
                duplicateBanner(dup)
                    .padding(.bottom, 10)
                    .pageColumn(in: pageWidth)
            }
            Divider()
            listBody.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .alert("Rename Shared Watchlist", isPresented: $showingRenameAlert) {
            TextField("List name", text: $renameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                let name = renameDraft
                Task { _ = await shared.rename(watchlistID: list.id, name: name) }
            }
        }
    }

    private var actionToolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("Status", selection: $statusFilter) {
                    ForEach(WatchlistStatus.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()

                Spacer(minLength: 8)

                NativeSearchField(text: $query, prompt: "Filter list", focusRequest: 0)
                    .frame(width: 180)

                // Members & list settings
                Button { showingMembersPopover.toggle() } label: {
                    Label("\(list.memberCount)", systemImage: "person.2")
                }
                .fixedSize()
                .popover(isPresented: $showingMembersPopover, arrowEdge: .bottom) {
                    membersPopover
                }

                // Copy invite link
                Button {
                    copyInviteLink()
                } label: {
                    Label(copiedInvite ? "Copied" : "Share", systemImage: copiedInvite ? "checkmark" : "square.and.arrow.up")
                }
                .fixedSize()
                .help("Copy invite link (code: \(list.code))")

                // Primary Watch Together / Join Live CTA
                Button {
                    Task { await WatchPartyStore.shared.startLiveWatchlist(watchlistId: list.id) }
                } label: {
                    if list.isLive {
                        Label("Join Live · \(list.liveMemberCount)", systemImage: "play.fill")
                    } else {
                        Label("Watch Together", systemImage: "person.2.wave.2.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(list.isLive ? .green : .accentColor)
                .fixedSize()
            }
        }
        .padding(.bottom, 12)
        .pageColumn(in: pageWidth)
    }

    private var addLinkBar: some View {
        HStack(spacing: 8) {
            TextField("Paste a YouTube, Netflix, Prime, or any video link and press Return…", text: $pasteURL)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitLink() }
            Button("Add") { submitLink() }
                .buttonStyle(.borderedProminent)
                .disabled(pasteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button {
                pasteFromClipboardAndAdd()
            } label: {
                Label("Paste & Add", systemImage: "doc.on.clipboard")
            }
            .help("Paste link from clipboard and add directly")
            if let page = currentPage {
                Button {
                    Task {
                        if let res = await shared.addItem(
                            watchlistID: list.id,
                            title: page.title,
                            url: page.url,
                            service: page.service,
                            posterURL: page.artwork
                        ), res.duplicate, let existing = res.existingItem {
                            duplicateItem = existing
                        }
                    }
                } label: {
                    Label("Add “\(page.title)”", systemImage: "plus.circle.fill")
                        .lineLimit(1)
                }
                .frame(maxWidth: 220)
                .help("Add the page currently open in \(page.service.displayName)")
            }
        }
    }

    private func duplicateBanner(_ item: SharedWatchlistItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
            Text("“\(item.title)” is already in To Watch.").font(.callout)
            Spacer()
            Button("Move to Top") {
                Task {
                    await shared.moveItem(watchlistID: list.id, itemID: item.id)
                    duplicateItem = nil
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("Dismiss") { duplicateItem = nil }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
    }

    private var membersPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(list.name).font(.headline)
                Spacer()
                Text(list.code)
                    .font(.caption.monospaced().weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            }
            Divider()
            let members = shared.members(for: list.id)
            if members.isEmpty {
                Text("\(list.memberCount) member\(list.memberCount == 1 ? "" : "s")")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(members) { member in
                    HStack(spacing: 8) {
                        Text(member.initials)
                            .font(.caption2.weight(.semibold))
                            .frame(width: 24, height: 24)
                            .background(Color.accentColor.opacity(0.15), in: Circle())
                        Text(member.displayName).font(.subheadline)
                        Spacer()
                        if member.isOwner {
                            Text("Owner").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Divider()
            Button("Rename List…", systemImage: "pencil") {
                renameDraft = list.name
                showingMembersPopover = false
                showingRenameAlert = true
            }
            .buttonStyle(.plain)
            if list.isOwner {
                Button("Reset Invite Link", systemImage: "arrow.triangle.2.circlepath") {
                    Task { _ = await shared.rotateInvite(watchlistID: list.id) }
                }
                .buttonStyle(.plain)
                Button("Delete Shared Watchlist", systemImage: "trash", role: .destructive) {
                    showingMembersPopover = false
                    Task { _ = await shared.delete(watchlistID: list.id) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            } else {
                Button("Leave Watchlist", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                    showingMembersPopover = false
                    Task { _ = await shared.leave(watchlistID: list.id) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(width: 250)
    }

    @ViewBuilder
    private var listBody: some View {
        let items = visibleItems
        if items.isEmpty {
            ContentUnavailableView {
                Label(
                    statusFilter == .watched ? "Nothing Watched Yet" : "No Videos Queued Yet",
                    systemImage: statusFilter == .watched ? "checkmark.circle" : "list.and.film"
                )
            } description: {
                Text(statusFilter == .watched
                     ? "Videos you finish together automatically appear here."
                     : "Paste a link or add any title from Home or Search. Share code \(list.code) so others can add videos too.")
            } actions: {
                if statusFilter != .watched {
                    HStack(spacing: 10) {
                        Button("Paste Link from Clipboard") { pasteFromClipboardAndAdd() }
                            .buttonStyle(.borderedProminent)
                        Button("Copy Invite Link") { copyInviteLink() }
                    }
                    .controlSize(.large)
                }
            }
            .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        SharedWatchlistCard(
                            item: item,
                            index: index,
                            totalCount: items.count,
                            onWatchTogether: {
                                Task { await WatchPartyStore.shared.startLiveWatchlist(watchlistId: list.id, itemId: item.id) }
                            },
                            onOpenSolo: {
                                if let url = item.url { onOpenURL(url, item.resolvedService) }
                            },
                            onToggleWatched: {
                                Task { await shared.setWatched(!item.isWatched, watchlistID: list.id, itemID: item.id) }
                            },
                            onMoveToTop: {
                                Task { await shared.moveItem(watchlistID: list.id, itemID: item.id) }
                            },
                            onMoveUp: index > 0 ? {
                                let target = items[index - 1]
                                Task { await shared.moveItem(watchlistID: list.id, itemID: item.id, beforeItemID: target.id) }
                            } : nil,
                            onMoveDown: index + 1 < items.count ? {
                                let target = items[index + 1]
                                Task { await shared.moveItem(watchlistID: list.id, itemID: item.id, afterItemID: target.id) }
                            } : nil,
                            onRemove: {
                                Task { await shared.removeItem(watchlistID: list.id, itemID: item.id) }
                            }
                        )
                    }
                }
                .padding(.vertical, 22)
                .pageColumn(in: pageWidth)
            }
        }
    }

    private func submitLink(_ rawInput: String? = nil) {
        let raw = (rawInput ?? pasteURL).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let normalized = raw.contains("://") ? raw : "https://\(raw)"
        guard let url = URL(string: normalized), url.host != nil else { return }
        let service = StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
        if rawInput == nil { pasteURL = "" }
        Task {
            if let res = await shared.addItem(watchlistID: list.id, title: "", url: url, service: service) {
                if res.duplicate, let existing = res.existingItem {
                    duplicateItem = existing
                } else {
                    duplicateItem = nil
                }
            }
        }
    }

    private func pasteFromClipboardAndAdd() {
        guard let clip = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else { return }
        submitLink(clip)
    }

    private func copyInviteLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shared.inviteURL(for: list.code).absoluteString, forType: .string)
        copiedInvite = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedInvite = false
        }
    }
}

private struct SharedWatchlistCard: View {
    let item: SharedWatchlistItem
    let index: Int
    let totalCount: Int
    let onWatchTogether: () -> Void
    let onOpenSolo: () -> Void
    let onToggleWatched: () -> Void
    let onMoveToTop: () -> Void
    let onMoveUp: (() -> Void)?
    let onMoveDown: (() -> Void)?
    let onRemove: () -> Void
    @State private var hovering = false

    private var subtitle: String {
        if let watchedDate = item.watchedDate {
            return "\(item.resolvedService.displayName) · Watched \(watchedDate.formatted(.relative(presentation: .named)))"
        }
        return "\(item.resolvedService.displayName) · Added by \(item.addedByName) · \(item.addedDate.formatted(.relative(presentation: .named)))"
    }

    var body: some View {
        CardButton(action: onWatchTogether) {
            WideCard(
                title: item.title,
                subtitle: subtitle,
                artwork: item.artworkURL,
                service: item.resolvedService,
                progress: nil,
                watched: item.isWatched,
                showsWatchedBadge: false,
                width: nil
            )
        }
        .overlay(alignment: .topTrailing) {
            if item.isWatched || hovering {
                Button(action: onToggleWatched) {
                    Image(systemName: item.isWatched ? "checkmark.circle.fill" : "checkmark.circle")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, item.isWatched ? Color.accentColor : Color.black.opacity(0.45))
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                }
                .buttonStyle(.plain)
                .padding(8)
                .help(item.isWatched ? "Mark as To Watch" : "Mark as Watched")
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Watch Together", systemImage: "person.2.wave.2.fill", action: onWatchTogether)
            Button("Open Solo", systemImage: "arrow.up.right", action: onOpenSolo)
            if let url = URL(string: item.mediaUrl) {
                PlayOnDeviceMenu(title: item.title, url: url)
            }
            Divider()
            if !item.isWatched {
                if index > 0 {
                    Button("Move to Top", systemImage: "arrow.up.to.line", action: onMoveToTop)
                }
                if let onMoveUp {
                    Button("Move Earlier", systemImage: "arrow.up", action: onMoveUp)
                }
                if let onMoveDown {
                    Button("Move Later", systemImage: "arrow.down", action: onMoveDown)
                }
                Divider()
            }
            Button(item.isWatched ? "Mark as To Watch" : "Mark as Watched",
                   systemImage: item.isWatched ? "arrow.uturn.backward.circle" : "checkmark.circle",
                   action: onToggleWatched)
            Button("Copy Link", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.mediaUrl, forType: .string)
            }
            Divider()
            Button("Remove from List", systemImage: "trash", role: .destructive, action: onRemove)
        }
    }
}

/// Lightweight sheet for creating or joining a Shared Watchlist.
struct SharedWatchlistSheet: View {
    enum Mode { case create, join }
    let mode: Mode
    let shared: SharedWatchlistStore
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(mode == .create ? "New Shared Watchlist" : "Join Shared Watchlist")
                .font(.title3.weight(.semibold))
            Text(mode == .create
                 ? "Create a shared queue anyone you invite can add to anytime — then jump into a live Watch Room whenever you're ready."
                 : "Paste a 6-character invite code or Streamy list link.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField(mode == .create ? "e.g. Me & Bro, Weekend Movies" : "Invite code or link", text: $input)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit() }
            if let error = shared.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(mode == .create ? "Create" : "Join") { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || shared.isLoading)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func submit() {
        let val = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !val.isEmpty else { return }
        Task {
            let id = mode == .create ? await shared.create(name: val) : await shared.joinByCode(val)
            if id != nil { dismiss() }
        }
    }
}

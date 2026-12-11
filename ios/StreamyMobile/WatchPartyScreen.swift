import SwiftUI
import UIKit

/// Watch Party Companion & Inline YouTube Watch Party screen for iOS and iPadOS.
struct WatchPartyScreen: View {
    let workspace: MobileWorkspace
    private let store = WatchPartyStore.shared

    @State private var joinCode = ""
    @State private var showCreateSheet = false
    @State private var showMembersSheet = false
    @State private var showAddQueueSheet = false
    @State private var activeSection: PartySection = .chat
    @State private var chatDraft = ""
    @State private var copiedCode = false
    @State private var floatingReactions: [FloatingReaction] = []
    @State private var lastReactionID: String?

    private enum PartySection: String, CaseIterable, Identifiable {
        case chat = "Chat"
        case queue = "Queue"
        var id: String { rawValue }
    }

    private struct FloatingReaction: Identifiable {
        let id = UUID()
        let emoji: String
        let xFraction: CGFloat
    }

    private static let quickReactions = ["🔥", "😂", "😮", "👏", "❤️", "💀"]

    var body: some View {
        NavigationStack {
            Group {
                if StreamyAccount.shared.user == nil {
                    signedOutState
                } else if let party = store.party {
                    activePartyView(party)
                } else {
                    lobbyView
                }
            }
            .libraryCanvas()
            .navigationTitle(store.party?.displayName ?? "Watch Party")
            .navigationBarTitleDisplayMode(store.isInParty ? .inline : .large)
            .toolbar {
                if let party = store.party {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showMembersSheet = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "person.2.fill")
                                Text("\(max(1, store.members.count))")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                        .accessibilityLabel("Party Members and Settings")
                    }
                } else if StreamyAccount.shared.user != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showCreateSheet = true } label: {
                            Label("New Room", systemImage: "plus")
                        }
                    }
                }
            }
            .sheet(isPresented: $showCreateSheet) {
                CreatePartySheet(workspace: workspace, store: store)
            }
            .sheet(isPresented: $showMembersSheet) {
                if let party = store.party {
                    PartyMembersSheet(party: party, store: store)
                }
            }
            .sheet(isPresented: $showAddQueueSheet) {
                AddQueueItemSheet(workspace: workspace, store: store)
            }
            .onChange(of: store.messages.last?.id) { _, _ in
                guard let last = store.messages.last,
                      last.isReaction,
                      last.id != lastReactionID else { return }
                lastReactionID = last.id
                spawnReaction(last.body)
            }
            .task {
                if StreamyAccount.shared.user != nil {
                    store.startSavedRoomsSubscription()
                    await store.refreshSavedRooms()
                }
            }
        }
    }

    // MARK: - Signed Out

    private var signedOutState: some View {
        ContentUnavailableView {
            Label("Sign in for Watch Party", systemImage: "person.2.wave.2")
        } description: {
            Text("Watch YouTube together in sync or use your phone as a live remote, chat, and queue companion for desktop Watch Parties.")
        }
    }

    // MARK: - Lobby

    private var lobbyView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error = store.error {
                    errorBanner(error)
                }

                // Join by code card
                VStack(alignment: .leading, spacing: 12) {
                    Text("Join a Room")
                        .font(.headline)
                    HStack(spacing: 10) {
                        TextField("6-letter code", text: $joinCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced).weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .onChange(of: joinCode) { _, next in
                                let cleaned = String(next.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
                                if cleaned != next { joinCode = cleaned }
                            }

                        Button {
                            let code = joinCode
                            Task {
                                await store.joinParty(code: code)
                                if store.isInParty { joinCode = "" }
                            }
                        } label: {
                            if store.isBusy {
                                ProgressView().frame(width: 48)
                            } else {
                                Text("Join").fontWeight(.semibold).frame(minWidth: 56)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(joinCode.count != 6 || store.isBusy)
                    }
                }
                .padding(16)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                // Quick Create CTA
                Button {
                    showCreateSheet = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "play.tv.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Start a Watch Party")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text("Watch YouTube in sync or queue up shows with friends")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)

                // Saved & active rooms
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Your Rooms")
                            .font(.headline)
                        Spacer()
                        Button {
                            Task { await store.refreshSavedRooms() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline)
                        }
                        .buttonStyle(.borderless)
                    }

                    if store.savedRooms.isEmpty {
                        Text("Rooms you create or join appear here so you can jump back in anytime.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 12)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(store.savedRooms) { room in
                                savedRoomRow(room)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 16)
            .pageColumn()
        }
        .refreshable { await store.refreshSavedRooms() }
    }

    private func savedRoomRow(_ room: WatchPartySavedRoom) -> some View {
        Button {
            Task { await store.joinParty(code: room.code) }
        } label: {
            HStack(spacing: 12) {
                if let svc = room.resolvedService {
                    ServiceBadge(service: svc, size: 42)
                } else {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(width: 42, height: 42)
                        .overlay {
                            Image(systemName: "person.2.wave.2")
                                .foregroundStyle(Color.accentColor)
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(room.name.isEmpty ? (room.title.isEmpty ? "Watch Party" : room.title) : room.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if room.memberCount > 0 {
                            Circle().fill(.green).frame(width: 7, height: 7)
                        }
                    }
                    HStack(spacing: 8) {
                        Text(room.code)
                            .font(.caption.monospaced().weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("•")
                            .foregroundStyle(.tertiary)
                        Text("\(room.memberCount) live")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if room.queueCount > 0 {
                            Text("•")
                                .foregroundStyle(.tertiary)
                            Text("\(room.queueCount) queued")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                UIPasteboard.general.string = room.code
            } label: {
                Label("Copy Code (\(room.code))", systemImage: "doc.on.doc")
            }
            if room.isCreator {
                Button(role: .destructive) {
                    Task { await store.deleteRoom(code: room.code) }
                } label: {
                    Label("Delete Room", systemImage: "trash")
                }
            } else {
                Button(role: .destructive) {
                    Task { await store.forgetRoom(code: room.code) }
                } label: {
                    Label("Remove from List", systemImage: "xmark.circle")
                }
            }
        }
    }

    // MARK: - Active Room

    private func activePartyView(_ party: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            if let error = store.error {
                errorBanner(error)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }

            if store.isReconnecting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting to party…")
                        .font(.caption.weight(.medium))
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .background(.orange.opacity(0.18))
            }

            // Media stage (Inline YouTube or Companion Now Playing card)
            ZStack {
                if let ytID = YouTubePartyURL.videoID(from: party.mediaUrl) {
                    YouTubePartyPlayerView(videoID: ytID, store: store)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .background(Color.black)
                } else {
                    companionNowPlayingCard(party)
                }

                // Floating emoji reaction overlay
                GeometryReader { geo in
                    ForEach(floatingReactions) { item in
                        Text(item.emoji)
                            .font(.system(size: 32))
                            .position(x: geo.size.width * item.xFraction, y: geo.size.height * 0.72)
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.4).combined(with: .opacity),
                                removal: .move(edge: .top).combined(with: .opacity)
                            ))
                    }
                }
                .allowsHitTesting(false)
            }

            // Room code + Remote Controls + Reactions
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Button {
                        UIPasteboard.general.string = party.code
                        copiedCode = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedCode = false }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedCode ? "checkmark" : "doc.on.doc")
                            Text(copiedCode ? "Copied" : party.code)
                                .font(.caption.monospaced().weight(.semibold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    if let inviteURL = store.inviteURL {
                        ShareLink(item: inviteURL, subject: Text("Join my Streamy Watch Party"), message: Text("Join \(party.displayName) on Streamy (Code: \(party.code))")) {
                            Label("Invite", systemImage: "square.and.arrow.up")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.quaternary, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer()

                    if party.hasMedia && store.canControlPlayback {
                        remoteControls(party)
                    }
                }

                // Quick reaction bar
                HStack(spacing: 6) {
                    ForEach(Self.quickReactions, id: \.self) { emoji in
                        Button {
                            Task { _ = await store.sendMessage(emoji, kind: "reaction") }
                        } label: {
                            Text(emoji)
                                .font(.title3)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)

            // Segmented switcher: Chat | Queue
            Picker("Section", selection: $activeSection) {
                Text("Chat").tag(PartySection.chat)
                Text("Queue (\(store.queue.count))").tag(PartySection.queue)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if activeSection == .chat {
                chatSection
            } else {
                queueSection(party)
            }
        }
    }

    private func companionNowPlayingCard(_ party: WatchPartyRoom) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let pos = store.expectedPositionSec(at: ctx.date)
            HStack(spacing: 12) {
                if let poster = party.posterUrl, let url = URL(string: poster) {
                    ContentArtwork(url: url, service: party.resolvedService)
                        .frame(width: 60, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if let svc = party.resolvedService {
                    ServiceBadge(service: svc, size: 52)
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(0.18))
                        .frame(width: 56, height: 56)
                        .overlay {
                            Image(systemName: "tv")
                                .font(.title2)
                                .foregroundStyle(Color.accentColor)
                        }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(party.hasMedia ? (party.title.isEmpty ? "Now Playing" : party.title) : "Queue is empty")
                        .font(.headline)
                        .lineLimit(2)

                    if party.hasMedia {
                        HStack(spacing: 6) {
                            Image(systemName: party.isPlaying ? "play.fill" : "pause.fill")
                                .font(.caption2)
                                .foregroundStyle(party.isPlaying ? .green : .secondary)
                            Text(Self.formatTime(pos))
                                .font(.caption.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                            if let svc = party.resolvedService {
                                Text("• \(svc.displayName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("Companion mode — control playback or open in app")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("Add a YouTube link to watch in sync right here, or open a show on desktop.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 4)

                if party.hasMedia, let url = URL(string: party.mediaUrl) {
                    Button {
                        NativePlayback.open(url)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.title3)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Open in Streaming App")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial)
        }
    }

    private func remoteControls(_ party: WatchPartyRoom) -> some View {
        HStack(spacing: 4) {
            Button {
                let target = max(0, store.expectedPositionSec() - 10)
                Task { _ = await store.syncPlayback(isPlaying: party.isPlaying, positionSec: target, playbackRate: party.playbackRate) }
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.bordered)

            Button {
                let target = store.expectedPositionSec()
                Task { _ = await store.syncPlayback(isPlaying: !party.isPlaying, positionSec: target, playbackRate: party.playbackRate) }
            } label: {
                Image(systemName: party.isPlaying ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 36, height: 32)
            }
            .buttonStyle(.borderedProminent)

            Button {
                let target = store.expectedPositionSec() + 10
                Task { _ = await store.syncPlayback(isPlaying: party.isPlaying, positionSec: target, playbackRate: party.playbackRate) }
            } label: {
                Image(systemName: "goforward.10")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.bordered)

            if store.hasNextInQueue {
                Button {
                    Task { await store.advanceQueue(fromItemId: party.currentQueueItemId) }
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    // MARK: - Chat

    private var chatSection: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if store.messages.isEmpty {
                            Text("Say hi or send a reaction to the room.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 28)
                        } else {
                            ForEach(store.messages) { msg in
                                messageRow(msg)
                                    .id(msg.id)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .onChange(of: store.messages.count) { _, _ in
                    if let lastID = store.messages.last?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                TextField("Message the party…", text: $chatDraft)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.quaternary, in: Capsule())
                    .submitLabel(.send)
                    .onSubmit { sendChat() }

                Button { sendChat() } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(chatDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }

    private func messageRow(_ msg: WatchPartyMessage) -> some View {
        Group {
            if msg.isSystem {
                Text(msg.body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 2)
            } else if msg.isReaction {
                HStack(spacing: 6) {
                    Text(msg.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(msg.body)
                        .font(.title3)
                }
                .padding(.vertical, 1)
            } else {
                let isMe = msg.subject == StreamyAccount.shared.user?.id
                VStack(alignment: isMe ? .trailing : .leading, spacing: 2) {
                    Text(msg.displayName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(msg.body)
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(isMe ? Color.accentColor : Color(uiColor: .secondarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(isMe ? .white : .primary)
                }
                .frame(maxWidth: .infinity, alignment: isMe ? .trailing : .leading)
            }
        }
    }

    // MARK: - Queue

    private func queueSection(_ party: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(store.queue.count) \(store.queue.count == 1 ? "item" : "items")")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showAddQueueSheet = true
                } label: {
                    Label("Add Video", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            if store.queue.isEmpty {
                ContentUnavailableView {
                    Label("Queue is empty", systemImage: "list.bullet.rectangle")
                } description: {
                    Text("Add a YouTube link or pick from your Watchlist.")
                } actions: {
                    Button("Add Video") { showAddQueueSheet = true }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    ForEach(Array(store.queue.enumerated()), id: \.element.id) { index, item in
                        let isCurrent = item.id == party.currentQueueItemId
                        HStack(spacing: 10) {
                            if let svc = item.resolvedService {
                                ServiceBadge(service: svc, size: 36)
                            } else {
                                Image(systemName: "play.rectangle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 36, height: 36)
                            }

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    if isCurrent {
                                        Text("PLAYING")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(item.title)
                                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                        .lineLimit(1)
                                }
                                Text("Added by \(item.addedByName)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Spacer()

                            if !isCurrent {
                                Button {
                                    Task { await store.playQueueItem(item.id) }
                                } label: {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title3)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                Task { await store.removeFromQueue(item.id) }
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                Task { await store.playQueueItem(item.id) }
                            } label: {
                                Label("Play Now", systemImage: "play.fill")
                            }
                            if index > 0 {
                                Button {
                                    Task { await store.moveQueueItem(id: item.id, offset: -1) }
                                } label: {
                                    Label("Move Up", systemImage: "arrow.up")
                                }
                            }
                            if index + 1 < store.queue.count {
                                Button {
                                    Task { await store.moveQueueItem(id: item.id, offset: 1) }
                                } label: {
                                    Label("Move Down", systemImage: "arrow.down")
                                }
                            }
                            Button(role: .destructive) {
                                Task { await store.removeFromQueue(item.id) }
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    // MARK: - Helpers

    private func sendChat() {
        let trimmed = chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        chatDraft = ""
        Task { _ = await store.sendMessage(trimmed, kind: "chat") }
    }

    private func spawnReaction(_ emoji: String) {
        let item = FloatingReaction(emoji: emoji, xFraction: CGFloat.random(in: 0.18...0.82))
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
            floatingReactions.append(item)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeOut(duration: 0.45)) {
                floatingReactions.removeAll { $0.id == item.id }
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
            Spacer()
        }
        .padding(10)
        .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - Create Room Sheet

private struct CreatePartySheet: View {
    let workspace: MobileWorkspace
    let store: WatchPartyStore
    @Environment(\.dismiss) private var dismiss

    @State private var roomName = ""
    @State private var urlInput = ""
    @State private var titleInput = ""
    @State private var allowEveryone = true

    var body: some View {
        NavigationStack {
            Form {
                Section("Room Details") {
                    TextField("Room name (optional)", text: $roomName)
                    Toggle("Allow everyone to control playback", isOn: $allowEveryone)
                }

                Section("Start with a YouTube or Streaming Link (optional)") {
                    TextField("https://youtube.com/watch?v=...", text: $urlInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        TextField("Title (optional)", text: $titleInput)
                    }
                }

                let ytFavorites = workspace.favorites.items.filter { $0.service == .youtube }.prefix(6)
                if !ytFavorites.isEmpty {
                    Section("Or Pick a YouTube Video from Watchlist") {
                        ForEach(Array(ytFavorites)) { fav in
                            Button {
                                urlInput = fav.url.absoluteString
                                titleInput = fav.displayTitle
                            } label: {
                                HStack {
                                    ServiceBadge(service: fav.service, size: 28)
                                    Text(fav.displayTitle)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer()
                                    if urlInput == fav.url.absoluteString {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Watch Party")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        Task {
                            let trimmedURL = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            let mediaURL = URL(string: trimmedURL)
                            let svc = mediaURL.flatMap { url in StreamingService.allCases.first { $0.owns(host: url.host ?? "") } }
                            let title = titleInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            await store.createParty(
                                name: roomName.trimmingCharacters(in: .whitespacesAndNewlines),
                                title: title.isEmpty ? (svc?.displayName ?? "") : title,
                                mediaUrl: trimmedURL,
                                service: svc,
                                allowParticipantControl: allowEveryone
                            )
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Members & Room Settings Sheet

private struct PartyMembersSheet: View {
    let party: WatchPartyRoom
    let store: WatchPartyStore
    @Environment(\.dismiss) private var dismiss

    @State private var renameDraft: String

    init(party: WatchPartyRoom, store: WatchPartyStore) {
        self.party = party
        self.store = store
        _renameDraft = State(initialValue: party.displayName)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Members (\(store.members.count))") {
                    ForEach(store.members) { member in
                        HStack(spacing: 10) {
                            Image(systemName: member.platformSymbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(member.displayName)
                                        .font(.subheadline.weight(.medium))
                                    if member.isHost {
                                        Text("HOST")
                                            .font(.caption2.weight(.bold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                Text(member.platform.uppercased())
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if member.voiceJoined {
                                Image(systemName: member.voiceMuted ? "mic.slash.fill" : "mic.fill")
                                    .font(.caption)
                                    .foregroundStyle(member.voiceMuted ? Color.secondary : Color.green)
                            }
                        }
                    }
                }

                if store.isHost || store.isRoomCreator {
                    Section("Rename Room") {
                        HStack {
                            TextField("Room name", text: $renameDraft)
                            Button("Save") {
                                Task { await store.renameRoom(renameDraft) }
                            }
                            .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }

                Section {
                    Button {
                        Task {
                            await store.leaveParty()
                            dismiss()
                        }
                    } label: {
                        Label("Leave Room", systemImage: "rectangle.portrait.and.arrow.right")
                    }

                    if store.isHost || store.isRoomCreator {
                        Button(role: .destructive) {
                            Task {
                                await store.endParty()
                                dismiss()
                            }
                        } label: {
                            Label("End Room for Everyone", systemImage: "xmark.octagon.fill")
                        }
                    }
                }
            }
            .navigationTitle("Room Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Add Queue Item Sheet

private struct AddQueueItemSheet: View {
    let workspace: MobileWorkspace
    let store: WatchPartyStore
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput = ""
    @State private var titleInput = ""
    @State private var playNow = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Paste Link") {
                    TextField("https://youtube.com/watch?v=...", text: $urlInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Title (optional)", text: $titleInput)
                    Toggle("Play immediately", isOn: $playNow)
                }

                if !workspace.favorites.items.isEmpty {
                    Section("From Your Watchlist") {
                        ForEach(workspace.favorites.items.prefix(15)) { fav in
                            Button {
                                Task {
                                    await store.addToQueue(
                                        title: fav.displayTitle,
                                        mediaUrl: fav.url.absoluteString,
                                        service: fav.service,
                                        posterUrl: fav.artwork?.absoluteString,
                                        playNow: playNow
                                    )
                                    dismiss()
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    ServiceBadge(service: fav.service, size: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(fav.displayTitle)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(fav.service.displayName)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "plus.circle")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Add to Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        Task {
                            let raw = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard let url = URL(string: raw) else { return }
                            let svc = StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
                            let title = titleInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            await store.addToQueue(
                                title: title.isEmpty ? (svc?.displayName ?? url.host ?? "Video") : title,
                                mediaUrl: url.absoluteString,
                                service: svc,
                                playNow: playNow
                            )
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(URL(string: urlInput.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.hasPrefix("http") != true)
                }
            }
        }
    }
}

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Platform-agnostic Watch Party UI shared by macOS and iOS.
/// Persistent rooms, a shared multi-platform queue, synced playback, live chat with reactions, and WebRTC voice.
struct WatchPartyView: View {
    @Bindable var store: WatchPartyStore
    var currentTitle: String = ""
    var currentURL: URL? = nil
    var currentService: StreamingService? = nil
    var currentPosition: Double = 0
    var currentPlaying: Bool = false
    var onClose: (() -> Void)? = nil

    private enum RoomTab: Hashable { case queue, chat }

    // Lobby
    @State private var joinCode = ""
    @State private var roomName = ""
    @State private var startWithVideo = false
    @State private var createTitle = ""
    @State private var createURL = ""
    @State private var roomPendingDelete: WatchPartySavedRoom?

    // Room
    @State private var tab: RoomTab = .queue
    @State private var addURL = ""
    @State private var addTitle = ""
    @State private var addingToQueue = false
    @State private var chatText = ""
    @State private var sendingChat = false
    @State private var chatPinnedToBottom = true
    @State private var copiedLink = false
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDeleteActiveRoom = false
    @FocusState private var addURLFocused: Bool

    @Environment(\.dismiss) private var dismiss

    private let reactions = ["🔥", "😂", "😱", "👏", "❤️"]

    private struct ChatScrollGeometry: Equatable {
        var contentHeight: CGFloat
        var isAtBottom: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let party = store.party {
                activePartyBody(party)
            } else {
                lobbyBody
            }
        }
        .onAppear {
            if let pending = store.pendingJoinCode, joinCode.isEmpty { joinCode = pending }
            prefillCreateVideo()
        }
        .onChange(of: currentURL) { _, _ in prefillCreateVideo(force: true) }
    }

    private func prefillCreateVideo(force: Bool = false) {
        if force || createTitle.isEmpty { createTitle = currentTitle }
        if force || createURL.isEmpty { createURL = currentURL?.absoluteString ?? "" }
        if currentURL != nil, !force { startWithVideo = true }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.wave.2.fill")
                .foregroundStyle(Color.accentColor)
            if let party = store.party {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(party.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Button {
                            renameText = party.displayName
                            renaming = true
                        } label: {
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help("Rename room")
                        .accessibilityLabel("Rename room")
                        .popover(isPresented: $renaming, arrowEdge: .bottom) { renamePopover }
                    }
                    codeBadge(party.code)
                }
            } else {
                Text("Watch Party").font(.headline)
            }
            Spacer(minLength: 6)
            if let invite = store.inviteURL, store.party?.isActive == true {
                Button {
                    copyToClipboard(invite.absoluteString)
                    copiedLink = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedLink = false
                    }
                } label: {
                    Label(copiedLink ? "Copied" : "Copy Link", systemImage: copiedLink ? "checkmark" : "link")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button {
                if let onClose { onClose() } else { dismiss() }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Watch Party")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var renamePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename Room").font(.subheadline.weight(.semibold))
            TextField("Room name", text: $renameText)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 220)
                .onSubmit(commitRename)
            HStack {
                Spacer()
                Button("Cancel") { renaming = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: commitRename)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .controlSize(.small)
        }
        .padding(14)
        #if os(iOS)
        .presentationCompactAdaptation(.popover)
        #endif
    }

    private func commitRename() {
        let name = renameText
        renaming = false
        Task { await store.renameRoom(name) }
    }

    // MARK: - Lobby

    private var lobbyBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if StreamyAccount.shared.user == nil {
                    Label("Sign in to your Streamy account to host or join a Watch Party.", systemImage: "person.crop.circle.badge.exclamationmark")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if let code = store.disconnectedCode {
                    HStack {
                        Text("Disconnected from room \(code).")
                            .font(.callout)
                        Spacer()
                        Button("Rejoin") { Task { await store.joinParty(code: code) } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    .padding(12)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if let err = store.error {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                if !store.savedRooms.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle("Your Rooms")
                        ForEach(store.savedRooms) { room in
                            savedRoomRow(room)
                        }
                    }
                }

                joinSection
                createSection
            }
            .padding(16)
        }
        .task { await store.refreshSavedRooms() }
        .alert(
            "Delete “\(roomPendingDelete?.name ?? "room")”?",
            isPresented: Binding(get: { roomPendingDelete != nil }, set: { if !$0 { roomPendingDelete = nil } }),
            presenting: roomPendingDelete
        ) { room in
            Button("Delete Room", role: .destructive) { Task { await store.deleteRoom(code: room.code) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The room, its queue and chat are removed for everyone. This can’t be undone.")
        }
    }

    private func savedRoomRow(_ room: WatchPartySavedRoom) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(room.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                codeBadge(room.code)
                Spacer(minLength: 4)
                Menu {
                    Button {
                        copyToClipboard("\(WatchPartyStore.webOrigin)/party/\(room.code)")
                    } label: { Label("Copy Invite Link", systemImage: "link") }
                    Button {
                        Task { await store.forgetRoom(code: room.code) }
                    } label: { Label("Remove from My Rooms", systemImage: "minus.circle") }
                    if room.isCreator {
                        Divider()
                        Button(role: .destructive) {
                            roomPendingDelete = room
                        } label: { Label("Delete Room", systemImage: "trash") }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More actions for \(room.name)")

                Button("Enter") { Task { await store.joinParty(code: room.code) } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(store.isBusy)
            }

            Text(room.mediaUrl.isEmpty ? "Empty queue — add a video" : room.title)
                .font(.callout)
                .foregroundStyle(room.mediaUrl.isEmpty ? .tertiary : .secondary)
                .lineLimit(1)

            HStack(spacing: 6) {
                if let service = room.resolvedService { serviceBadge(service) }
                pill {
                    Circle()
                        .fill(room.memberCount > 0 ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 6, height: 6)
                    Text(room.memberCount > 0 ? "\(room.memberCount) watching" : "Nobody here")
                }
                if room.queueCount > 0 {
                    pill {
                        Image(systemName: "list.bullet")
                        Text("\(room.queueCount) queued")
                    }
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var joinSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Join with Code")
            HStack(spacing: 8) {
                TextField("ABCDEF", text: $joinCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
                    #if os(iOS)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    #endif
                    .onChange(of: joinCode) { _, value in
                        let cleaned = String(value.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6))
                        if cleaned != value { joinCode = cleaned }
                    }
                    .onSubmit(join)
                Button("Join", action: join)
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || joinCode.count < 6)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private func join() {
        guard joinCode.count == 6 else { return }
        Task { await store.joinParty(code: joinCode) }
    }

    private var createSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Create Persistent Room")
            Text("Rooms stay saved with their queue, so your group can come back anytime from Mac, iPhone, iPad or the web.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Room name, e.g. Friday Movie Night", text: $roomName)
                .textFieldStyle(.roundedBorder)

            Toggle(isOn: $startWithVideo.animation(.snappy)) {
                Text(currentURL != nil ? "Start with the current video" : "Start with a video")
                    .font(.callout)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if startWithVideo {
                VStack(spacing: 8) {
                    TextField("Title (optional)", text: $createTitle)
                        .textFieldStyle(.roundedBorder)
                    urlField("Any video link — YouTube, Netflix, Prime…", text: $createURL)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                Text("The room starts with an empty queue — add videos once you’re inside.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button(action: createRoom) {
                HStack {
                    if store.isBusy { ProgressView().controlSize(.small) }
                    Text("Create Room")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isBusy || (startWithVideo && trimmed(createURL).isEmpty))
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private func createRoom() {
        let name = trimmed(roomName).isEmpty ? "Watch Party" : trimmed(roomName)
        let url = startWithVideo ? trimmed(createURL) : ""
        let usesCurrent = !url.isEmpty && url == currentURL?.absoluteString
        Task {
            await store.createParty(
                name: name,
                title: url.isEmpty ? "" : trimmed(createTitle),
                mediaUrl: url,
                service: usesCurrent ? currentService : nil,
                positionSec: usesCurrent ? currentPosition : 0,
                isPlaying: usesCurrent && currentPlaying
            )
            if store.party != nil { roomName = "" }
        }
    }

    // MARK: - Active Room

    private func activePartyBody(_ party: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            if !party.isActive {
                HStack {
                    Label("This room is no longer available.", systemImage: "flag.checkered")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button("Leave") { Task { await store.leaveParty() } }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(12)
                .background(.red.opacity(0.14))
                Divider()
            }

            playerBar(party)
            Divider()

            if party.isActive {
                voiceBar
                Divider()
            }

            membersStrip
            Divider()

            Picker("Section", selection: $tab) {
                Text("Queue (\(store.queue.count))").tag(RoomTab.queue)
                Text(chatTabLabel).tag(RoomTab.chat)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Group {
                switch tab {
                case .queue: queueTab(party)
                case .chat: chatTab(party)
                }
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .top) {
                if let banner = store.queueBanner {
                    Label(banner, systemImage: "list.bullet.rectangle")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator))
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: store.queueBanner)

            Divider()
            roomFooter(party)
        }
        .alert("Delete “\(party.displayName)”?", isPresented: $confirmDeleteActiveRoom) {
            Button("Delete Room", role: .destructive) { Task { await store.deleteRoom(code: party.code) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Everyone is removed and the room, its queue and chat are gone for good. This can’t be undone.")
        }
    }

    private var chatTabLabel: String {
        let count = store.messages.filter { !$0.isSystem }.count
        return count > 0 ? "Chat (\(count))" : "Chat"
    }

    // MARK: Player bar

    private func playerBar(_ party: WatchPartyRoom) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if party.isActive, let currentURL, !store.matchesPartyMedia(currentURL) {
                currentPageBanner(currentURL)
            }

            if party.hasMedia {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(party.title).font(.headline).lineLimit(1)
                        HStack(spacing: 6) {
                            if let service = party.resolvedService { serviceBadge(service) }
                            Text(URL(string: party.mediaUrl)?.host ?? party.mediaUrl)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if party.resolvedService != nil {
                        Button("Open Player") { store.openPartyMediaInPlayer() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!party.isActive)
                    } else if let webURL = store.inviteURL {
                        Link("Open on Web", destination: webURL)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                if party.resolvedService == nil && party.isActive {
                    Text("This video plays on Streamy Web. Open it there to watch in sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                playbackControls(party)
            } else {
                emptyPlayerCard
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35))
    }

    private func currentPageBanner(_ url: URL) -> some View {
        let title = currentTitle.isEmpty ? (url.host ?? "Current page") : currentTitle
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "play.tv.fill").foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Button {
                    Task { await store.addToQueue(title: title, mediaUrl: url.absoluteString, service: currentService, playNow: false) }
                } label: { Label("Add to Queue", systemImage: "text.badge.plus") }
                .buttonStyle(.bordered)
                Button {
                    Task { await store.addToQueue(title: title, mediaUrl: url.absoluteString, service: currentService, playNow: true) }
                } label: { Label("Play Now", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyPlayerCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "film.stack")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 4) {
                Text("Nothing playing yet").font(.headline)
                Text("Paste any link — YouTube, Netflix, Prime, JioHotstar or the web — and it plays for everyone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    tab = .queue
                    addURLFocused = true
                } label: { Label("Add a Video", systemImage: "plus") }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
    }

    private func playbackControls(_ party: WatchPartyRoom) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(spacing: 10) {
                Button {
                    sync(party, playing: !party.isPlaying, position: store.expectedPositionSec(at: ctx.date))
                } label: {
                    Image(systemName: party.isPlaying ? "pause.fill" : "play.fill")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(party.isPlaying ? "Pause party playback" : "Play party playback")

                Button {
                    sync(party, playing: party.isPlaying, position: max(0, store.expectedPositionSec(at: ctx.date) - 10))
                } label: { Image(systemName: "gobackward.10") }
                .buttonStyle(.bordered)
                .accessibilityLabel("Seek back 10 seconds")

                Button {
                    sync(party, playing: party.isPlaying, position: store.expectedPositionSec(at: ctx.date) + 10)
                } label: { Image(systemName: "goforward.10") }
                .buttonStyle(.bordered)
                .accessibilityLabel("Seek forward 10 seconds")

                Text(formatTime(store.expectedPositionSec(at: ctx.date)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)

                if store.hasNextInQueue {
                    Button {
                        Task { await store.advanceQueue(fromItemId: party.currentQueueItemId) }
                    } label: { Label("Next", systemImage: "forward.end.fill") }
                    .buttonStyle(.bordered)
                    .help(store.nextQueueItem.map { "Up next: \($0.title)" } ?? "Play next in queue")
                }
            }
            .disabled(!store.canControlPlayback)
        }
    }

    private func sync(_ party: WatchPartyRoom, playing: Bool, position: Double) {
        Task {
            await store.syncPlayback(
                isPlaying: playing,
                positionSec: position,
                playbackRate: party.playbackRate,
                baseVersion: party.stateVersion,
                applyLocally: true
            )
        }
    }

    // MARK: Members

    private var membersStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(store.members) { member in
                    let speaking = store.voice.speakingPeers.contains(member.peerId)
                    HStack(spacing: 5) {
                        Image(systemName: member.platformSymbol)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(member.displayName)
                            .font(.caption.weight(member.isHost ? .semibold : .regular))
                            .lineLimit(1)
                        if member.voiceJoined {
                            Image(systemName: member.voiceMuted ? "mic.slash.fill" : "mic.fill")
                                .font(.caption2)
                                .foregroundStyle(member.voiceMuted ? .red : (speaking ? .green : .secondary))
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(speaking ? Color.green.opacity(0.2) : Color.secondary.opacity(0.14)))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    // MARK: Queue tab

    private func queueTab(_ party: WatchPartyRoom) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                addVideoBar(party)

                if store.queue.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                        Text("The queue is empty")
                            .font(.callout.weight(.medium))
                        Text("Anyone in the room can add videos from any platform.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    LazyVStack(spacing: 6) {
                        ForEach(Array(store.queue.enumerated()), id: \.element.id) { index, item in
                            queueRow(item, index: index, party: party)
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func addVideoBar(_ party: WatchPartyRoom) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            urlField("Paste a video link from any platform", text: $addURL)
                .focused($addURLFocused)
                .onSubmit { addVideo(playNow: false) }
            TextField("Title (optional)", text: $addTitle)
                .textFieldStyle(.roundedBorder)
                .onSubmit { addVideo(playNow: false) }
            HStack(spacing: 6) {
                if let currentURL, !store.queue.contains(where: { $0.mediaUrl == currentURL.absoluteString }) {
                    Button {
                        Task {
                            await store.addToQueue(
                                title: currentTitle.isEmpty ? (currentURL.host ?? "") : currentTitle,
                                mediaUrl: currentURL.absoluteString,
                                service: currentService
                            )
                        }
                    } label: { Label("Add Current Page", systemImage: "rectangle.badge.plus") }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
                Button { addVideo(playNow: false) } label: {
                    HStack(spacing: 4) {
                        if addingToQueue { ProgressView().controlSize(.mini) }
                        Label("Add", systemImage: "plus")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(addingToQueue || trimmed(addURL).isEmpty)
            }
            .controlSize(.small)
            .disabled(!party.isActive)
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private func addVideo(playNow: Bool) {
        let url = trimmed(addURL)
        guard !url.isEmpty, !addingToQueue else { return }
        addingToQueue = true
        Task {
            defer { addingToQueue = false }
            if await store.addToQueue(title: addTitle, mediaUrl: url, playNow: playNow) {
                addURL = ""
                addTitle = ""
            }
        }
    }

    private func queueRow(_ item: WatchPartyQueueItem, index: Int, party: WatchPartyRoom) -> some View {
        let isCurrent = item.id == party.currentQueueItemId
        let service = item.resolvedService
        return HStack(spacing: 10) {
            Image(systemName: service?.symbolName ?? "link")
                .font(.callout)
                .foregroundStyle(service?.accentColor ?? .secondary)
                .frame(width: 30, height: 30)
                .background((service?.accentColor ?? .secondary).opacity(0.14), in: RoundedRectangle(cornerRadius: 7))

            VStack(alignment: .leading, spacing: 2) {
                if isCurrent {
                    Label("Now Playing", systemImage: "waveform")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
                Text(item.title)
                    .font(.callout.weight(isCurrent ? .semibold : .regular))
                    .lineLimit(2)
                Text([service?.displayName, "Added by \(item.addedByName)"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)

            HStack(spacing: 2) {
                if !isCurrent {
                    iconButton("play.fill", label: "Play now") { await store.playQueueItem(item.id) }
                }
                iconButton("chevron.up", label: "Move up") { await store.moveQueueItem(id: item.id, offset: -1) }
                    .disabled(index == 0)
                iconButton("chevron.down", label: "Move down") { await store.moveQueueItem(id: item.id, offset: 1) }
                    .disabled(index == store.queue.count - 1)
                iconButton("xmark", label: "Remove from queue") { await store.removeFromQueue(item.id) }
            }
            .disabled(!party.isActive)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.07))
        )
        .overlay {
            if isCurrent { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.35)) }
        }
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture(count: 2) {
            if !isCurrent { Task { await store.playQueueItem(item.id) } }
        }
        .contextMenu {
            if !isCurrent {
                Button { Task { await store.playQueueItem(item.id) } } label: { Label("Play Now", systemImage: "play.fill") }
            }
            Button { Task { await store.moveQueueItem(id: item.id, offset: -1) } } label: { Label("Move Up", systemImage: "chevron.up") }
                .disabled(index == 0)
            Button { Task { await store.moveQueueItem(id: item.id, offset: 1) } } label: { Label("Move Down", systemImage: "chevron.down") }
                .disabled(index == store.queue.count - 1)
            Button { copyToClipboard(item.mediaUrl) } label: { Label("Copy Link", systemImage: "link") }
            Divider()
            Button(role: .destructive) { Task { await store.removeFromQueue(item.id) } } label: { Label("Remove", systemImage: "trash") }
        }
    }

    private func iconButton(_ symbol: String, label: String, action: @escaping () async -> Void) -> some View {
        Button { Task { await action() } } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: Chat tab

    private func chatTab(_ party: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if store.messages.isEmpty {
                            Text("Say hi — messages and reactions show up here for everyone.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                        ForEach(store.messages) { msg in
                            chatRow(msg).id(msg.id)
                        }
                    }
                    .padding(12)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollGeometryChange(for: ChatScrollGeometry.self) { geometry in
                    ChatScrollGeometry(
                        contentHeight: geometry.contentSize.height,
                        isAtBottom: geometry.contentSize.height - geometry.visibleRect.maxY <= 24
                    )
                } action: { old, new in
                    // Incoming rows can increase content height before the scroll-to-bottom runs.
                    if new.isAtBottom || old.contentHeight == new.contentHeight {
                        chatPinnedToBottom = new.isAtBottom
                    }
                }
                .onAppear {
                    chatPinnedToBottom = true
                    if let lastId = store.messages.last?.id { proxy.scrollTo(lastId, anchor: .bottom) }
                }
                .onChange(of: store.messages.last?.id) { _, lastId in
                    if chatPinnedToBottom, let lastId { proxy.scrollTo(lastId, anchor: .bottom) }
                }
            }

            Divider()

            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(reactions, id: \.self) { emoji in
                        Button(emoji) { Task { await store.sendMessage(emoji, kind: "reaction") } }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    TextField("Message the room…", text: $chatText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(sendChat)
                    Button("Send", action: sendChat)
                        .buttonStyle(.borderedProminent)
                        .disabled(sendingChat || trimmed(chatText).isEmpty)
                }
            }
            .disabled(!party.isActive)
            .padding(12)
        }
    }

    @ViewBuilder
    private func chatRow(_ msg: WatchPartyMessage) -> some View {
        if msg.isSystem {
            Text(msg.body)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 2)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(msg.displayName).font(.caption.weight(.semibold))
                    Text(msg.platform.uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Text(msg.body)
                    .font(msg.isReaction ? .title3 : .callout)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: Footer

    private func roomFooter(_ party: WatchPartyRoom) -> some View {
        HStack(spacing: 8) {
            Button(role: .destructive) {
                Task { await store.leaveParty() }
            } label: { Label("Leave Room", systemImage: "rectangle.portrait.and.arrow.right") }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Leave for now — the room stays in Your Rooms so you can rejoin anytime.")
            Text("Stays saved — rejoin anytime")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if store.isRoomCreator {
                Menu {
                    Button(role: .destructive) {
                        confirmDeleteActiveRoom = true
                    } label: { Label("Delete Room…", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.button)
                .buttonStyle(.borderless)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Room options")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: Voice

    private var voiceBar: some View {
        HStack(spacing: 10) {
            if store.voice.isJoined {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Voice Connected", systemImage: "waveform")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    if let err = store.voice.error {
                        Text(err).font(.caption2).foregroundStyle(.orange).lineLimit(1)
                    }
                }
                Spacer()
                Button {
                    Task { await store.toggleMute() }
                } label: {
                    Image(systemName: store.voice.isMuted ? "mic.slash.fill" : "mic.fill")
                }
                .buttonStyle(.bordered)
                .tint(store.voice.isMuted ? .red : .accentColor)
                .controlSize(.small)
                .accessibilityLabel(store.voice.isMuted ? "Unmute microphone" : "Mute microphone")

                Button("Leave Voice", role: .destructive) { Task { await store.leaveVoice() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if store.voice.isJoining {
                ProgressView().controlSize(.small)
                Text("Connecting voice…").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { Task { await store.leaveVoice() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Label("Voice Call", systemImage: "phone.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let err = store.voice.error {
                    Text(err).font(.caption2).foregroundStyle(.red).lineLimit(1)
                }
                Spacer()
                Button("Join Voice") { Task { await store.joinVoice() } }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Building blocks

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.subheadline.weight(.semibold))
    }

    private func codeBadge(_ code: String) -> some View {
        Text(code)
            .font(.caption2.monospaced().weight(.semibold))
            .tracking(1)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel("Room code \(code)")
    }

    private func serviceBadge(_ service: StreamingService) -> some View {
        pill {
            Image(systemName: service.symbolName)
            Text(service.displayName)
        }
        .foregroundStyle(service.accentColor)
    }

    private func pill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 4, content: content)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.secondary.opacity(0.12)))
    }

    private func urlField(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder)
            #if os(iOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            #endif
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendChat() {
        let draft = chatText
        guard !sendingChat, !trimmed(draft).isEmpty else { return }
        sendingChat = true
        Task {
            defer { sendingChat = false }
            if await store.sendMessage(draft), chatText == draft { chatText = "" }
        }
    }

    private func copyToClipboard(_ value: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #else
        UIPasteboard.general.string = value
        #endif
    }

    private func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

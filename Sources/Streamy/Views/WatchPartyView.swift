import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Platform-agnostic Watch Party UI shared by macOS and iOS.
/// Supports creating/joining rooms, synced playback controls, live chat with reactions, and WebRTC voice calls.
struct WatchPartyView: View {
    @Bindable var store: WatchPartyStore
    var currentTitle: String = ""
    var currentURL: URL? = nil
    var currentService: StreamingService? = nil
    var currentPosition: Double = 0
    var currentPlaying: Bool = false
    var onClose: (() -> Void)? = nil

    @State private var joinCode = ""
    @State private var createTitle = ""
    @State private var createURL = ""
    @State private var chatText = ""
    @State private var sendingChat = false
    @State private var chatPinnedToBottom = true
    @State private var copiedLink = false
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
            if createTitle.isEmpty { createTitle = currentTitle }
            if createURL.isEmpty, let currentURL { createURL = currentURL.absoluteString }
        }
        .onChange(of: currentURL) { _, nextURL in
            if let nextURL {
                createURL = nextURL.absoluteString
                if !currentTitle.isEmpty { createTitle = currentTitle }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.wave.2.fill")
                .foregroundStyle(Color.accentColor)
            Text(store.party.map { "Watch Party · \($0.code)" } ?? "Watch Party")
                .font(.headline)
            Spacer()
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
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Watch Party")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
                        Text("Disconnected from party \(code).")
                            .font(.callout)
                        Spacer()
                        Button("Rejoin") {
                            Task { await store.joinParty(code: code) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(12)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if let err = store.error {
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                // Join existing party
                VStack(alignment: .leading, spacing: 10) {
                    Text("Join a Party").font(.subheadline.weight(.semibold))
                    HStack(spacing: 8) {
                        TextField("6-letter code", text: $joinCode)
                            .textFieldStyle(.roundedBorder)
                            .font(.body.monospaced())
                            #if os(iOS)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            #endif
                        Button("Join") {
                            Task { await store.joinParty(code: joinCode) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isBusy || joinCode.trimmingCharacters(in: .whitespaces).count < 6)
                    }
                }
                .padding(14)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))

                // Start a new party
                VStack(alignment: .leading, spacing: 10) {
                    Text("Start a Watch Party").font(.subheadline.weight(.semibold))
                    Text("Play the same title together across Mac, iPhone, iPad, and Streamy Web with synced playback, chat, and voice.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Title", text: $createTitle)
                        .textFieldStyle(.roundedBorder)
                    TextField("Video or streaming URL (YouTube, Netflix, Prime…)", text: $createURL)
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    Button {
                        Task {
                            await store.createParty(
                                title: createTitle.isEmpty ? "Watch Party" : createTitle,
                                mediaUrl: createURL.trimmingCharacters(in: .whitespacesAndNewlines),
                                service: currentService,
                                positionSec: currentPosition,
                                isPlaying: currentPlaying
                            )
                        }
                    } label: {
                        HStack {
                            if store.isBusy { ProgressView().controlSize(.small) }
                            Text("Create Room")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy || createURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(14)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            }
            .padding(16)
        }
    }

    // MARK: - Active Party

    private func activePartyBody(_ party: WatchPartyRoom) -> some View {
        VStack(spacing: 0) {
            if !party.isActive {
                HStack {
                    Label("This Watch Party has ended.", systemImage: "flag.checkered")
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

            // Media & Playback Sync Bar
            VStack(alignment: .leading, spacing: 10) {
                if store.isHost, party.isActive, let currentURL, !store.matchesPartyMedia(currentURL) {
                    HStack(spacing: 8) {
                        Image(systemName: "play.tv.fill").foregroundStyle(Color.accentColor)
                        Text(currentTitle.isEmpty ? currentURL.host ?? "Current page" : currentTitle)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Switch Party Here") {
                            Task {
                                await store.syncPlayback(
                                    isPlaying: currentPlaying,
                                    positionSec: currentPosition,
                                    playbackRate: party.playbackRate,
                                    title: currentTitle.isEmpty ? (currentURL.host ?? "Watch Party") : currentTitle,
                                    mediaUrl: currentURL.absoluteString,
                                    service: currentService,
                                    baseVersion: party.stateVersion,
                                    applyLocally: false
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                    .padding(8)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(party.title).font(.headline).lineLimit(1)
                        Text(party.mediaUrl).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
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
                    Text("This media plays on Streamy Web. Open the link above to watch in sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 12) {
                        Button {
                            let target = store.expectedPositionSec(at: ctx.date)
                            Task {
                                await store.syncPlayback(
                                    isPlaying: !party.isPlaying,
                                    positionSec: target,
                                    playbackRate: party.playbackRate,
                                    baseVersion: party.stateVersion,
                                    applyLocally: true
                                )
                            }
                        } label: {
                            Image(systemName: party.isPlaying ? "pause.fill" : "play.fill")
                                .frame(width: 28, height: 28)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.canControlPlayback)
                        .accessibilityLabel(party.isPlaying ? "Pause party playback" : "Play party playback")

                        Button {
                            let target = max(0, store.expectedPositionSec(at: ctx.date) - 10)
                            Task {
                                await store.syncPlayback(
                                    isPlaying: party.isPlaying,
                                    positionSec: target,
                                    playbackRate: party.playbackRate,
                                    baseVersion: party.stateVersion,
                                    applyLocally: true
                                )
                            }
                        } label: { Image(systemName: "gobackward.10") }
                        .buttonStyle(.bordered)
                        .disabled(!store.canControlPlayback)
                        .accessibilityLabel("Seek back 10 seconds")

                        Button {
                            let target = store.expectedPositionSec(at: ctx.date) + 10
                            Task {
                                await store.syncPlayback(
                                    isPlaying: party.isPlaying,
                                    positionSec: target,
                                    playbackRate: party.playbackRate,
                                    baseVersion: party.stateVersion,
                                    applyLocally: true
                                )
                            }
                        } label: { Image(systemName: "goforward.10") }
                        .buttonStyle(.bordered)
                        .disabled(!store.canControlPlayback)
                        .accessibilityLabel("Seek forward 10 seconds")

                        Text(formatTime(store.expectedPositionSec(at: ctx.date)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Spacer()

                        if store.isHost && party.isActive {
                            Toggle("Everyone controls", isOn: Binding(
                                get: { party.allowParticipantControl },
                                set: { val in Task { await store.updateAllowParticipantControl(val) } }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                            .labelsHidden()
                            .accessibilityLabel("Allow all participants to control playback")
                            .help("Allow all participants to play, pause, and seek")
                        }
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.35))

            Divider()

            // Voice Call Bar
            if party.isActive {
                voiceBar
                Divider()
            }

            // Participants strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.members) { member in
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
                                    .foregroundStyle(member.voiceMuted ? .red : (store.voice.speakingPeers.contains(member.peerId) ? .green : .secondary))
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule().fill(store.voice.speakingPeers.contains(member.peerId) ? Color.green.opacity(0.2) : Color.secondary.opacity(0.14))
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            Divider()

            // Chat stream
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(store.messages) { msg in
                            if msg.isSystem {
                                Text(msg.body)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 2)
                                    .id(msg.id)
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
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                                .id(msg.id)
                            }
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
                .onAppear { chatPinnedToBottom = true }
                .onChange(of: store.messages.last?.id) { _, lastId in
                    if chatPinnedToBottom, let lastId { proxy.scrollTo(lastId, anchor: .bottom) }
                }
            }

            Divider()

            // Quick reactions + chat composer + Leave/End
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(reactions, id: \.self) { emoji in
                        Button(emoji) {
                            Task { await store.sendMessage(emoji, kind: "reaction") }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!party.isActive)
                    }
                    Spacer()
                    if store.isHost && party.isActive {
                        Button("End", role: .destructive) { Task { await store.endParty() } }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Button("Leave", role: .destructive) { Task { await store.leaveParty() } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                HStack(spacing: 8) {
                    TextField("Message party…", text: $chatText)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!party.isActive)
                        .onSubmit(sendChat)
                    Button("Send", action: sendChat)
                        .buttonStyle(.borderedProminent)
                        .disabled(!party.isActive || sendingChat || chatText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
        }
    }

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

                Button {
                    store.toggleDeafen()
                } label: {
                    Image(systemName: store.voice.isDeafened ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.bordered)
                .tint(store.voice.isDeafened ? .orange : .secondary)
                .controlSize(.small)
                .accessibilityLabel(store.voice.isDeafened ? "Undeafen audio" : "Deafen audio")

                Button("Leave Voice", role: .destructive) {
                    Task { await store.leaveVoice() }
                }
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
                Button("Join Voice") {
                    Task { await store.joinVoice() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func sendChat() {
        let draft = chatText
        guard !sendingChat, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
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

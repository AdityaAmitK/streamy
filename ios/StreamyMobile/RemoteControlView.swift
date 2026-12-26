import SwiftUI
import UIKit

private extension RemotePlaybackState {
    var source: StreamingService? { StreamingService(rawValue: service) }

    @MainActor func send(_ action: String, _ value: Double = 0) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await RemotePlaybackController.shared.sendCommand(action, value: value, to: deviceId) }
    }
}

struct RemotePlaybackMiniBar: View {
    let openRemote: () -> Void
    private let remote = RemotePlaybackController.shared

    var body: some View {
        if let state = remote.activeState, state.hasVideo {
            HStack(spacing: 4) {
                Button(action: openRemote) {
                    HStack(spacing: 10) {
                        ContentArtwork(url: state.artworkURL, service: state.source)
                            .frame(width: 48, height: 48)
                            .clipShape(.rect(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(state.displayTitle).font(.subheadline.weight(.semibold))
                            HStack(spacing: 5) {
                                if let service = state.source { ServiceBadge(service: service, size: 15) }
                                Text(state.deviceName).font(.caption).foregroundStyle(.secondary)
                                if state.isLive { LiveBadge() }
                            }
                            if state.hasTimeline {
                                TimelineView(.periodic(from: .now, by: 1)) { context in
                                    ProgressLine(value: state.estimatedPosition(at: context.date) / state.duration)
                                }
                            }
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Remote Control, \(state.displayTitle), \(state.deviceName), \(state.serviceName)")
                .accessibilityValue(state.isLive ? "Live" : state.playing ? "Playing" : "Paused")
                PlayButton(state: state, prominent: false)
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(.regularMaterial, in: .rect(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.1), radius: 8, y: 3)
            .frame(maxWidth: 560)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

private struct LiveBadge: View {
    var body: some View {
        Label("LIVE", systemImage: "circle.fill")
            .font(.caption2.bold())
            .foregroundStyle(.red)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.red.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

private struct PlayButton: View {
    let state: RemotePlaybackState
    let prominent: Bool

    var body: some View {
        Button { state.send("toggle") } label: {
            Image(systemName: state.playing ? "pause.fill" : "play.fill")
                .contentTransition(.symbolEffect(.replace))
                .font(prominent ? .title : .title3)
                .foregroundStyle(prominent ? Color(uiColor: .systemBackground) : Color.primary)
                .frame(width: prominent ? 72 : 48, height: prominent ? 72 : 48)
                .background(prominent ? Color.primary : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(state.playing ? "Pause" : "Play")
    }
}

struct RemoteControlSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let remote = RemotePlaybackController.shared
    // A registered Mac may have no state yet. Keep that selection local until it reports.
    @State private var pickedID: String?

    private var devices: [String: String] {
        var names = [String: String]()
        for mac in remote.macDevices { names[mac.id] = mac.name }
        for state in remote.states { names[state.id] = state.deviceName }
        return names
    }

    var body: some View {
        let names = devices
        let id = pickedID.flatMap { names[$0] == nil ? nil : $0 } ?? remote.activeState?.id ?? names.keys.sorted().first
        let state = remote.states.first { $0.id == id }
        let name = id.flatMap { names[$0] } ?? "Mac"
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    if names.count > 1 {
                        Menu {
                            ForEach(names.keys.sorted(), id: \.self) { key in
                                Button {
                                    pickedID = key
                                    remote.selectedDeviceID = key
                                } label: {
                                    Label(names[key] ?? "Mac", systemImage: key == id ? "checkmark" : "laptopcomputer")
                                }
                            }
                        } label: {
                            HStack {
                                Label(name, systemImage: "laptopcomputer")
                                Image(systemName: "chevron.up.chevron.down").font(.caption)
                            }
                            .frame(minHeight: 44)
                        }
                        .accessibilityLabel("Choose Mac")
                        .accessibilityValue(name)
                    }
                    if let state, state.hasVideo {
                        RemoteControls(state: state).id(state.id)
                    } else {
                        ContentUnavailableView("Nothing Playing", systemImage: "laptopcomputer",
                            description: Text("Start a video in Streamy on \(name) to control it here."))
                            .padding(.top, 40)
                    }
                    if let error = remote.lastError {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if LockScreenRemote.isSupported { lockScreenToggle }
                }
                .frame(maxWidth: 440)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Remote Control")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onChange(of: state?.id) { _, current in
            if let current, current == pickedID { remote.selectedDeviceID = current }
        }
        .presentationDragIndicator(.visible)
    }

    private var lockScreenToggle: some View {
        let lockScreen = LockScreenRemote.shared
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(get: { lockScreen.isEnabled }, set: { lockScreen.isEnabled = $0 })) {
                Label("Lock Screen Controls", systemImage: "lock.iphone")
                    .font(.subheadline.weight(.medium))
            }
            Text("Show playback controls on your Lock Screen and Control Center while watching on Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 14, style: .continuous))
    }
}

private struct RemoteControls: View {
    let state: RemotePlaybackState
    @State private var position: Double?
    @State private var volume: Double?

    var body: some View {
        VStack(spacing: 24) {
            ContentArtwork(url: state.artworkURL, service: state.source)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 18))
            VStack(spacing: 6) {
                Text(state.displayTitle).font(.title2.bold()).multilineTextAlignment(.center)
                Text("\(state.deviceName) · \(state.serviceName)").font(.subheadline).foregroundStyle(.secondary)
            }
            if state.isLive {
                HStack {
                    LiveBadge()
                    Spacer()
                    Button("Go Live") { state.send("live") }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            } else if state.hasTimeline {
                timeline
            }
            HStack(spacing: 32) {
                Button { state.send("seek", -10) } label: {
                    Image(systemName: "gobackward.10").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Back 10 seconds")
                PlayButton(state: state, prominent: true)
                Button { state.send("seek", 10) } label: {
                    Image(systemName: "goforward.10").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Forward 10 seconds")
            }
            .font(.title)
            HStack {
                Button { state.send("mute") } label: {
                    Image(systemName: state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(state.muted ? "Unmute" : "Mute")
                .accessibilityValue(state.muted ? "Muted" : "Unmuted")
                Slider(value: Binding(get: { volume ?? state.volume }, set: { volume = $0 }), in: 0...1) { editing in
                    if !editing, let volume {
                        state.send("volume", volume)
                        self.volume = nil
                    }
                }
                .accessibilityLabel("Volume")
                .accessibilityValue(Text(volume ?? state.volume, format: .percent.precision(.fractionLength(0))))
            }
            actions
        }
        .buttonStyle(.plain)
        .tint(.primary)
    }

    private var timeline: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let elapsed = min(state.duration, max(0, position ?? state.estimatedPosition(at: context.date)))
            VStack(spacing: 0) {
                Slider(value: Binding(get: { elapsed }, set: { position = $0 }), in: 0...state.duration) { editing in
                    if !editing, let position {
                        state.send("position", position)
                        self.position = nil
                    }
                }
                .accessibilityLabel("Playback position")
                .accessibilityValue("\(time(elapsed)) of \(time(state.duration))")
                HStack {
                    Text(time(elapsed))
                    Spacer()
                    Text("−" + time(state.duration - elapsed))
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private func time(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                    Button { state.send("rate", rate) } label: {
                        Text("\(rate.formatted())×")
                        if rate == state.playbackRate { Image(systemName: "checkmark") }
                    }
                }
            } label: {
                Text("\(state.playbackRate.formatted())×").font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(.thinMaterial, in: Capsule())
            }
            .accessibilityLabel("Playback speed")
            .accessibilityValue("\(state.playbackRate.formatted()) times")
            action("Captions", state.captionsEnabled ? "captions.bubble.fill" : "captions.bubble", "captions")
                .accessibilityValue(state.captionsEnabled ? "On" : "Off")
                .disabled(!state.hasCaptions)
            action("Picture in Picture", "pip.enter", "pip")
            action(state.inFullscreen ? "Exit full screen" : "Full screen",
                   state.inFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", "fullscreen")
        }
    }

    private func action(_ label: String, _ symbol: String, _ command: String) -> some View {
        Button { state.send(command) } label: {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(.thinMaterial, in: Capsule())
        }
        .accessibilityLabel(label)
    }
}

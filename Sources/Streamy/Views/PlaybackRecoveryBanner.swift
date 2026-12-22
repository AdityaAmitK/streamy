import SwiftUI

/// An explicit recovery action, never an automatic reload loop.
struct PlaybackRecoveryBanner: View {
    let controller: ServiceWebController
    let onOpenInSafari: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if controller.isRecovering {
                ProgressView("Reconnecting to the player…").controlSize(.small)
            } else if let issue = controller.playbackIssue {
                HStack(spacing: 8) { Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary); Text("Playback interrupted").font(.headline) }
                Text(issue).font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Retry playback") { controller.retryPlayback() }.buttonStyle(.borderedProminent)
                    if AdGuardBlocker.shared.isEnabled(for: controller.service) {
                        Button("Turn Off Ad Blocking") { AdGuardBlocker.shared.setSelected(false, for: controller.service) }
                            .help("Stops blocking ads on \(controller.service.displayName) only, then retries")
                    }
                    Button("Open in Safari", action: onOpenInSafari)
                    Spacer(minLength: 0)
                    Button("Dismiss") { controller.dismissPlaybackIssue() }
                }.controlSize(.small)
            }
        }
        .padding(18).frame(maxWidth: 480, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback recovery")
    }
}

struct LivePlaybackStatus: View {
    let video: VideoState
    let onGoLive: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle().fill(video.atLiveEdge ? Color.red : Color.secondary).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(video.timeLabel).font(.caption.monospacedDigit()).lineLimit(1)
            }
            if video.canGoLive {
                Button("Go Live", action: onGoLive).font(.caption.weight(.semibold)).disabled(video.atLiveEdge && video.playing)
            }
        }
        .help("Live position is measured against this player’s seekable stream edge.")
    }
}

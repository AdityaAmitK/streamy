import Foundation
import NowPlaying

/// What the Lock Screen shows for a video playing on another device. The app sends it when it is open, and Streamy's
/// backend pushes it otherwise, so the names match `remotePushAttributes` in backend/internal/store/remote_push.go.
@available(iOS 27, *)
struct RemoteMediaAttributes: RemoteMediaSessionAttributes, Equatable, Sendable {
    /// The device that is playing.
    let id: String
    var deviceName: String
    var platform: String
    var serviceName: String
    var title: String
    var artwork: String?
    var playing: Bool
    var position: Double
    var duration: Double
    var isLive: Bool
    var volume: Double
    var playbackRate: Double
    /// When `position` was true, in milliseconds since 1970.
    var updatedAt: Double

    func position(at now: Date) -> Double {
        guard playing, !isLive else { return position }
        let estimated = position + max(0, now.timeIntervalSince1970 - updatedAt / 1000) * playbackRate
        return duration > 0 ? min(duration, estimated) : estimated
    }

    /// Whether the Lock Screen would look different, ignoring playback simply moving forward.
    func needsUpdate(from shown: RemoteMediaAttributes) -> Bool {
        var same = self
        same.position = shown.position
        same.updatedAt = shown.updatedAt
        let date = Date(timeIntervalSince1970: updatedAt / 1000)
        return same != shown || abs(shown.position(at: date) - position) > 2.5
    }
}

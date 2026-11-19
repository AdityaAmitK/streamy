import Foundation

/// The shared model files read the Mac app's browser identity for their few plain web requests. iOS sends the same
/// desktop Safari identity: YouTube's subscriptions page and Netflix's title pages are parsed in their desktop form,
/// and a mobile identity gets the m.youtube.com layout instead.
enum ServiceWebController {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
}

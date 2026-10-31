/// What the detail column is showing: a streaming service's web view or the watchlist.
enum AppSection: Hashable, Sendable {
    case search
    case home
    case service(StreamingService)
    case watchlist
    case history
}

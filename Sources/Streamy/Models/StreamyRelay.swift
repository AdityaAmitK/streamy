import Foundation

/// Streamy's catalog service (Convex HTTP actions in backend/). It holds the TMDB and Movie of the Night keys and
/// caches responses for everyone, so nobody needs their own keys. A personal key in Settings is used only when the
/// relay is not set.
enum StreamyRelay {
    static let baseURL: URL? = URL(string: "https://outstanding-ocelot-249.convex.site")
}

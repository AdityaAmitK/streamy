import Foundation

/// Streamy's backend (Convex, in backend/). Its HTTP routes relay the catalog with server-held TMDB and Movie of the
/// Night keys and handle sign-in, so nobody needs their own keys. A personal key in Settings is used only when the
/// relay is not set.
enum StreamyRelay {
    /// HTTP routes (`/tmdb`, `/motn`, `/auth`).
    static let baseURL: URL? = URL(string: "https://outstanding-ocelot-249.convex.site")
    /// Convex functions (`/api/query`, `/api/mutation`).
    static let apiURL: URL? = URL(string: "https://outstanding-ocelot-249.convex.cloud")
}

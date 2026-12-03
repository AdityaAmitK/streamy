import Foundation

/// Streamy's backend (Go, in backend/). Its HTTP routes relay the catalog with server-held TMDB and Movie of the
/// Night keys (`/tmdb`, `/motn`) and handle sign-in (`/v1/auth`), so nobody needs their own keys. A personal key in
/// Settings is used only when the relay is not set.
enum StreamyRelay {
    /// HTTP routes (`/tmdb`, `/motn`, `/v1/auth`).
    static let baseURL: URL? = URL(string: "https://streamy-api.adityakinjawadekar.com")
    /// Backend functions (`/v1/rpc`) and live queries (`/v1/ws`).
    static let apiURL: URL? = URL(string: "https://streamy-api.adityakinjawadekar.com")
}

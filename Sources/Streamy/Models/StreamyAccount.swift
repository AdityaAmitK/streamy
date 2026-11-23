import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The person's Streamy account (WorkOS AuthKit through Streamy's backend). Signing in is optional for now; the
/// session's refresh token stays in this device's Keychain and access tokens are renewed as they expire.
@MainActor @Observable
final class StreamyAccount {
    struct User: Codable, Equatable, Sendable {
        let id: String
        let email: String
        let name: String?
        var displayName: String { name?.isEmpty == false ? name! : email }
    }

    static let shared = StreamyAccount()

    private(set) var user: User?
    private(set) var isSigningIn = false
    private(set) var error: String?

    @ObservationIgnored private var accessToken: String?
    @ObservationIgnored private var refreshing: Task<String?, Never>?
    @ObservationIgnored private var session: ASWebAuthenticationSession?
    @ObservationIgnored private let presenter = Presenter()

    private init() {
        if let stored = Keychain.read(), let saved = try? JSONDecoder().decode(StoredSession.self, from: stored) {
            user = saved.user
        }
    }

    // MARK: Sign in and out

    func signIn() async {
        guard !isSigningIn, let base = StreamyRelay.baseURL else { return }
        isSigningIn = true
        error = nil
        defer { isSigningIn = false }
        do {
            struct Config: Decodable { let clientId: String; let redirectUri: String }
            let config: Config = try await get(base.appendingPathComponent("auth/config"))
            let verifier = Self.randomString()
            let state = Self.randomString()
            var components = URLComponents(string: "https://api.workos.com/user_management/authorize")!
            components.queryItems = [
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "client_id", value: config.clientId),
                URLQueryItem(name: "redirect_uri", value: config.redirectUri),
                // Straight to Google, which WorkOS asks to show its account picker (prompt=select_account) every time. Going
                // through the AuthKit page instead reuses its last session and signs the previous account straight back in.
                URLQueryItem(name: "provider", value: "GoogleOAuth"),
                URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "state", value: state),
            ]
            let callback = try await authenticate(at: components.url!)
            let returned = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { returned.first { $0.name == name }?.value }
            if let failure = value("error") { throw AccountError(value("error_description") ?? failure) }
            guard value("state") == state, let code = value("code") else { throw AccountError("Sign-in was interrupted. Try again.") }
            let session: StoredSession = try await post(base.appendingPathComponent("auth/token"),
                                                        body: ["code": code, "codeVerifier": verifier])
            save(session)
            await registerUser()
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
            // The person closed the sign-in window.
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Runs before the session is cleared, while the account can still be reached (to take this device off it).
    @ObservationIgnored var beforeSignOut: (@MainActor () async -> Void)?

    func signOut() async {
        if let beforeSignOut { await beforeSignOut() }
        clearSession()
    }

    private func clearSession() {
        Keychain.delete()
        accessToken = nil
        user = nil
        error = nil
    }

    // MARK: Tokens

    /// A current access token for Streamy's backend, renewed when it is about to expire. Nil when signed out.
    func validAccessToken() async -> String? {
        if let accessToken, !Self.expiresSoon(accessToken) { return accessToken }
        if let refreshing { return await refreshing.value }
        let task = Task { await refresh() }
        refreshing = task
        let token = await task.value
        refreshing = nil
        return token
    }

    private func refresh() async -> String? {
        guard let base = StreamyRelay.baseURL, let stored = Keychain.read(),
              let saved = try? JSONDecoder().decode(StoredSession.self, from: stored) else { return nil }
        do {
            let session: StoredSession = try await post(base.appendingPathComponent("auth/refresh"),
                                                        body: ["refreshToken": saved.refreshToken])
            save(session)
            return session.accessToken
        } catch let failure as AccountError where failure.status == 401 {
            // The session is gone on the server too, so there is nothing left to tidy up there.
            clearSession()
            error = "Your session ended. Sign in again."
            return nil
        } catch {
            return nil
        }
    }

    private func save(_ session: StoredSession) {
        if let data = try? JSONEncoder().encode(session) { Keychain.write(data) }
        accessToken = session.accessToken
        user = session.user
    }

    /// Creates or updates this person's account record in Streamy's backend.
    private func registerUser() async {
        guard let api = StreamyRelay.apiURL, let token = await validAccessToken(), let user else { return }
        var arguments: [String: String] = ["email": user.email]
        if let name = user.name { arguments["name"] = name }
        var request = URLRequest(url: api.appendingPathComponent("api/mutation"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["path": "users:store", "args": arguments, "format": "json"])
        struct Reply: Decodable { let status: String; let errorMessage: String? }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if reply.status != "success" { error = reply.errorMessage ?? "Your account couldn't be saved." }
        } catch {
            self.error = "Your account couldn't be saved: \(error.localizedDescription)"
        }
    }

    // MARK: Browser

    private func authenticate(at url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = Self.makeSession(url: url) { result in continuation.resume(with: result) }
            session.presentationContextProvider = presenter
            self.session = session
            if !session.start() { continuation.resume(throwing: AccountError("The sign-in window couldn't open.")) }
        }
    }

    /// Built outside the main actor: AuthenticationServices calls the completion on a background queue, and a
    /// main-actor closure there traps.
    nonisolated private static func makeSession(url: URL, completion: @escaping @Sendable (Result<URL, Error>) -> Void) -> ASWebAuthenticationSession {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "streamy") { callback, error in
            if let callback { completion(.success(callback)) }
            else { completion(.failure(error ?? AccountError("Sign-in was interrupted. Try again."))) }
        }
        return session
    }

    private final class Presenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        /// AuthenticationServices may ask from a background queue, notably when the default browser isn't Safari;
        /// `MainActor.assumeIsolated` would crash there, so the window is looked up on the main thread.
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            if Thread.isMainThread { return MainActor.assumeIsolated { Self.anchor() } }
            return DispatchQueue.main.sync { MainActor.assumeIsolated { Self.anchor() } }
        }

        @MainActor private static func anchor() -> ASPresentationAnchor {
            #if APP_EXTENSION
            return ASPresentationAnchor()
            #elseif os(macOS)
            return NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor()
            #else
            return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
            #endif
        }
    }

    // MARK: Helpers

    private struct ErrorReply: Decodable { let error: String }

    private struct StoredSession: Codable {
        let accessToken: String
        let refreshToken: String
        let user: User
    }

    private struct AccountError: LocalizedError {
        let message: String
        var status = 0
        init(_ message: String, status: Int = 0) { self.message = message; self.status = status }
        var errorDescription: String? { message }
    }

    private func get<T: Decodable>(_ url: URL) async throws -> T {
        try await send(URLRequest(url: url))
    }

    private func post<T: Decodable>(_ url: URL, body: [String: String]) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.error ?? "Sign-in failed (\(status))."
            throw AccountError(message, status: status)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// True when the JWT expires within a minute, or can't be read.
    private static func expiresSoon(_ token: String) -> Bool {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return true }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return true }
        return Date(timeIntervalSince1970: exp).timeIntervalSinceNow < 60
    }

    /// The session, kept only on this device. On iPhone and iPad it is shared with the share extension, which saves to
    /// the watchlist directly.
    private enum Keychain {
        static var query: [String: Any] {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: "com.aditya.streamy.account",
                                        kSecAttrAccount as String: "session"]
            #if os(iOS)
            query[kSecAttrAccessGroup as String] = "M9K2GT5S6F.com.aditya.streamy.shared"
            #endif
            return query
        }

        static func read() -> Data? {
            var result: AnyObject?
            var search = query
            search[kSecReturnData as String] = true
            return SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess ? result as? Data : nil
        }

        static func write(_ data: Data) {
            let attributes: [String: Any] = [kSecValueData as String: data,
                                             kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
                SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
            }
        }

        static func delete() { SecItemDelete(query as CFDictionary) }
    }
}

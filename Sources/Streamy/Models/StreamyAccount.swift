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

/// The person's Streamy account (Firebase sign-in through Streamy's web bridge and backend). Signing in is optional for now; the
/// session's refresh token stays in this device's Keychain and access tokens are renewed as they expire.
@MainActor @Observable
final class StreamyAccount {
    struct User: Codable, Equatable, Sendable {
        let id: String
        let email: String
        let name: String?
        var phoneNumber: String?
        var displayName: String { name?.isEmpty == false ? name! : email.isEmpty ? "Apple Account" : email }
    }

    static let shared = StreamyAccount()

    private(set) var user: User?
    private(set) var isSigningIn = false
    private(set) var isDeleting = false
    /// A one-off message for the welcome screen, such as confirming the account was deleted.
    private(set) var notice: String?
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
        guard !isSigningIn else { return }
        isSigningIn = true
        error = nil
        notice = nil
        defer { isSigningIn = false }
        do {
            save(try await googleSession())
            await registerUser()
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
            // The person closed the sign-in window.
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct AuthConfig: Decodable {
        struct Firebase: Decodable { let apiKey: String }
        let webAuthUrl: String
        let firebase: Firebase?
    }

    /// Signs in through the web bridge (Google) and returns the session without keeping it. `fresh` opens a private
    /// browser session, so Google asks for the account again instead of reusing the browser's earlier sign-in.
    private func googleSession(fresh: Bool = false) async throws -> StoredSession {
        guard let base = StreamyRelay.baseURL else { throw AccountError("Sign-in isn’t available right now.") }
        let config: AuthConfig = try await get(base.appendingPathComponent("v1/auth/config"))
        let verifier = Self.randomString()
        let state = Self.randomString()
        // The web bridge signs in with Firebase (Google, plus phone verification when the backend asks for it) and
        // comes back to streamy://auth/callback with a one-time code for this verifier.
        guard var components = URLComponents(string: config.webAuthUrl) else { throw AccountError("Sign-in isn’t available right now.") }
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "challenge", value: Self.challenge(for: verifier)),
        ]
        guard let authURL = components.url else { throw AccountError("Sign-in isn’t available right now.") }
        let callback = try await authenticate(at: authURL, ephemeral: fresh)
        let returned = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { returned.first { $0.name == name }?.value }
        if let failure = value("error") { throw AccountError(value("error_description") ?? failure) }
        guard value("state") == state, let code = value("code") else { throw AccountError("Sign-in was interrupted. Try again.") }
        return try await post(base.appendingPathComponent("v1/auth/token"), body: ["code": code, "codeVerifier": verifier])
    }

    // MARK: Sign in with Apple

    #if os(iOS) && !APP_EXTENSION
    @ObservationIgnored private var appleNonce: String?

    /// Fills in the request of the system Sign in with Apple button (or a re-sign-in before deleting the account).
    func prepareAppleRequest(_ request: ASAuthorizationAppleIDRequest) {
        let nonce = Self.randomString()
        appleNonce = nonce
        request.requestedScopes = [.fullName, .email]
        request.nonce = SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Finishes Sign in with Apple: Firebase signs in with Apple's identity token, as the web bridge does for Google.
    func completeAppleSignIn(_ result: Result<ASAuthorization, Error>) async {
        guard !isSigningIn else { return }
        isSigningIn = true
        error = nil
        notice = nil
        defer { isSigningIn = false }
        do {
            let (session, code) = try await appleSession(from: result.get())
            save(session)
            await registerUser()
            await linkAppleToken(code: code)
        } catch let failure as ASAuthorizationError where failure.code == .canceled {
            // The person closed the Apple sheet.
        } catch let failure as ASAuthorizationError {
            // Apple's own errors read as codes; most often the device isn't signed in to an Apple Account.
            self.error = failure.code == .unknown
                ? "Sign in with Apple needs an Apple Account on this device. Sign in to one in Settings, then try again."
                : "Sign in with Apple didn’t finish. Try again."
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Exchanges an Apple authorization for a Firebase session (not yet kept) and the one-time authorization code,
    /// which revokes the Apple tokens when the account is deleted.
    private func appleSession(from authorization: ASAuthorization) async throws -> (session: StoredSession, code: String?) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = credential.identityToken, let identityToken = String(data: tokenData, encoding: .utf8),
              let nonce = appleNonce else { throw AccountError("Sign in with Apple didn’t finish. Try again.") }
        appleNonce = nil
        let key = try await firebaseAPIKey()
        struct IdpReply: Decodable {
            let idToken: String?, refreshToken: String?, localId: String?, email: String?, displayName: String?
            let needConfirmation: Bool?
        }
        let reply: IdpReply = try await identityToolkit("v1/accounts:signInWithIdp", key: key, body: [
            "postBody": "id_token=\(identityToken)&providerId=apple.com&nonce=\(nonce)",
            "requestUri": "http://localhost", "returnSecureToken": true, "returnIdpCredential": true,
        ])
        guard let idToken = reply.idToken, let firebaseRefresh = reply.refreshToken, let localId = reply.localId else {
            // One account per email: this Apple ID's email already belongs to an account that signs in with Google.
            throw AccountError(reply.needConfirmation == true
                ? "Your Apple Account’s email already has a Streamy account. Continue with Google instead."
                : "Sign in with Apple didn’t finish. Try again.")
        }
        var accessToken = idToken, refreshToken = firebaseRefresh, name = reply.displayName
        // Apple shares the name only on the first sign-in; keep it on the Firebase account so every device shows it.
        let given = [credential.fullName?.givenName, credential.fullName?.familyName].compactMap { $0 }.joined(separator: " ")
        if name?.isEmpty != false, !given.isEmpty {
            struct UpdateReply: Decodable { let idToken: String?; let refreshToken: String? }
            if let updated: UpdateReply = try? await identityToolkit("v1/accounts:update", key: key,
                                                                    body: ["idToken": accessToken, "displayName": given, "returnSecureToken": true]) {
                accessToken = updated.idToken ?? accessToken
                refreshToken = updated.refreshToken ?? refreshToken
                name = given
            }
        }
        let user = User(id: localId, email: reply.email ?? credential.email ?? "", name: name)
        let code = credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
        return (StoredSession(accessToken: accessToken, refreshToken: refreshToken, user: user), code)
    }
    #endif

    private func firebaseAPIKey() async throws -> String {
        guard let base = StreamyRelay.baseURL else { throw AccountError("Sign-in isn’t available right now.") }
        let config: AuthConfig = try await get(base.appendingPathComponent("v1/auth/config"))
        guard let key = config.firebase?.apiKey, !key.isEmpty else { throw AccountError("Sign-in isn’t available right now.") }
        return key
    }

    /// Calls Firebase Auth's REST API, which needs only the project's public web API key.
    private func identityToolkit<T: Decodable>(_ path: String, key: String, body: [String: Any]) async throws -> T {
        guard var components = URLComponents(string: "https://identitytoolkit.googleapis.com/\(path)") else { throw AccountError("Sign-in failed.") }
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (reply?["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
            throw AccountError("Sign-in failed (\(message)).")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: Deleting the account

    /// Pauses sync (false) before the account is deleted, and resumes it (true) if deletion doesn't happen.
    @ObservationIgnored var syncWhileDeleting: (@MainActor (_ resume: Bool) async -> Void)?

    /// The sign-in method behind this session ("apple.com" or "google.com"), from its token.
    private var signInProvider: String? {
        guard let stored = Keychain.read(), let saved = try? JSONDecoder().decode(StoredSession.self, from: stored),
              let claims = Self.claims(saved.accessToken), let firebase = claims["firebase"] as? [String: Any] else { return nil }
        return firebase["sign_in_provider"] as? String
    }

    /// Runs once the account is deleted, to wipe this device's library, settings and setup so the app starts fresh.
    @ObservationIgnored var afterDelete: (@MainActor () async -> Void)?

    /// Permanently deletes the Streamy account and everything synced to it. Streamy's server removes the sign-in
    /// account and revokes Sign in with Apple tokens itself, so no new sign-in is needed. Only a server that can't do
    /// that asks for one (Firebase then needs a recent sign-in). Returns true once the account is gone; this device's
    /// data is wiped and it returns to the welcome screen.
    @discardableResult
    func deleteAccount() async -> Bool {
        guard !isDeleting, StreamyRelay.apiURL != nil, let current = user else { return false }
        isDeleting = true
        error = nil
        defer { isDeleting = false }
        await syncWhileDeleting?(false)
        do {
            guard let token = await validAccessToken() else {
                throw AccountError("Streamy can’t reach your account. Check your connection and try again.")
            }
            var status = try await requestDeletion(token: token, appleCode: nil)
            if status == .recentSignInRequired {
                var session: StoredSession
                var appleCode: String?
                #if os(iOS) && !APP_EXTENSION
                if signInProvider == "apple.com" {
                    let authorization = try await AppleAuthorizer.authorize { prepareAppleRequest($0) }
                    (session, appleCode) = try await appleSession(from: authorization)
                } else {
                    session = try await googleSession(fresh: true)
                }
                #else
                session = try await googleSession(fresh: true)
                #endif
                guard session.user.id == current.id else {
                    throw AccountError("That’s a different account. Sign in as \(current.displayName) to delete it.")
                }
                save(session)
                status = try await requestDeletion(token: session.accessToken, appleCode: appleCode)
            }
            guard status == .deleted else { throw AccountError("Your account couldn’t be deleted. Try again.") }
            clearSession()
            await afterDelete?()
            notice = "Your Streamy account and everything in it were deleted."
            return true
        } catch let failure as ASWebAuthenticationSessionError where failure.code == .canceledLogin {
        } catch let failure as ASAuthorizationError where failure.code == .canceled {
        } catch {
            self.error = error.localizedDescription
        }
        await syncWhileDeleting?(true)
        return false
    }

    private enum DeletionStatus { case deleted, recentSignInRequired }

    private func requestDeletion(token: String, appleCode: String?) async throws -> DeletionStatus {
        guard let api = StreamyRelay.apiURL else { throw AccountError("Your account couldn’t be deleted. Try again.") }
        var request = URLRequest(url: api.appendingPathComponent("v1/account/delete"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: appleCode.map { ["appleAuthorizationCode": $0] } ?? [:])
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return .deleted
        case 403: return .recentSignInRequired
        default:
            throw AccountError((try? JSONDecoder().decode(ErrorReply.self, from: data))?.error ?? "Your account couldn’t be deleted. Try again.")
        }
    }

    /// Hands the one-time Sign in with Apple code to Streamy's server, which keeps a token to revoke if the account is
    /// ever deleted. Best effort: sign-in works without it.
    private func linkAppleToken(code: String?) async {
        guard let code, let api = StreamyRelay.apiURL, let token = await validAccessToken() else { return }
        var request = URLRequest(url: api.appendingPathComponent("v1/account/apple-token"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["authorizationCode": code])
        _ = try? await URLSession.shared.data(for: request)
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
    func validAccessToken(minimumValidity: TimeInterval = 60) async -> String? {
        if let accessToken, let expiry = Self.tokenExpiry(accessToken), expiry.timeIntervalSinceNow > minimumValidity {
            return accessToken
        }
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
            let session: StoredSession = try await post(base.appendingPathComponent("v1/auth/refresh"),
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
        var request = URLRequest(url: api.appendingPathComponent("v1/rpc"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["fn": "users:store", "args": arguments])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if !(200..<300).contains(status) {
                error = (try? JSONDecoder().decode(ErrorReply.self, from: data))?.error ?? "Your account couldn't be saved."
            }
        } catch {
            self.error = "Your account couldn't be saved: \(error.localizedDescription)"
        }
    }

    // MARK: Browser

    private func authenticate(at url: URL, ephemeral: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = Self.makeSession(url: url) { result in continuation.resume(with: result) }
            session.prefersEphemeralWebBrowserSession = ephemeral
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
    static func tokenExpiry(_ token: String) -> Date? {
        guard let exp = claims(token)?["exp"] as? Double, exp.isFinite else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// The JWT's payload, unverified (the backend verifies tokens; the app only reads its own).
    private static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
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

#if os(iOS) && !APP_EXTENSION
/// Runs Sign in with Apple outside the system button (re-signing in before the account is deleted).
@MainActor
private final class AppleAuthorizer: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private static var current: AppleAuthorizer?
    private var continuation: CheckedContinuation<ASAuthorization, Error>?

    static func authorize(_ configure: (ASAuthorizationAppleIDRequest) -> Void) async throws -> ASAuthorization {
        let request = ASAuthorizationAppleIDProvider().createRequest()
        configure(request)
        let authorizer = AppleAuthorizer()
        current = authorizer
        defer { current = nil }
        return try await withCheckedThrowingContinuation { continuation in
            authorizer.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = authorizer
            controller.presentationContextProvider = authorizer
            controller.performRequests()
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        MainActor.assumeIsolated {
            continuation?.resume(returning: authorization)
            continuation = nil
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        MainActor.assumeIsolated {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}
#endif

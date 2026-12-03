import Combine
import Foundation
import os

/// Streamy's own backend (Go, in backend/). One-off calls go over `POST /v1/rpc`; live queries go over a single
/// WebSocket (`/v1/ws`) that authenticates with the account's access token, reconnects with backoff and
/// re-subscribes everything after a drop. Signing out closes it (`disconnect`).
@MainActor
final class StreamyBackendClient {
    struct BackendError: LocalizedError {
        let message: String
        var code: String?
        var status = 0
        var errorDescription: String? { message }
    }

    private static let log = Logger(subsystem: "com.aditya.streamy", category: "Backend")

    let baseURL: URL

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    // MARK: Calls

    /// Runs a backend function and decodes its value.
    func call<T: Decodable>(_ fn: String, args: [String: Any] = [:]) async throws -> T {
        let data = try await rpc(fn, args: args)
        return try Self.decodeValue(T.self, fromReply: data)
    }

    /// Runs a backend function whose value isn't needed.
    func callVoid(_ fn: String, args: [String: Any] = [:]) async throws {
        _ = try await rpc(fn, args: args)
    }

    /// Runs a backend function over the authenticated live socket (no HTTP/TLS handshake per call), falling back to
    /// `call` when the socket isn't authenticated or doesn't answer within `timeout`.
    func callFast<T: Decodable>(_ fn: String, args: [String: Any] = [:], timeout: Duration = .milliseconds(1500), retryOnNoReply: Bool = true) async throws -> T {
        guard isAuthenticated, socket != nil else { return try await call(fn, args: args) }
        let id = UUID().uuidString
        let current = generation
        let outcome: Result<Data, Error>? = await withCheckedContinuation { continuation in
            pendingRPCs[id] = continuation
            send(["type": "rpc", "id": id, "fn": fn, "args": Self.jsonObject(args)])
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, let waiting = self.pendingRPCs.removeValue(forKey: id) else { return }
                Self.log.error("Socket call \(fn, privacy: .public) timed out (generation \(current))")
                waiting.resume(returning: nil)
            }
        }
        switch outcome {
        case .success(let value): return try JSONDecoder().decode(T.self, from: value)
        case .failure(let error): throw error
        case nil:
            guard retryOnNoReply else { throw BackendError(message: "Streamy couldn’t confirm the request.") }
            return try await call(fn, args: args)
        }
    }

    func callFastVoid(_ fn: String, args: [String: Any], retryOnNoReply: Bool = true) async throws {
        struct Reply: Decodable {}
        let _: Reply? = try await callFast(fn, args: args, retryOnNoReply: retryOnNoReply)
    }

    private func rpc(_ fn: String, args: [String: Any]) async throws -> Data {
        guard let token = await StreamyAccount.shared.validAccessToken() else {
            throw BackendError(message: "Not signed in.", status: 401)
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/rpc"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["fn": fn, "args": Self.jsonObject(args)])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            struct Failure: Decodable { let error: String; let code: String? }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw BackendError(message: failure?.error ?? "Streamy couldn’t complete that (\(status)).",
                               code: failure?.code, status: status)
        }
        return data
    }

    // MARK: Live queries

    private struct Subscription {
        let fn: String
        let args: [String: Any]
        let onValue: @MainActor (Data) -> Void
        let onError: (@MainActor (Error) -> Void)?
    }

    private var subscriptions: [String: Subscription] = [:]
    private var socket: URLSessionWebSocketTask?
    private var isAuthenticated = false
    /// Bumped on every new connection and on disconnect, so loops and retries from an older socket stop.
    private(set) var generation = 0
    private var attempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var pongTimeoutTask: Task<Void, Never>?
    private var renewalTask: Task<Void, Never>?
    private var idleCloseTask: Task<Void, Never>?
    private var calibrationTask: Task<Void, Never>?
    /// Socket calls awaiting `rpc_ok`/`rpc_error`. `nil` means "no answer; retry over HTTP".
    private var pendingRPCs: [String: CheckedContinuation<Result<Data, Error>?, Never>] = [:]

    // MARK: Clock sync

    private struct ClockSample { let wallMs: Double; let rttMs: Double; let offsetMs: Double }
    private static let clockJumpThresholdMs = 1_500.0
    private var pingID: Int64 = 0
    private var pendingPings: [Int64: (uptime: TimeInterval, wallToUptimeMs: Double)] = [:]
    private var clockSamples: [ClockSample] = []
    private var serverToUptimeOffsetMs: Double = 0
    private var lastWallToUptimeMs: Double?

    /// Server clock minus local clock (ms), from the lowest-RTT ping/pong of the last five minutes.
    var clockOffsetMs: Double {
        guard hasClockSync else { return 0 }
        return ProcessInfo.processInfo.systemUptime * 1000 + serverToUptimeOffsetMs - Date().timeIntervalSince1970 * 1000
    }
    /// Whether `clockOffsetMs` comes from at least one recent RTT-compensated sample.
    var hasClockSync: Bool {
        guard let lastSample = clockSamples.last, let lastWallToUptimeMs else { return false }
        let wallMs = Date().timeIntervalSince1970 * 1000
        let wallToUptimeMs = wallMs - ProcessInfo.processInfo.systemUptime * 1000
        let ageMs = wallMs - lastSample.wallMs
        return (0...300_000).contains(ageMs) &&
            abs(wallToUptimeMs - lastWallToUptimeMs) <= Self.clockJumpThresholdMs
    }

    private func sendPing(generation current: Int) {
        let uptime = ProcessInfo.processInfo.systemUptime
        pingID += 1
        let id = pingID
        pendingPings = pendingPings.filter { uptime - $0.value.uptime < 10 }
        pendingPings[id] = (uptime, Date().timeIntervalSince1970 * 1000 - uptime * 1000)
        // The server echoes clientTs unchanged. Use it to correlate pongs with their send timestamps.
        send(["type": "ping", "clientTs": id])
        pongTimeoutTask?.cancel()
        pongTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.connectionLost(generation: current)
        }
    }

    private func recordPong(_ frame: [String: Any]) {
        guard let id = (frame["clientTs"] as? NSNumber)?.int64Value,
              let sentAt = pendingPings.removeValue(forKey: id) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let rtt = (now - sentAt.uptime) * 1000
        guard rtt < 10_000 else { return }
        if id == pingID {
            pongTimeoutTask?.cancel(); pongTimeoutTask = nil
        }
        guard let serverNow = (frame["serverNow"] as? NSNumber)?.doubleValue else { return }
        let wallMs = Date().timeIntervalSince1970 * 1000
        let wallToUptimeMs = wallMs - now * 1000
        let newOffset = serverNow - (sentAt.uptime * 1000 + rtt / 2)
        let wallJumped = lastWallToUptimeMs.map { abs(wallToUptimeMs - $0) > Self.clockJumpThresholdMs } ?? false
        if wallJumped || (!clockSamples.isEmpty && abs(newOffset - serverToUptimeOffsetMs) > Self.clockJumpThresholdMs) {
            clockSamples.removeAll()
        }
        lastWallToUptimeMs = wallToUptimeMs
        // A ping that crossed sleep or a wall-clock jump cannot provide a reliable RTT.
        guard abs(wallToUptimeMs - sentAt.wallToUptimeMs) <= Self.clockJumpThresholdMs else { return }
        clockSamples.removeAll { !(0...300_000).contains(wallMs - $0.wallMs) }
        clockSamples.append(ClockSample(wallMs: wallMs, rttMs: rtt, offsetMs: newOffset))
        if let best = clockSamples.min(by: { $0.rttMs < $1.rttMs }) { serverToUptimeOffsetMs = best.offsetMs }
    }

    private func failPendingRPCs() {
        let waiting = pendingRPCs
        pendingRPCs.removeAll()
        for continuation in waiting.values { continuation.resume(returning: nil) }
    }

    /// Follows a backend query live: `onUpdate` gets its value now and after every change. Dropped connections are
    /// healed here; `onError` is called only when the backend rejects the query, which ends this subscription.
    func subscribe<T: Decodable>(to fn: String, args: [String: Any] = [:],
                                 onUpdate: @escaping @MainActor (T) -> Void,
                                 onError: (@MainActor (Error) -> Void)? = nil) -> AnyCancellable {
        let id = UUID().uuidString
        subscriptions[id] = Subscription(fn: fn, args: args, onValue: { data in
            do { onUpdate(try JSONDecoder().decode(T.self, from: data)) }
            catch {
                Self.log.error("Couldn’t read \(fn, privacy: .public): \(error.localizedDescription, privacy: .public)")
                onError?(error)
            }
        }, onError: onError)
        idleCloseTask?.cancel()
        if isAuthenticated { sendSubscribe(id) } else { connectIfNeeded() }
        return AnyCancellable { [weak self] in
            Task { @MainActor in self?.unsubscribe(id) }
        }
    }

    private func unsubscribe(_ id: String) {
        guard subscriptions.removeValue(forKey: id) != nil else { return }
        if isAuthenticated { send(["type": "unsubscribe", "id": id]) }
        guard subscriptions.isEmpty else { return }
        // Close an unused socket after a moment; a replacement subscription usually follows right away.
        idleCloseTask?.cancel()
        idleCloseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, self.subscriptions.isEmpty else { return }
            self.closeSocket()
        }
    }

    /// Drops every live query and closes the socket (signing out).
    func disconnect() {
        subscriptions.removeAll()
        idleCloseTask?.cancel()
        attempt = 0
        closeSocket()
    }

    private func closeSocket() {
        generation += 1
        reconnectTask?.cancel(); reconnectTask = nil
        keepaliveTask?.cancel(); keepaliveTask = nil
        pongTimeoutTask?.cancel(); pongTimeoutTask = nil
        renewalTask?.cancel(); renewalTask = nil
        calibrationTask?.cancel(); calibrationTask = nil
        pendingPings.removeAll()
        clockSamples.removeAll()
        serverToUptimeOffsetMs = 0
        lastWallToUptimeMs = nil
        failPendingRPCs()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        isAuthenticated = false
    }

    private func connectIfNeeded() {
        guard socket == nil, reconnectTask == nil, !subscriptions.isEmpty else { return }
        generation += 1
        let current = generation
        reconnectTask = Task { [weak self] in
            await self?.connect(generation: current)
        }
    }

    private func connect(generation current: Int) async {
        let token = await StreamyAccount.shared.validAccessToken()
        guard generation == current else { return }
        reconnectTask = nil
        guard let token else {
            // Signed out (or the session couldn't be renewed): try again later only if something still listens.
            scheduleReconnect(generation: current)
            return
        }
        guard !subscriptions.isEmpty else { return }
        var components = URLComponents(url: baseURL.appendingPathComponent("v1/ws"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        let task = URLSession.shared.webSocketTask(with: components.url!)
        socket = task
        isAuthenticated = false
        task.resume()
        authenticateSocket(token: token, generation: current)
        receiveLoop(task, generation: current)
    }

    private func authenticateSocket(token: String, generation current: Int) {
        send(["type": "auth", "token": token])
        guard let expiry = StreamyAccount.tokenExpiry(token) else { return }
        renewalTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow - 120)))
            while !Task.isCancelled, Date() < expiry {
                let freshToken = await StreamyAccount.shared.validAccessToken(minimumValidity: 121)
                guard !Task.isCancelled, let self, self.generation == current else { return }
                if let freshToken, freshToken != token {
                    self.authenticateSocket(token: freshToken, generation: current)
                    return
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func receiveLoop(_ task: URLSessionWebSocketTask, generation current: Int) {
        Task { [weak self] in
            while true {
                let message: URLSessionWebSocketTask.Message
                do { message = try await task.receive() }
                catch {
                    guard let self, self.generation == current else { return }
                    Self.log.error("Live connection dropped: \(error.localizedDescription, privacy: .public)")
                    self.connectionLost(generation: current)
                    return
                }
                guard let self, self.generation == current else { return }
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: continue
                }
                self.handle(data, generation: current)
            }
        }
    }

    private func handle(_ data: Data, generation current: Int) {
        guard let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = frame["type"] as? String else { return }
        switch type {
        case "auth_ok":
            attempt = 0
            // The server retains subscriptions when the same account renews its token.
            guard !isAuthenticated else { return }
            isAuthenticated = true
            for id in subscriptions.keys { sendSubscribe(id) }
            startKeepalive(generation: current)
            calibrateClock(generation: current)
        case "pong":
            recordPong(frame)
        case "rpc_ok":
            guard let id = frame["id"] as? String, let continuation = pendingRPCs.removeValue(forKey: id) else { return }
            do {
                let value = try JSONSerialization.data(withJSONObject: frame["value"] ?? NSNull(), options: .fragmentsAllowed)
                continuation.resume(returning: .success(value))
            } catch {
                continuation.resume(returning: .failure(error))
            }
        case "rpc_error":
            guard let id = frame["id"] as? String, let continuation = pendingRPCs.removeValue(forKey: id) else { return }
            continuation.resume(returning: .failure(BackendError(message: frame["error"] as? String ?? "Streamy couldn’t complete that.",
                                                                  code: frame["code"] as? String)))
        case "auth_error":
            Self.log.error("Live connection refused: \(frame["error"] as? String ?? "", privacy: .public)")
            connectionLost(generation: current)
        case "update":
            guard let id = frame["id"] as? String, let subscription = subscriptions[id],
                  let value = try? JSONSerialization.data(withJSONObject: frame["value"] ?? NSNull(), options: .fragmentsAllowed)
            else { return }
            subscription.onValue(value)
        case "sub_error":
            guard let id = frame["id"] as? String, let subscription = subscriptions.removeValue(forKey: id) else { return }
            subscription.onError?(BackendError(message: frame["error"] as? String ?? "The live update failed."))
        default:
            break
        }
    }

    private func connectionLost(generation current: Int) {
        guard generation == current else { return }
        closeSocket()
        scheduleReconnect(generation: generation)
    }

    /// Reconnects after 1, 2, 4… up to 30 seconds, while something is still subscribed.
    private func scheduleReconnect(generation current: Int) {
        guard !subscriptions.isEmpty, reconnectTask == nil else { return }
        let delay = min(30.0, pow(2.0, Double(attempt)))
        attempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.reconnectTask = nil
            self.connectIfNeeded()
        }
    }

    /// Ping every 25 seconds. Each ping requires a pong within 10 seconds.
    private func startKeepalive(generation current: Int) {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                self.sendPing(generation: current)
            }
        }
    }

    /// Fires 5 quick pings right after authenticating so the clock offset is accurate within a second.
    private func calibrateClock(generation current: Int) {
        calibrationTask?.cancel()
        calibrationTask = Task { [weak self] in
            for index in 0..<5 {
                if index > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                guard !Task.isCancelled, let self, self.generation == current, self.isAuthenticated else { return }
                self.sendPing(generation: current)
            }
        }
    }

    private func sendSubscribe(_ id: String) {
        guard let subscription = subscriptions[id] else { return }
        send(["type": "subscribe", "id": id, "fn": subscription.fn, "args": Self.jsonObject(subscription.args)])
    }

    private func send(_ frame: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: frame) else { return }
        let current = generation
        socket.send(.string(String(decoding: data, as: UTF8.self))) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.connectionLost(generation: current) }
        }
    }

    // MARK: JSON

    /// Turns call arguments into JSON values, leaving out empty optionals.
    static func jsonObject(_ args: [String: Any]) -> [String: Any] {
        args.compactMapValues(jsonValue)
    }

    private static func jsonValue(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let wrapped = mirror.children.first?.value else { return nil }
            return jsonValue(wrapped)
        }
        switch value {
        case let dictionary as [String: Any]: return jsonObject(dictionary)
        case let array as [Any]: return array.map { jsonValue($0) ?? NSNull() }
        case let date as Date: return date.timeIntervalSince1970 * 1000
        case let url as URL: return url.absoluteString
        default: return value
        }
    }

    /// Reads `value` from a `{"value": …}` reply. A missing value reads as null, so optional results work.
    private static func decodeValue<T: Decodable>(_ type: T.Type, fromReply data: Data) throws -> T {
        let reply = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any]
        let value = try JSONSerialization.data(withJSONObject: reply?["value"] ?? NSNull(), options: .fragmentsAllowed)
        return try JSONDecoder().decode(T.self, from: value)
    }
}

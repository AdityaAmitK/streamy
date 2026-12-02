import Combine
import ConvexMobile
import Foundation
import Observation
import os

/// Stores report local edits here; AccountSync sends them to the account once it runs. Edits applied from the account
/// are not reported back, so a remote change never echoes.
@MainActor enum SyncChanges {
    /// Edits made before sync starts (or while signed out) wait here, so none is lost.
    private static var waiting: [(type: String, saved: [String], deleted: [String])] = []
    static var handler: ((_ type: String, _ saved: [String], _ deleted: [String]) -> Bool)?
    static func report(_ type: String, saved: [String] = [], deleted: [String] = []) {
        guard !saved.isEmpty || !deleted.isEmpty else { return }
        if handler?(type, saved, deleted) != true { waiting.append((type, saved, deleted)) }
    }
    static func flush() {
        let pending = waiting
        waiting = []
        for change in pending { report(change.type, saved: change.saved, deleted: change.deleted) }
    }
    static func discardWaiting() { waiting = [] }
}

/// A local store whose items sync as whole JSON payloads, one account row per item. The newest `modified` wins.
@MainActor protocol SyncSource: AnyObject {
    var syncType: String { get }
    var syncIDs: [String] { get }
    func syncPayload(for id: String) -> (data: Data, modified: Date)?
    /// Returns the local modification date of an item, used to keep a newer local edit over an older remote one.
    func syncModified(for id: String) -> Date?
    func applySynced(id: String, data: Data, modified: Date)
    func applySyncedDeletion(id: String)
    /// Empties the local copy when a different account signs in on this device.
    func resetSynced()
}

/// The Convex client is driven by its own Rust runtime and is safe to call from any task.
extension ConvexClient: @unchecked @retroactive Sendable {}

/// Hands the Streamy account's access token to Convex and renews it when Convex asks.
final class StreamyConvexAuth: AuthProvider, @unchecked Sendable {
    struct SignedOut: LocalizedError { var errorDescription: String? { "Not signed in." } }
    func login(onIdToken: @Sendable @escaping (String?) -> Void) async throws -> String { try await token() }
    func loginFromCache(onIdToken: @Sendable @escaping (String?) -> Void) async throws -> String { try await token() }
    func logout() async throws {}
    func extractIdToken(from authResult: String) -> String { authResult }
    private func token() async throws -> String {
        guard let token = await StreamyAccount.shared.validAccessToken() else { throw SignedOut() }
        return token
    }
}

/// The Streamy account (Convex) is the only home of the watchlist, history, followed series, synced settings and the
/// device list. Each store keeps a local JSON copy so the app opens instantly and works offline; this keeps that copy
/// in step with the account in both directions, live while the app runs.
@MainActor @Observable
final class AccountSync {
    static let shared = AccountSync()
    static let log = Logger(subsystem: "com.aditya.streamy", category: "AccountSync")

    private(set) var status = "Signed out"
    private(set) var isRunning = false
    private(set) var isSyncingNow = false
    /// True from sign-in until this account's data has arrived (or loading gave up), so the app waits for it.
    private(set) var isLoading = false

    @ObservationIgnored let client: ConvexClientWithAuth<String>? = StreamyRelay.apiURL.map {
        ConvexClientWithAuth(deploymentUrl: $0.absoluteString, authProvider: StreamyConvexAuth())
    }
    @ObservationIgnored private var sources: [String: SyncSource] = [:]
    @ObservationIgnored private var account: String?
    @ObservationIgnored private var changes: AnyCancellable?
    @ObservationIgnored private var subscribedCursor: Double?
    @ObservationIgnored private var pushTask: Task<Void, Never>?
    @ObservationIgnored private var loadingTimeout: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var onConnected: [() -> Void] = []

    private static let ownerKey = "accountSyncOwner"
    private static let cursorKey = "accountSyncCursor"
    private static let pendingKey = "accountSyncPending"
    private static let uploadedKey = "accountSyncUploadedLibrary"
    private static let separator: Character = "\u{1F}"

    private init() {}

    func configure(sources: [SyncSource]) {
        for source in sources { self.sources[source.syncType] = source }
    }

    /// Runs something (device registration, play-request watching) whenever an account connects.
    func whenConnected(_ action: @escaping () -> Void) {
        onConnected.append(action)
        if isRunning { action() }
    }

    // MARK: Account changes

    /// Follows the signed-in account: starts syncing for it, or stops when signed out.
    func follow(account id: String?) async {
        guard id != account else { return }
        stop()
        account = id
        guard let id, let client else {
            status = "Signed out"
            SyncChanges.handler = nil
            return
        }
        let defaults = UserDefaults.standard
        if let owner = defaults.string(forKey: Self.ownerKey), owner != id {
            // A different account signed in: the previous account's copy must not leak into this one.
            SyncChanges.handler = nil
            SyncChanges.discardWaiting()
            for source in sources.values { source.resetSynced() }
            defaults.removeObject(forKey: Self.pendingKey)
            defaults.set(0.0, forKey: Self.cursorKey)
        }
        // With no owner yet (the first sign-in, including devices that synced through iCloud before), the library on
        // this device is the person's own: it is kept and uploaded below, never emptied.
        defaults.set(id, forKey: Self.ownerKey)
        isLoading = true
        status = "Connecting…"
        loadingTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self, self.isLoading else { return }
            self.isLoading = false
            if self.status == "Connecting…" { self.status = "Waiting for a connection" }
        }
        if case .failure(let error) = await client.loginFromCache() {
            // Offline at launch or the session couldn't be renewed: nothing can sync yet, so try again shortly
            // instead of running unauthenticated for the rest of the session.
            Self.log.error("Convex sign-in failed: \(error.localizedDescription, privacy: .public)")
            guard account == id else { return }
            loadingTimeout?.cancel()
            isLoading = false
            status = "Can’t reach your account. Retrying…"
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, self.account == id else { return }
                // Detach this task first: following again stops (and would otherwise cancel) the retry it runs in.
                self.retryTask = nil
                self.account = nil
                await self.follow(account: id)
            }
            return
        }
        guard account == id else { return }
        isRunning = true
        SyncChanges.handler = { [weak self] type, saved, deleted in
            guard let self, self.isRunning else { return false }
            self.enqueue(type: type, saved: saved, deleted: deleted)
            return true
        }
        SyncChanges.flush()
        // Once per account on this device, send every local item. Items only reach the account when they change, so
        // without this a library that existed before sign-in (or before sync moved to Streamy's account) would stay
        // on this device. The server keeps whichever copy of an item was modified last.
        let uploadedKey = "\(Self.uploadedKey)-\(id)"
        if !defaults.bool(forKey: uploadedKey) {
            for source in sources.values { enqueue(type: source.syncType, saved: source.syncIDs, deleted: []) }
            defaults.set(true, forKey: uploadedKey)
        }
        // If local data files were wiped (e.g. macOS reinstall where UserDefaults survived), reset the cursor
        // so the full library is pulled down from the account instead of only future changes.
        let hasLocalItems = sources.values.contains { $0.syncType != "Settings" && !$0.syncIDs.isEmpty }
        if !hasLocalItems && defaults.double(forKey: Self.cursorKey) > 0 {
            defaults.set(0.0, forKey: Self.cursorKey)
        }
        subscribe(after: defaults.double(forKey: Self.cursorKey))
        schedulePush(after: .zero)
        for action in onConnected { action() }
    }

    /// Called just before signing out, while the account can still be reached.
    func prepareForSignOut() async {
        #if os(macOS)
        await WatchPartyStore.shared.leaveParty()
        #endif
        await pushNow()
        await DeviceDirectory.shared.unregister()
    }

    private func stop() {
        #if os(macOS)
        WatchPartyStore.shared.teardownForSessionLoss()
        #endif
        changes = nil
        subscribedCursor = nil
        pushTask?.cancel()
        loadingTimeout?.cancel()
        retryTask?.cancel()
        isRunning = false
        isLoading = false
        if account != nil { Task { [client] in await client?.logout() } }
    }

    /// Runs `action` after a short pause if the same account is still connected. Live subscriptions end on their
    /// first error, so each one restarts itself through this.
    func retrySoon(_ action: @escaping @MainActor () -> Void) {
        let id = account
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, self.isRunning, self.account == id else { return }
            action()
        }
    }

    // MARK: Pulling

    private struct Change: Decodable {
        let type: String
        let itemId: String
        let data: String
        let deleted: Bool
        let modified: Double
        let seq: Double
    }
    private static let pageSize = 200

    private func subscribe(after cursor: Double) {
        guard let client, subscribedCursor != cursor else { return }
        subscribedCursor = cursor
        changes = client.subscribe(to: "sync:changes", with: ["since": cursor], yielding: [Change].self)
            .receive(on: DispatchQueue.main)
            .sink(receiveCompletion: { [weak self] completion in
                guard case .failure(let error) = completion else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Self.log.error("Sync feed ended: \(error.localizedDescription, privacy: .public)")
                    self.status = "Sync error: \(error.localizedDescription)"
                    self.subscribedCursor = nil
                    self.retrySoon { self.subscribe(after: UserDefaults.standard.double(forKey: Self.cursorKey)) }
                }
            }, receiveValue: { [weak self] page in
                MainActor.assumeIsolated { self?.apply(page) }
            })
    }

    private func apply(_ page: [Change]) {
        for change in page {
            guard let source = sources[change.type] else { continue }
            let remote = Date(timeIntervalSince1970: change.modified / 1000)
            // A newer local edit (still waiting to upload, or our own write coming back) stays.
            if let local = source.syncModified(for: change.itemId), local.timeIntervalSince1970 * 1000 >= change.modified - 0.5 { continue }
            if change.deleted {
                if source.syncIDs.contains(change.itemId) { source.applySyncedDeletion(id: change.itemId) }
            } else {
                source.applySynced(id: change.itemId, data: Data(change.data.utf8), modified: remote)
            }
        }
        let cursor = page.map(\.seq).max() ?? UserDefaults.standard.double(forKey: Self.cursorKey)
        UserDefaults.standard.set(cursor, forKey: Self.cursorKey)
        if page.count < Self.pageSize {
            if isLoading { isLoading = false; loadingTimeout?.cancel() }
            status = "Up to date"
        } else {
            status = "Loading your library…"
        }
        subscribe(after: cursor)
    }

    // MARK: Pushing

    private var pending: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.pendingKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingKey) }
    }

    private func enqueue(type: String, saved: [String], deleted: [String]) {
        var queue = pending
        // The latest state of each item is read when sending, so one entry per item is enough.
        for id in saved + deleted {
            let key = "\(type)\(Self.separator)\(id)"
            // Edited while a send is under way: that send may carry the older state, so the item stays queued.
            if isPushing { editedDuringPush.insert(key) }
            if !queue.contains(key) { queue.append(key) }
        }
        pending = queue
        schedulePush(after: .milliseconds(800))
    }

    /// Debounces sends. Only the wait is cancelled by a newer edit; a send already under way always finishes, so a
    /// steady stream of edits (playback progress is reported every few seconds) can't keep cancelling it.
    private func schedulePush(after delay: Duration) {
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await Task { await self.pushNow() }.value
        }
    }

    @ObservationIgnored private var isPushing = false
    @ObservationIgnored private var pushAgain = false
    @ObservationIgnored private var editedDuringPush = Set<String>()

    private func pushNow() async {
        guard isRunning, let client else { return }
        // One send at a time; edits that arrive meanwhile go out right after it.
        guard !isPushing else { pushAgain = true; return }
        isPushing = true
        editedDuringPush = []
        defer {
            isPushing = false
            if pushAgain { pushAgain = false; schedulePush(after: .zero) }
        }
        let queue = pending
        guard !queue.isEmpty else { return }
        var items: [ConvexEncodable?] = []
        for key in queue {
            let parts = key.split(separator: Self.separator, maxSplits: 1).map(String.init)
            guard parts.count == 2, let source = sources[parts[0]] else { continue }
            let entry: [String: ConvexEncodable?]
            if let payload = source.syncPayload(for: parts[1]) {
                entry = ["type": parts[0], "itemId": parts[1], "data": String(decoding: payload.data, as: UTF8.self),
                         "deleted": false, "modified": payload.modified.timeIntervalSince1970 * 1000]
            } else {
                entry = ["type": parts[0], "itemId": parts[1], "data": "", "deleted": true,
                         "modified": Date().timeIntervalSince1970 * 1000]
            }
            items.append(entry)
        }
        do {
            for start in stride(from: 0, to: items.count, by: 100) {
                try await client.mutation("sync:push", with: ["items": Array(items[start..<min(start + 100, items.count)])])
            }
            let sent = Set(queue)
            let edited = editedDuringPush
            pending = pending.filter { !sent.contains($0) || edited.contains($0) }
        } catch {
            Self.log.error("Sync push failed: \(error.localizedDescription, privacy: .public)")
            status = "Couldn’t save changes: \(error.localizedDescription)"
            schedulePush(after: .seconds(30))
        }
    }

    // MARK: Settings controls

    /// Sends all local items and re-reads the entire account from the beginning so missing items are recovered.
    func syncNow() async {
        guard isRunning else { return }
        isSyncingNow = true
        defer { isSyncingNow = false }
        for source in sources.values { enqueue(type: source.syncType, saved: source.syncIDs, deleted: []) }
        await pushNow()
        UserDefaults.standard.set(0.0, forKey: Self.cursorKey)
        subscribedCursor = nil
        subscribe(after: 0)
    }
}

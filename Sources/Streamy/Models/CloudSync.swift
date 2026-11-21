import CloudKit
import CryptoKit
import Foundation
import Observation
import os

/// Stores report local edits here; CloudSync forwards them to iCloud once it runs. Edits applied from iCloud are not
/// reported back, so a remote change never echoes.
@MainActor enum SyncChanges {
    /// Edits made before sync starts (or while it is off) wait here, so none is lost.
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
}

/// A local store whose items sync as whole JSON payloads, one CloudKit record per item. The newest `modified` wins.
@MainActor protocol SyncSource: AnyObject {
    var syncType: String { get }
    var syncIDs: [String] { get }
    func syncPayload(for id: String) -> (data: Data, modified: Date)?
    /// Returns the local modification date of an item, used to keep a newer local edit over an older remote one.
    func syncModified(for id: String) -> Date?
    func applySynced(id: String, data: Data, modified: Date)
    func applySyncedDeletion(id: String)
}

/// Syncs the watchlist, history, followed series, devices and settings through the user's private iCloud database
/// with CKSyncEngine. The JSON files stay the local source of truth, so everything works offline or signed out.
@MainActor @Observable
final class CloudSync {
    nonisolated static let containerID = "iCloud.com.aditya.streamy"
    nonisolated static let zoneID = CKRecordZone.ID(zoneName: "Streamy", ownerName: CKCurrentUserDefaultName)

    private(set) var status = "Starting iCloud sync…" { didSet { Self.log.notice("\(self.status, privacy: .public)") } }
    private static let log = Logger(subsystem: "com.aditya.streamy", category: "sync")
    private(set) var isRunning = false
    private(set) var isSyncingNow = false

    @ObservationIgnored private var sources: [String: SyncSource] = [:]
    @ObservationIgnored private var engine: CKSyncEngine?
    @ObservationIgnored private var metadata = Metadata()
    @ObservationIgnored private var applyingRemote = false
    @ObservationIgnored private let metadataFile = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("sync-state.json")

    private struct Metadata: Codable {
        var engineState: CKSyncEngine.State.Serialization?
        var systemFields: [String: Data] = [:]
        var uploadedLocalData = false
        var accountID: String?
        /// Development and Production are separate databases with the same account, so state is kept per environment.
        var environment: String?
    }

    /// The CloudKit environment this build talks to, named in its entitlements. iOS builds always use Production.
    static var environment: String {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-environment" as CFString, nil) as? String
        else { return "Development" }
        return value
        #else
        return "Production"
        #endif
    }

    /// The running instance, for settings screens that show its status.
    static weak var current: CloudSync?

    init(sources: [SyncSource]) {
        Self.current = self
        for source in sources { self.sources[source.syncType] = source }
        if let data = try? Data(contentsOf: metadataFile), let saved = try? JSONDecoder().decode(Metadata.self, from: data) { metadata = saved }
        SyncChanges.handler = { [weak self] type, saved, deleted in self?.queue(type: type, saved: saved, deleted: deleted) ?? false }
    }

    /// CloudKit traps when the app lacks the iCloud entitlement, as in plain `swift build` runs; sync then stays off.
    static var isEntitled: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) != nil
        #else
        return true
        #endif
    }

    @ObservationIgnored private var starting: Task<Void, Never>?

    /// Starts the engine when iCloud is available. Safe to call again, for example after the account changes; calls
    /// that overlap (every window starts sync at launch) share one start, so only one engine ever exists.
    func start() async {
        if let starting { return await starting.value }
        guard engine == nil else { return }
        let task = Task { await startEngine() }
        starting = task
        await task.value
        starting = nil
    }

    private func startEngine() async {
        guard Self.isEntitled else { status = "iCloud sync needs a signed build of Streamy."; return }
        let container = CKContainer(identifier: Self.containerID)
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: status = "iCloud sync is off: sign in to iCloud in System Settings."; return
            case .restricted: status = "iCloud sync is restricted on this device."; return
            default: status = "iCloud sync is unavailable right now."; return
            }
            let accountID = try await container.userRecordID().recordName
            if metadata.accountID != accountID || metadata.environment != Self.environment {
                // Another Apple ID or CloudKit environment: start clean and upload this device's data to it.
                metadata = Metadata(accountID: accountID, environment: Self.environment)
                persist()
            }
        } catch {
            status = "iCloud sync is unavailable: \(error.localizedDescription)"
            return
        }
        let configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                       stateSerialization: metadata.engineState, delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        isRunning = true
        status = "iCloud sync is on."
        if !metadata.uploadedLocalData {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
            for source in sources.values {
                engine.state.add(pendingRecordZoneChanges: source.syncIDs.map { .saveRecord(recordID(source.syncType, $0)) })
            }
            metadata.uploadedLocalData = true
            persist()
        }
        SyncChanges.flush()
    }

    /// Pulls changes now: at launch and whenever the app comes to the front.
    func refresh() async {
        await start()
        guard let engine else { return }
        do {
            // Ask for the zone itself first. The database-wide change feed (and the pushes that drive it) can stall on
            // a device, which then keeps sending its own edits but never receives anyone else's.
            try await engine.fetchChanges(.init(scope: .zoneIDs([Self.zoneID])))
            try await engine.fetchChanges()
        } catch is CancellationError {
            // A newer fetch (launch and foreground can overlap) replaced this one; it is not a failure.
        } catch {
            status = "iCloud couldn't fetch changes: \(error.localizedDescription)"
        }
    }

    func syncNow() async {
        guard !isSyncingNow else { return }
        isSyncingNow = true
        defer { isSyncingNow = false }
        await refresh()
        guard let engine else { return }
        do {
            try await engine.sendChanges()
        } catch {
            status = "iCloud couldn't send changes: \(error.localizedDescription)"
        }
    }

    /// Returns false when sync isn't running yet, so the change waits in SyncChanges.
    private func queue(type: String, saved: [String], deleted: [String]) -> Bool {
        if applyingRemote { return true }
        guard let engine else { return false }
        engine.state.add(pendingRecordZoneChanges: saved.map { .saveRecord(recordID(type, $0)) } + deleted.map { .deleteRecord(recordID(type, $0)) })
        return true
    }

    // MARK: Records

    private func recordID(_ type: String, _ id: String) -> CKRecord.ID {
        let digest = SHA256.hash(data: Data("\(type)|\(id)".utf8)).map { String(format: "%02x", $0) }.joined()
        return CKRecord.ID(recordName: "\(type)-\(digest.prefix(40))", zoneID: Self.zoneID)
    }

    private func source(for recordID: CKRecord.ID) -> SyncSource? {
        recordID.recordName.split(separator: "-").first.flatMap { sources[String($0)] }
    }

    private func localID(for recordID: CKRecord.ID, in source: SyncSource) -> String? {
        source.syncIDs.first { self.recordID(source.syncType, $0) == recordID }
    }

    private func record(for recordID: CKRecord.ID) -> CKRecord? {
        guard let source = source(for: recordID), let id = localID(for: recordID, in: source),
              let payload = source.syncPayload(for: id) else { return nil }
        let record = metadata.systemFields[recordID.recordName].flatMap(Self.decodeSystemFields)
            ?? CKRecord(recordType: source.syncType, recordID: recordID)
        record["id"] = id
        record["payload"] = payload.data
        record["modified"] = payload.modified
        return record
    }

    private func remember(_ record: CKRecord) {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        metadata.systemFields[record.recordID.recordName] = coder.encodedData
    }

    private static func decodeSystemFields(_ data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    /// Applies a remote record unless this device holds a newer edit of the same item.
    private func apply(_ record: CKRecord) {
        remember(record)
        guard let source = sources[record.recordType], let id = record["id"] as? String,
              let data = record["payload"] as? Data, let modified = record["modified"] as? Date else { return }
        // A deletion made here and not yet sent wins over an edit from elsewhere.
        if engine?.state.pendingRecordZoneChanges.contains(.deleteRecord(record.recordID)) == true { return }
        if let local = source.syncModified(for: id), local > modified {
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
            return
        }
        applyingRemote = true
        source.applySynced(id: id, data: data, modified: modified)
        applyingRemote = false
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(metadata) { try? data.write(to: metadataFile, options: .atomic) }
    }
}

extension CloudSync: CKSyncEngineDelegate {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            metadata.engineState = update.stateSerialization
        case .accountChange(let change):
            if case .signIn = change.changeType { break }
            // Signed out or switched: keep local data, forget this account's sync state.
            engine = nil
            isRunning = false
            metadata = Metadata()
            status = "iCloud account changed. Sync restarts when you're signed in."
        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications { apply(modification.record) }
            for deletion in changes.deletions {
                metadata.systemFields[deletion.recordID.recordName] = nil
                guard let source = source(for: deletion.recordID), let id = localID(for: deletion.recordID, in: source) else { continue }
                applyingRemote = true
                source.applySyncedDeletion(id: id)
                applyingRemote = false
            }
        case .sentRecordZoneChanges(let sent):
            for record in sent.savedRecords { remember(record) }
            if !sent.savedRecords.isEmpty || !sent.deletedRecordIDs.isEmpty {
                status = "iCloud sync is on. Last sent \(Date().formatted(date: .omitted, time: .shortened))."
            }
            for id in sent.deletedRecordIDs { metadata.systemFields[id.recordName] = nil }
            Self.log.notice("sent \(sent.savedRecords.count) saved, \(sent.deletedRecordIDs.count) deleted, \(sent.failedRecordSaves.count) failed")
            for failure in sent.failedRecordSaves {
                let recordID = failure.record.recordID
                Self.log.error("save failed \(recordID.recordName, privacy: .public): \(failure.error.code.rawValue) \(failure.error.localizedDescription, privacy: .public)")
                switch failure.error.code {
                case .serverRecordChanged:
                    if let server = failure.error.serverRecord { apply(server) }
                case .zoneNotFound:
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                    syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
                case .unknownItem:
                    metadata.systemFields[recordID.recordName] = nil
                    syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
                default:
                    status = "iCloud sync hit an error: \(failure.error.localizedDescription)"
                }
            }
        case .sentDatabaseChanges(let sent):
            if let failure = sent.failedZoneSaves.first { status = "iCloud sync couldn't set up its storage: \(failure.error.localizedDescription)" }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == Self.zoneID }) {
                // The zone was deleted (for example from iCloud settings): upload this device's data again.
                metadata.systemFields = [:]
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                for source in sources.values {
                    syncEngine.state.add(pendingRecordZoneChanges: source.syncIDs.map { .saveRecord(recordID(source.syncType, $0)) })
                }
            }
        default:
            break
        }
        persist()
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        // The batch builder runs off the main actor, so build the records here first.
        var records: [CKRecord.ID: CKRecord] = [:]
        for case .saveRecord(let recordID) in pending { records[recordID] = record(for: recordID) }
        let built = records
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { built[$0] }
    }
}

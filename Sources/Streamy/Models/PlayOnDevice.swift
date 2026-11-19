import CloudKit
import Foundation
import Observation

/// An iPhone or iPad running Streamy, listed on the Mac as a "Play on" target. Synced like any other item.
struct StreamyDevice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var model: String
    var lastSeen: Date
}

/// The devices that can receive "Play on" requests, persisted in devices.json and synced through CloudSync.
@MainActor @Observable
final class DeviceDirectory: SyncSource {
    static let shared = DeviceDirectory()
    private(set) var devices: [StreamyDevice] = []
    @ObservationIgnored private let file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("devices.json")

    private init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([StreamyDevice].self, from: data) { devices = saved }
    }

    /// Lists this device (iOS) so the Mac can offer it. Called on each launch; refreshes the name and last-seen date.
    func register(_ device: StreamyDevice) {
        devices.removeAll { $0.id == device.id }
        devices.append(device)
        save()
        SyncChanges.report(syncType, saved: [device.id])
    }

    func forget(id: String) {
        devices.removeAll { $0.id == id }
        save()
        SyncChanges.report(syncType, deleted: [id])
    }

    private func save() { try? JSONEncoder().encode(devices).write(to: file, options: .atomic) }

    var syncType: String { "Device" }
    var syncIDs: [String] { devices.map(\.id) }
    func syncModified(for id: String) -> Date? { devices.first { $0.id == id }?.lastSeen }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let device = devices.first(where: { $0.id == id }), let data = try? JSONEncoder().encode(device) else { return nil }
        return (data, device.lastSeen)
    }
    func applySynced(id: String, data: Data, modified: Date) {
        guard let device = try? JSONDecoder().decode(StreamyDevice.self, from: data) else { return }
        devices.removeAll { $0.id == device.id }
        devices.append(device)
        save()
    }
    func applySyncedDeletion(id: String) { devices.removeAll { $0.id == id }; save() }
}

/// Mac → iPhone/iPad hand-off. The Mac saves a PlayRequest record; the target device holds a query subscription that
/// shows it as a notification, and tapping it opens the title in that device's own streaming app.
enum PlayRequests {
    static let recordType = "PlayRequest"
    /// Requests older than this are ignored and deleted rather than opened.
    static let lifetime: TimeInterval = 3600
    static var database: CKDatabase { CKContainer(identifier: CloudSync.containerID).privateCloudDatabase }

    static func send(title: String, url: URL, to device: StreamyDevice) async throws {
        let record = CKRecord(recordType: recordType)
        record["deviceID"] = device.id
        record["title"] = title
        record["url"] = url.absoluteString
        record["createdAt"] = Date()
        _ = try await database.save(record)
    }

    static func subscriptionID(for deviceID: String) -> String { "play-\(deviceID)" }

    /// Installs (once per device) the subscription that turns a new PlayRequest for this device into an alert.
    static func subscribe(deviceID: String) async throws {
        let id = subscriptionID(for: deviceID)
        if (try? await database.subscription(for: id)) != nil { return }
        let subscription = CKQuerySubscription(recordType: recordType, predicate: NSPredicate(format: "deviceID == %@", deviceID),
                                               subscriptionID: id, options: [.firesOnRecordCreation])
        let info = CKSubscription.NotificationInfo()
        info.titleLocalizationKey = "Play on this device"
        info.alertLocalizationKey = "%1$@"
        info.alertLocalizationArgs = ["title"]
        info.desiredKeys = ["title", "url", "createdAt"]
        info.soundName = "default"
        subscription.notificationInfo = info
        _ = try await database.save(subscription)
    }

    /// Reads a tapped notification. Returns the link to open, or nil when it is not a PlayRequest or has expired.
    /// The request record is deleted either way.
    static func link(fromNotification userInfo: [AnyHashable: Any]) async -> URL? {
        guard let notification = CKQueryNotification(fromRemoteNotificationDictionary: userInfo),
              let recordID = notification.recordID else { return nil }
        _ = try? await database.deleteRecord(withID: recordID)
        let fields = notification.recordFields ?? [:]
        if let created = fields["createdAt"] as? Date, Date().timeIntervalSince(created) > lifetime { return nil }
        return (fields["url"] as? String).flatMap(URL.init(string:))
    }
}

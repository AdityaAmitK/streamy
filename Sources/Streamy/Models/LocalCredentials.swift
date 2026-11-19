import Foundation

@MainActor
enum LocalCredentials {
    /// Posted after a credential is saved or removed, so iCloud sync can carry it to other devices.
    static let changed = Notification.Name("StreamyLocalCredentialsChanged")

    private static var file: URL {
        FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent(".env")
    }

    static func get(_ key: String) -> String? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let prefix = "\(key)="
        return text.components(separatedBy: .newlines).first { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func set(_ key: String, value: String?) throws {
        let manager = FileManager.default
        let directory = file.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var lines: [String] = []
        if manager.fileExists(atPath: file.path) {
            lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
        }
        lines.removeAll { $0.hasPrefix("\(key)=") || $0.isEmpty }
        if let value { lines.append("\(key)=\(value)") }
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}

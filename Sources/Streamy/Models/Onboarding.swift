import Foundation

/// First-run setup: which streaming services the person uses and where they watch.
///
/// `onboardingCompleted` travels with the other synced settings (`SyncedSettings.boolKeys`), so finishing setup on one
/// device skips it on the rest once iCloud delivers it. Devices that already have services or a region configured —
/// installs from before setup existed, or settings that arrived from another device — count as set up too.
@MainActor
enum Onboarding {
    static let completedKey = "onboardingCompleted"
    /// Any of these written means someone already chose services or a region, here or on another device.
    private static let configuredKeys = ["visibleServices", "serviceOrder", "catalogCountry"]

    static func isComplete(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: completedKey) || configuredKeys.contains { defaults.object(forKey: $0) != nil }
    }

    /// The device's region when it is a real country, so availability matches where the person is.
    static var suggestedCountry: String {
        if let code = Locale.current.region?.identifier, code.count == 2, code.allSatisfy(\.isLetter) { return code }
        return "IN"
    }

    static var countryCodes: [String] {
        Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
            .sorted { countryName($0).localizedStandardCompare(countryName($1)) == .orderedAscending }
    }

    static func countryName(_ code: String) -> String { Locale.current.localizedString(forRegionCode: code) ?? code }

    /// The regional-indicator pair for a two-letter code, which the system renders as that country's flag.
    static func flag(_ code: String) -> String {
        String(String.UnicodeScalarView(code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }))
    }

    /// Writes the choices into the settings the rest of the app already reads. Chosen services move to the front of
    /// the sidebar order, keeping their relative order; unchosen ones stay available to turn on later.
    static func finish(services chosen: [StreamingService], country: String, defaults: UserDefaults = .standard) {
        guard !chosen.isEmpty else { return }
        let all = StreamingService.ordered(defaults.string(forKey: "serviceOrder") ?? "")
        let order = chosen + all.filter { !chosen.contains($0) }
        defaults.set(order.map(\.rawValue).joined(separator: ","), forKey: "serviceOrder")
        defaults.set(chosen.map(\.rawValue).joined(separator: ","), forKey: "visibleServices")
        defaults.set(country, forKey: "catalogCountry")
        defaults.set(true, forKey: completedKey)
    }
}

import Foundation

/// First-run setup: which streaming services the person uses and where they watch.
///
/// Setup runs once per Streamy account. The accounts that finished it (`onboardedAccounts`, comma-joined account IDs)
/// travel with the other synced settings, so finishing on one device skips it on the rest once the account delivers them.
/// Setup starts from the device's current services and region, so an account on an already set-up device just confirms.
@MainActor
enum Onboarding {
    static let completedKey = "onboardingCompleted"
    static let accountsKey = "onboardedAccounts"
    /// The person chose "Sign Up Later" on the welcome screen, so setup and the app run without an account until they
    /// sign in. Kept on this device only (not a synced setting), like the web app's `streamy.signInDeferred`.
    static let signInDeferredKey = "signInDeferred"
    /// "Retake Onboarding" in Settings: shows setup again even where it would count as done. Device-only.
    static let requestedKey = "onboardingRequested"
    /// Any of these written means someone already chose services or a region, here or on another device.
    private static let configuredKeys = ["visibleServices", "serviceOrder", "catalogCountry"]

    /// Without an account (no Streamy backend), any configured services or region count as set up.
    static func isComplete(account: String?, _ defaults: UserDefaults = .standard) -> Bool {
        if defaults.bool(forKey: requestedKey) { return false }
        guard let account else { return defaults.bool(forKey: completedKey) || configuredKeys.contains { defaults.object(forKey: $0) != nil } }
        return onboardedAccounts(defaults).contains(account)
    }

    private static func onboardedAccounts(_ defaults: UserDefaults) -> [String] {
        (defaults.string(forKey: accountsKey) ?? "").split(separator: ",").map(String.init)
    }

    /// The services already shown on this device, so a second account (or a returning one) starts from them.
    static var currentServices: Set<StreamingService> {
        guard let visible = UserDefaults.standard.string(forKey: "visibleServices") else { return [] }
        return Set(visible.split(separator: ",").compactMap { StreamingService(rawValue: String($0)) }.filter(StreamingService.allCases.contains))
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
    static func finish(
        services chosen: [StreamingService],
        country: String,
        watchesLiveSports: Bool = false,
        favoriteTeams: [FavoriteTeam]? = nil,
        account: String?,
        defaults: UserDefaults = .standard
    ) {
        guard !chosen.isEmpty else { return }
        let all = StreamingService.ordered(defaults.string(forKey: "serviceOrder") ?? "")
        let order = chosen + all.filter { !chosen.contains($0) }
        defaults.set(order.map(\.rawValue).joined(separator: ","), forKey: "serviceOrder")
        defaults.set(chosen.map(\.rawValue).joined(separator: ","), forKey: "visibleServices")
        defaults.set(country, forKey: "catalogCountry")
        if watchesLiveSports {
            if let favoriteTeams {
                LiveSportsStore.saveFavoriteTeams(favoriteTeams, defaults)
            }
            defaults.set(true, forKey: LiveSportsStore.enabledKey)
        } else {
            LiveSportsStore.saveFavoriteTeams([], defaults)
            defaults.set(false, forKey: LiveSportsStore.enabledKey)
        }
        if let account {
            let accounts = onboardedAccounts(defaults)
            if !accounts.contains(account) { defaults.set((accounts + [account]).joined(separator: ","), forKey: accountsKey) }
        }
        defaults.set(true, forKey: completedKey)
        defaults.set(false, forKey: requestedKey)
    }

    /// Setup finished without an account ("Sign Up Later") counts for the account signed in afterwards: the choices
    /// made here are kept and uploaded to it, so setup isn't asked again.
    static func adoptSignedOutSetup(account: String, defaults: UserDefaults = .standard) {
        guard defaults.bool(forKey: completedKey), !defaults.bool(forKey: requestedKey) else { return }
        let accounts = onboardedAccounts(defaults)
        if !accounts.contains(account) { defaults.set((accounts + [account]).joined(separator: ","), forKey: accountsKey) }
    }

    /// Re-opens first-run onboarding for the active account so setup choices can be reviewed or tested.
    static func reset(account: String?, defaults: UserDefaults = .standard) {
        if let account {
            let remaining = onboardedAccounts(defaults).filter { $0 != account }
            defaults.set(remaining.joined(separator: ","), forKey: accountsKey)
        }
        defaults.set(false, forKey: completedKey)
        defaults.set(true, forKey: requestedKey)
    }
}

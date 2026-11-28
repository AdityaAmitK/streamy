import SwiftUI
import WebKit

struct SettingsView: View {
    let catalog: CatalogStore
    let store: WebViewStore
    @AppStorage("automaticViewingMode") private var automaticViewing = true
    @AppStorage("homeShowsSubscriptions") private var showsSubscriptions = true
    @AppStorage(LiveSportsStore.enabledKey) private var showsLiveSports = true
    @AppStorage(LiveSportsStore.menuBarKey) private var menuBarSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""
    @AppStorage("unloadIdleServices") private var unloadIdle = false
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var managesSources = false
    @State private var managesTeams = false
    @State private var cricketKey = ""
    @State private var hasCricketKey = LiveSportsStore.shared.hasCricketAPIKey
    @State private var token = ""
    @State private var tmdbAPIKey = ""
    @State private var hasTMDBAPIKey = LocalCredentials.get("TMDB_API_KEY") != nil
    @State private var tmdbAPIKeyError: String?
    @State private var destinationKey = ""
    @AppStorage("destinationMonthlyCap") private var destinationCap = 900
    @AppStorage("defaultStartService") private var defaultStartService = "lastSession"
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var pendingClear: StreamingService?
    @State private var clearMessage: String?
    @State private var pendingRemoval: CredentialRemoval?

    private var visibleSet: Set<String> { Set(visibleServices.split(separator: ",").map(String.init)) }

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { general }
            Tab("Sources", systemImage: "play.rectangle.on.rectangle") { sources }
            Tab("Playback", systemImage: "play.tv") { playback }
            Tab("Discovery", systemImage: "sparkle.magnifyingglass") { discovery }
            Tab("Credits", systemImage: "info.circle") { credits }
        }
        .frame(width: 600)
        .sheet(isPresented: $managesSources) { SourcesView(store: store) }
        .sheet(isPresented: $managesTeams) {
            NavigationStack {
                ScrollView {
                    FavoriteTeamsPicker(
                        selection: Binding(
                            get: { LiveSportsStore.loadFavoriteTeams() },
                            set: {
                                LiveSportsStore.saveFavoriteTeams($0)
                                Task { await LiveSportsStore.shared.refresh(force: true) }
                            }
                        )
                    )
                    .padding()
                }
                .navigationTitle("Favorite Teams")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { managesTeams = false }
                    }
                }
            }
            .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 540)
        }
        .confirmationDialog("Clear website data?", isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }), titleVisibility: .visible, presenting: pendingClear) { service in
            Button("Clear \(service.displayName) Data", role: .destructive) { clearWebsiteData(for: service) }
            Button("Cancel", role: .cancel) { }
        } message: { service in
            Text("Cookies and cached data for \(service.displayName) will be removed. You may need to sign in again.")
        }
    }

    private var general: some View {
        Form {
            AccountSection()
            Section {
                Picker("Open on launch", selection: $defaultStartService) {
                    Text("Last session").tag("lastSession")
                    Text("Home").tag("home")
                    ForEach(store.services) { service in Text(service.displayName).tag(service.rawValue) }
                }
            }
            if let error = store.sessions.error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
            }
            if StreamyAccount.shared.user != nil {
                let sync = AccountSync.shared
                Section("Sync") {
                    LabeledContent("Status", value: sync.status)
                    Button(sync.isSyncingNow ? "Syncing…" : "Sync Now") {
                        Task { await sync.syncNow() }
                    }
                    .disabled(sync.isSyncingNow || !sync.isRunning)
                    Text("Your watchlist, history, followed series and Home settings are saved to your Streamy account and appear on every device you sign in to.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Home") {
                Toggle(isOn: $showsSubscriptions) {
                    Text("Show new videos from YouTube subscriptions")
                    Text("Uses your YouTube sign-in in Streamy. The list refreshes in the background at most every ten minutes.")
                }
            }
            Section("Live Sports") {
                Toggle(isOn: $showsLiveSports) {
                    Text("Show live & upcoming matches on Home")
                    Text("Optional — shows live Football & Cricket scores for your favorite teams with one click to watch.")
                }
                Toggle(isOn: $menuBarSports) {
                    Text("Show live score in Menu Bar")
                    Text("Displays the top live match ticker in the macOS menu bar when your favorite teams are playing.")
                }
                let teamsCount = LiveSportsStore.loadFavoriteTeams().count
                LabeledContent("Favorite Teams", value: teamsCount == 0 ? "None" : "\(teamsCount) selected")
                Button("Choose Favorite Teams…") { managesTeams = true }
                if hasCricketKey {
                    LabeledContent("CricketData.org Key", value: "Saved")
                    Button("Remove Cricket Key", role: .destructive) {
                        LiveSportsStore.shared.removeCricketAPIKey()
                        hasCricketKey = false
                    }
                } else {
                    HStack {
                        SecureField("Optional CricketData.org API key (for live cricket)", text: $cricketKey)
                        Button("Save") {
                            if LiveSportsStore.shared.saveCricketAPIKey(cricketKey) {
                                cricketKey = ""
                                hasCricketKey = true
                                Task { await LiveSportsStore.shared.refresh(force: true) }
                            }
                        }
                        .disabled(cricketKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            Section("Setup") {
                Button("Retake Onboarding…") {
                    Onboarding.reset(account: StreamyAccount.shared.user?.id)
                    NSApp.keyWindow?.close()
                }
                Text("Re-opens the first-run setup flow for services, region, and favorite teams.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Viewing") {
                Toggle(isOn: $automaticViewing) {
                    Text("Enter viewing mode automatically")
                    Text("Hides the sidebar while a title plays. Press ⌘S for navigation; ⇧⌘F turns viewing mode on or off.")
                }
            }
            Section("Ad Blocking (AdGuard)") {
                let blocker = AdGuardBlocker.shared
                Toggle(isOn: Binding(get: { blocker.isEnabled }, set: { blocker.isEnabled = $0 })) {
                    Text("Block ads in built-in players")
                    Text("Applies AdGuard filter lists, cosmetic hiding, and scriptlets across WebKit and Streamy Player. Reload open tabs after changing.")
                }
                HStack {
                    if blocker.isUpdating {
                        ProgressView().controlSize(.small)
                        Text("Updating AdGuard filters…").font(.caption).foregroundStyle(.secondary)
                    } else if let updated = blocker.lastUpdated {
                        Text("\(blocker.ruleCount.formatted()) rules · Updated \(updated.formatted(.relative(presentation: .named)))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Using bundled AdGuard streaming rules")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Update Filters") {
                        Task { await blocker.updateFilters() }
                    }
                    .disabled(blocker.isUpdating)
                }
            }
            Section("Memory") {
                Toggle(isOn: $unloadIdle) {
                    Text("Unload sources after 30 minutes idle")
                    Text("Frees memory but discards unsaved website state. Cookies, the last page, and recorded progress are kept. Active playback is never unloaded.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 380)
    }

    private var sources: some View {
        Form {
            Section {
                ForEach(store.services) { service in
                    Toggle(isOn: Binding(
                        get: { visibleSet.contains(service.rawValue) },
                        set: { enabled in
                            var values = visibleSet
                            if enabled { values.insert(service.rawValue) } else if values.count > 1 { values.remove(service.rawValue) }
                            visibleServices = store.services.filter { values.contains($0.rawValue) }.map(\.rawValue).joined(separator: ",")
                        }
                    )) {
                        HStack(spacing: 10) { ServiceBadge(service: service, size: 22); Text(service.displayName) }
                    }
                }
            } header: {
                Text("Shown in the Sidebar")
            } footer: {
                Button("Manage Sources…") { managesSources = true }.settingsFooter()
            }
            Section {
                ForEach(store.services) { service in
                    LabeledContent {
                        Button("Clear Data…") { pendingClear = service }
                    } label: {
                        Text(service.displayName)
                        if PlaybackEngine.engine(for: service) == .chromium {
                            Text("Plays in Streamy Player, which keeps its own sign-in. To sign out there, use the service’s account menu in the player window.")
                        }
                    }
                }
                if let clearMessage { Text(clearMessage).font(.subheadline).foregroundStyle(.secondary) }
            } header: {
                Text("Website Data")
            } footer: {
                Text("Clearing signs you out and removes cookies and cached website data for that source.")
                    .font(.subheadline).foregroundStyle(.secondary).settingsFooter()
            }
        }
        .formStyle(.grouped)
        .frame(height: 560)
    }

    private var playback: some View {
        Form {
            Section {
                ForEach(store.services) { service in
                    DisclosureGroup {
                        DestinationSetting(service: service)
                        if PlaybackEngine.offersChoice(for: service) { EngineSetting(service: service) }
                        QualitySettings(service: service)
                    } label: {
                        HStack(spacing: 10) { ServiceBadge(service: service, size: 22); Text(service.displayName) }
                    }
                }
            } header: {
                Text("By Source")
            } footer: {
                Text("Quality targets are advisory. Streamy cannot change a provider’s stream quality.")
                    .font(.subheadline).foregroundStyle(.secondary).settingsFooter()
            }
        }
        .formStyle(.grouped)
        .frame(height: 500)
    }

    private var discovery: some View {
        Form {
            Section {
                Picker("Availability country", selection: $country) {
                    ForEach(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }.sorted(), id: \.self) { code in
                        Text(Locale.current.localizedString(forRegionCode: code) ?? code).tag(code)
                    }
                }
            } footer: {
                Text("Used for availability and for matching Home discovery to your sources.").font(.subheadline).foregroundStyle(.secondary).settingsFooter()
            }
            // With Streamy's catalog service, personal keys are not used, so they are only asked for without it.
            if StreamyRelay.baseURL == nil {
            Section {
                SecureField("Access token", text: $token, prompt: Text("Paste a new token"))
                HStack {
                    Button(catalog.configured ? "Replace Token" : "Save Token") { if catalog.saveToken(token) { token = "" } }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.configured { Button("Remove Token…", role: .destructive) { pendingRemoval = .token } }
                    Spacer()
                    Link("Get a Token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                }
                if let error = catalog.error { Text(error).font(.subheadline).foregroundStyle(.red) }
                DisclosureGroup("Advanced") {
                    SecureField("API key (optional)", text: $tmdbAPIKey, prompt: Text("Paste a new key"))
                    HStack {
                        Button(hasTMDBAPIKey ? "Replace API Key" : "Save API Key") {
                            let value = tmdbAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !value.isEmpty, !value.contains("\n"), !value.contains("\r") else {
                                tmdbAPIKeyError = "Enter a valid API key."
                                return
                            }
                            do {
                                try LocalCredentials.set("TMDB_API_KEY", value: value)
                                hasTMDBAPIKey = true; tmdbAPIKey = ""; tmdbAPIKeyError = nil
                            } catch { tmdbAPIKeyError = "Could not save the API key: \(error.localizedDescription)" }
                        }.disabled(tmdbAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if hasTMDBAPIKey { Button("Remove API Key…", role: .destructive) { pendingRemoval = .apiKey } }
                    }
                    if let tmdbAPIKeyError { Text(tmdbAPIKeyError).font(.subheadline).foregroundStyle(.red) }
                    Text("The optional TMDB API key is stored locally and is not currently used.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            } header: {
                Text("Catalog")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(catalog.configured ? "Token saved in Streamy’s local .env file." : "Optional. Library search and source searches work without a token.")
                    Text("Search terms, selected titles, your country, and the catalog provider IDs matched to your enabled sources are sent to the catalog. Viewing history stays on this Mac.")
                }
                .font(.subheadline).foregroundStyle(.secondary).settingsFooter()
            }
            Section {
                SecureField("Developer-portal key", text: $destinationKey, prompt: Text("Paste a new key"))
                HStack {
                    Button(catalog.destinations.configured ? "Replace Key" : "Save Key") { if catalog.destinations.saveKey(destinationKey) { destinationKey = "" } }.disabled(destinationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.destinations.configured { Button("Remove Key…", role: .destructive) { pendingRemoval = .destinationKey } }
                    Spacer()
                    Link("Developer Portal", destination: URL(string: "https://developers.movieofthenight.com")!)
                }
                Stepper("Local monthly cap: \(destinationCap)", value: $destinationCap, in: 1...1000, step: 50)
                LabeledContent("Usage", value: catalog.destinations.usageLabel)
                LabeledContent("Cached titles", value: "\(catalog.destinations.cachedTitles)")
                if let error = catalog.destinations.settingsError { Text(error).font(.subheadline).foregroundStyle(.red) }
            } header: {
                Text("Direct Links to Titles")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(catalog.destinations.configured ? "Key saved in Streamy’s local .env file." : "Add your developer-portal key to enable exact provider links.")
                    Text("Links are fetched only when you choose Get Direct Links on a title, then reused for seven days, including after relaunch and country changes. Home discovery never uses this key.")
                    Text("The counter tracks attempts on this Mac in UTC calendar months, including errors. It cannot count usage elsewhere or match your billing cycle. No automatic retries or background refreshes.")
                }
                .font(.subheadline).foregroundStyle(.secondary).settingsFooter()
            }
            }
        }
        .formStyle(.grouped)
        .frame(height: 620)
        .confirmationDialog(pendingRemoval?.title ?? "", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { removal in
            Button(removal.action, role: .destructive) { remove(removal) }
            Button("Cancel", role: .cancel) { }
        } message: { removal in
            Text(removal.message)
        }
    }

    private func remove(_ removal: CredentialRemoval) {
        switch removal {
        case .token:
            catalog.removeToken(); token = ""
        case .apiKey:
            do {
                try LocalCredentials.set("TMDB_API_KEY", value: nil)
                hasTMDBAPIKey = false; tmdbAPIKey = ""; tmdbAPIKeyError = nil
            } catch { tmdbAPIKeyError = "Could not remove the API key: \(error.localizedDescription)" }
        case .destinationKey:
            catalog.destinations.removeKey(); destinationKey = ""
        }
    }

    private var credits: some View {
        Form {
            Section("Catalog and Availability") {
                CatalogAttribution()
                Link("Streaming availability information provided by Streaming Availability API by Movie of the Night", destination: URL(string: "https://www.movieofthenight.com/about/api")!).font(.subheadline)
            }
        }
        .formStyle(.grouped)
        .frame(height: 260)
    }

    private func clearWebsiteData(for service: StreamingService) {
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let targets = records.filter { record in
                service.allowedHostSuffixes.contains { suffix in
                    record.displayName == suffix || record.displayName.hasSuffix("." + suffix)
                }
            }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: targets) {
                Task { @MainActor in
                    if service == .youtube { self.store.subscriptions.reset() }
                    clearMessage = "Website data cleared for \(service.displayName)."
                }
            }
        }
    }
}

private enum CredentialRemoval {
    case token, apiKey, destinationKey
    var title: String {
        switch self { case .token: "Remove the catalog token?"; case .apiKey: "Remove the TMDB API key?"; case .destinationKey: "Remove the developer-portal key?" }
    }
    var action: String {
        switch self { case .token: "Remove Token"; case .apiKey: "Remove API Key"; case .destinationKey: "Remove Key" }
    }
    var message: String {
        switch self {
        case .token: "Home discovery, catalog search, and episode dates turn off until you add a token again."
        case .apiKey: "The key is deleted from this Mac. Streamy does not currently use it."
        case .destinationKey: "Direct links to titles turn off until you add a key again. Links already fetched stay cached."
        }
    }
}

private extension View {
    /// Every Settings footer starts at the same leading edge.
    func settingsFooter() -> some View { frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading) }
}

/// The playback engine, offered only for sources accepted on Chromium (`PlaybackEngine.chromiumSources`).
private struct EngineSetting: View {
    let service: StreamingService
    @State private var engine: PlaybackEngine = .webkit
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Player", selection: $engine) {
                Text("Streamy Player (Chromium)").tag(PlaybackEngine.chromium)
                Text("Built-in (WebKit)").tag(PlaybackEngine.webkit)
            }
            Text(engine == .chromium
                 ? "Plays in a separate Streamy Player window. Full-screen video covers the whole display, including beside the camera. It has its own sign-in; mini-player and watchalong are not available for this source."
                 : "Plays inside Streamy’s window with WebKit and Streamy’s sign-in for this source.")
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { engine = PlaybackEngine.engine(for: service) }
        .onChange(of: engine) { _, value in PlaybackEngine.set(value, for: service) }
    }
}

private struct DestinationSetting: View {
    let service: StreamingService
    @State private var destination = "streamy"
    var body: some View {
        Picker("Open with", selection: $destination) {
            Text("Streamy").tag("streamy")
            Text("Safari").tag("safari")
        }
        .onAppear { destination = service.prefersSafari ? "safari" : "streamy" }
        .onChange(of: destination) { _, value in UserDefaults.standard.set(value, forKey: service.destinationKey) }
    }
}

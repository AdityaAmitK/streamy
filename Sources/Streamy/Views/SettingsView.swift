import SwiftUI
import WebKit

struct SettingsView: View {
    let catalog: CatalogStore
    let store: WebViewStore
    @AppStorage("automaticViewingMode") private var automaticViewing = true
    @AppStorage("homeShowsSubscriptions") private var showsSubscriptions = true
    @AppStorage("unloadIdleServices") private var unloadIdle = false
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var managesSources = false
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
        .confirmationDialog("Clear website data?", isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }), titleVisibility: .visible, presenting: pendingClear) { service in
            Button("Clear \(service.displayName) Data", role: .destructive) { clearWebsiteData(for: service) }
            Button("Cancel", role: .cancel) { }
        } message: { service in
            Text("Cookies and cached data for \(service.displayName) will be removed. You may need to sign in again.")
        }
    }

    private var general: some View {
        Form {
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
            Section("Home") {
                Toggle(isOn: $showsSubscriptions) {
                    Text("Show new videos from YouTube subscriptions")
                    Text("Uses your YouTube sign-in in Streamy. The list refreshes in the background at most every ten minutes.")
                }
            }
            Section("Viewing") {
                Toggle(isOn: $automaticViewing) {
                    Text("Enter viewing mode automatically")
                    Text("Hides the sidebar while a title plays. Press ⌘S for navigation; ⇧⌘F turns viewing mode on or off.")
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
                HStack { Spacer(); Button("Manage Sources…") { managesSources = true } }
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
                    .font(.subheadline).foregroundStyle(.secondary)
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
                    .font(.subheadline).foregroundStyle(.secondary)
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
                Text("Used for availability and for matching Home discovery to your sources.").font(.subheadline).foregroundStyle(.secondary)
            }
            Section {
                SecureField("TMDB API Read Access Token", text: $token)
                HStack {
                    Button(catalog.configured ? "Replace Token" : "Save Token") { if catalog.saveToken(token) { token = "" } }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.configured { Button("Remove Token", role: .destructive) { catalog.removeToken(); token = "" } }
                    Spacer()
                    Link("Get a Token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                }
                if let error = catalog.error { Text(error).font(.subheadline).foregroundStyle(.red) }
                SecureField("TMDB API Key (optional)", text: $tmdbAPIKey)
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
                    if hasTMDBAPIKey {
                        Button("Remove API Key", role: .destructive) {
                            do {
                                try LocalCredentials.set("TMDB_API_KEY", value: nil)
                                hasTMDBAPIKey = false; tmdbAPIKey = ""; tmdbAPIKeyError = nil
                            } catch { tmdbAPIKeyError = "Could not remove the API key: \(error.localizedDescription)" }
                        }
                    }
                }
                if let tmdbAPIKeyError { Text(tmdbAPIKeyError).font(.subheadline).foregroundStyle(.red) }
            } header: {
                Text("Catalog")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(catalog.configured ? "Token saved in Streamy’s local .env file." : "Optional. Library search and source searches work without a token.")
                    Text("The optional TMDB API key is stored locally and is not currently used.")
                    Text("Search terms, selected titles, your country, and the catalog provider IDs matched to your enabled sources are sent to the catalog. Viewing history stays on this Mac.")
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            Section {
                SecureField("Movie of the Night developer-portal API key", text: $destinationKey)
                HStack {
                    Button(catalog.destinations.configured ? "Replace Key" : "Save Key") { if catalog.destinations.saveKey(destinationKey) { destinationKey = "" } }.disabled(destinationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.destinations.configured { Button("Remove Key", role: .destructive) { catalog.destinations.removeKey(); destinationKey = "" } }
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
                .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 620)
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

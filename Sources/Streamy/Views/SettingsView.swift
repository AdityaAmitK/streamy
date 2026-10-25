import SwiftUI
import WebKit

struct SettingsView: View {
    let catalog: CatalogStore
    let store: WebViewStore
    @AppStorage("automaticViewingMode") private var automaticViewing = true
    @AppStorage("unloadIdleServices") private var unloadIdle = false
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var managesSources = false
    @State private var token = ""
    @State private var destinationKey = ""
    @AppStorage("destinationMonthlyCap") private var destinationCap = 900
    @AppStorage("defaultStartService") private var defaultStartService = "home"
    @AppStorage("visibleServices") private var visibleServices = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @State private var pendingClear: StreamingService?
    @State private var clearMessage: String?

    private var visibleSet: Set<String> { Set(visibleServices.split(separator: ",").map(String.init)) }

    var body: some View {
        Form {
            Section("On launch") {
                Picker("Open on launch", selection: $defaultStartService) {
                    Text("Home").tag("home")
                    ForEach(store.services) { service in Text(service.displayName).tag(service.rawValue) }
                }
            }
            Section("Sources") {
                Button("Manage sources…") { managesSources = true }
                ForEach(store.services) { service in
                    Toggle(service.displayName, isOn: Binding(
                        get: { visibleSet.contains(service.rawValue) },
                        set: { enabled in
                            var values = visibleSet
                            if enabled { values.insert(service.rawValue) } else if values.count > 1 { values.remove(service.rawValue) }
                            visibleServices = store.services.filter { values.contains($0.rawValue) }.map(\.rawValue).joined(separator: ",")
                        }
                    ))
                }
            }
            Section("Viewing") {
                Toggle("Enter viewing mode automatically", isOn: $automaticViewing)
                Text("Hides navigation during playback. Move the pointer to reveal controls; use Show navigation to leave viewing mode.").font(.caption).foregroundStyle(.secondary)
                Toggle("Unload services after 30 minutes idle", isOn: $unloadIdle)
                Text("Off by default. Unloading frees the web view but discards unsaved website state. Cookies, the last page, and recorded progress are kept. Active playback is never unloaded.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Playback by service") {
                ForEach(store.services) { service in
                    DisclosureGroup(service.displayName) {
                        DestinationSetting(service: service)
                        QualitySettings(service: service)
                    }
                }
            }
            Section("Catalog discovery") {
                Picker("Availability country", selection: $country) {
                    ForEach(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }.sorted(), id: \.self) { code in
                        Text(Locale.current.localizedString(forRegionCode: code) ?? code).tag(code)
                    }
                }
                Text("Search, posters, provider availability, and episode dates use TMDB. Viewing history stays on this Mac. Search terms and selected catalog titles are sent to TMDB when catalog discovery is enabled.").font(.caption).foregroundStyle(.secondary)
                SecureField("TMDB API Read Access Token", text: $token)
                HStack {
                    Button(catalog.configured ? "Replace token" : "Save token") { if catalog.saveToken(token) { token = "" } }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.configured { Button("Remove token", role: .destructive) { catalog.removeToken(); token = "" } }
                    Link("Get a token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                }
                Text(catalog.configured ? "Token saved in macOS Keychain." : "Optional. Local library and provider searches work without a token.").font(.caption).foregroundStyle(.secondary)
                if let error = catalog.error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Section("Exact streaming links") {
                SecureField("Movie of the Night developer-portal API key", text: $destinationKey)
                HStack {
                    Button(catalog.destinations.configured ? "Replace key" : "Save key") { if catalog.destinations.saveKey(destinationKey) { destinationKey = "" } }.disabled(destinationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if catalog.destinations.configured { Button("Remove key", role: .destructive) { catalog.destinations.removeKey(); destinationKey = "" } }
                    Link("Developer portal", destination: URL(string: "https://developers.movieofthenight.com")!)
                }
                Text(catalog.destinations.configured ? "Key saved in macOS Keychain." : "Add your developer-portal key to enable exact provider links.").font(.caption).foregroundStyle(.secondary)
                Stepper("Local monthly cap: \(destinationCap)", value: $destinationCap, in: 1...1000, step: 50)
                Text(catalog.destinations.usageLabel).font(.caption).foregroundStyle(.secondary)
                Text("\(catalog.destinations.cachedTitles) cached titles. Links are fetched only when you open a title, then reused for seven days, including after relaunch. Changing country reuses the same cached response.").font(.caption).foregroundStyle(.secondary)
                Text("This counter tracks attempts on this Mac in UTC calendar months. It cannot count usage elsewhere or guarantee alignment with your provider billing cycle. Errors also count. No automatic retries or background link refreshes.").font(.caption).foregroundStyle(.secondary)
                if let error = catalog.destinations.settingsError { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Section("Credits") {
                CatalogAttribution()
                Link("Streaming availability information provided by Streaming Availability API by Movie of the Night", destination: URL(string: "https://www.movieofthenight.com/about/api")!).font(.caption)
            }
            Section("Website data") {
                ForEach(store.services) { service in
                    HStack {
                        ServiceBadge(service: service, size: 25)
                        Text(service.displayName)
                        Spacer()
                        Button("Clear Data…") { pendingClear = service }
                    }
                }
                if let clearMessage { Text(clearMessage).font(.caption).foregroundStyle(.secondary) }
                Text("This signs you out and removes cookies and cached website data for the selected service.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $managesSources) { SourcesView(store: store) }
        .formStyle(.grouped)
        .frame(width: 580, height: 700)
        .confirmationDialog("Clear website data?", isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }), titleVisibility: .visible, presenting: pendingClear) { service in
            Button("Clear \(service.displayName) Data", role: .destructive) { clearWebsiteData(for: service) }
            Button("Cancel", role: .cancel) { }
        } message: { service in
            Text("Cookies and cached data for \(service.displayName) will be removed. You may need to sign in again.")
        }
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
                Task { @MainActor in clearMessage = "Website data cleared for \(service.displayName)." }
            }
        }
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

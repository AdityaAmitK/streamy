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
    @AppStorage(YouTubeJumpAhead.enabledKey) private var youtubeAutoJumpAhead = false
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var managesSources = false
    @State private var managesTeams = false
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
                    Text("Turn it off for a source whose videos won’t play. Changing a source reloads it.")
                }
                if blocker.isEnabled {
                    ForEach(store.services) { service in
                        Toggle(isOn: Binding(get: { blocker.isSelected(service) }, set: { blocker.setSelected($0, for: service) })) {
                            HStack(spacing: 10) { ServiceBadge(service: service, size: 22); Text(service.displayName) }
                            if !AdGuardBlocker.supportedServices.contains(service) {
                                Text("No rules made for this source. Blocking may stop its videos.")
                            }
                        }
                    }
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
            Section("YouTube") {
                Toggle(isOn: $youtubeAutoJumpAhead) {
                    Text("Auto Jump Ahead (YouTube Premium)")
                    Text("Silently skips sponsored and commonly skipped segments using YouTube Premium’s built-in Jump Ahead button.")
                }
                .onChange(of: youtubeAutoJumpAhead) { _, _ in
                    NotificationCenter.default.post(name: YouTubeJumpAhead.changed, object: nil)
                }
            }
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
        }
        .formStyle(.grouped)
        .frame(height: 220)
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

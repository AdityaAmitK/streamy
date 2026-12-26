import SwiftUI
import UIKit

/// Sync status, Home and Search preferences, catalog keys and synced devices.
/// Preferences are shared through the Streamy account (`SyncedSettings`); keys stay per device.
struct SettingsScreen: View {
    let workspace: MobileWorkspace
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @AppStorage(LiveSportsStore.enabledKey) private var showsLiveSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
    @AppStorage("serviceOrder") private var serviceOrder = ""

    private var catalog: CatalogStore { workspace.catalog }
    private var sync: AccountSync { AccountSync.shared }
    private var visibleCount: Int { ServiceSelection.services(order: serviceOrder, visible: visible).count }

    var body: some View {
        NavigationStack {
            Form {
                AccountSection()
                // Sync and Play On only work with an account, so they stay out of the way until someone signs in.
                if StreamyAccount.shared.user != nil { syncSection }
                homeSection
                sportsSection
                if StreamyAccount.shared.user != nil {
                    if LockScreenRemote.isSupported { remoteSection }
                    devicesSection
                }
                setupSection
                aboutSection
                creditsSection
            }
            .navigationTitle("Settings")
        }
    }

    // MARK: Sections

    private var syncSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: sync.isRunning ? "arrow.triangle.2.circlepath.circle.fill" : "exclamationmark.arrow.triangle.2.circlepath")
                    .font(.title2).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(sync.isRunning ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sync.isRunning ? "Syncing With Your Account" : "Sync Off").font(.headline)
                    Text(sync.status).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            Button {
                Task { await sync.syncNow() }
            } label: {
                HStack {
                    Text("Sync Now")
                    Spacer()
                    if sync.isSyncingNow { ProgressView() }
                }
            }
            .disabled(sync.isSyncingNow || !sync.isRunning)
        } footer: {
            Text("Your watchlist, history, followed series and Home settings are saved to your Streamy account and appear on every device you sign in to. Streaming sign-ins stay in each device’s apps.")
        }
    }

    private var homeSection: some View {
        Section("Home and Search") {
            Picker("Country", selection: $country) {
                ForEach(Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }.sorted { regionName($0) < regionName($1) }, id: \.self) { code in
                    Text(regionName(code)).tag(code)
                }
            }
            .pickerStyle(.navigationLink)
            NavigationLink {
                Form { Section { CatalogLanguageToggles(selection: $languageSelection) } footer: { Text("Discovery and catalog search show titles in these original languages.") } }
                    .navigationTitle("Languages")
            } label: {
                LabeledContent("Languages", value: CatalogLanguage.selected(languageSelection).map(\.title).joined(separator: ", "))
            }
            NavigationLink {
                SourcesScreen()
            } label: {
                LabeledContent("Services", value: "\(visibleCount) shown")
            }
        }
    }

    private var sportsSection: some View {
        let count = LiveSportsStore.loadFavoriteTeams().count
        return Section {
            Toggle("Live Matches on Home", isOn: $showsLiveSports)
            NavigationLink {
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
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                LabeledContent("Favorite Teams", value: count == 0 ? "None" : "\(count) selected")
            }
        } header: {
            Text("Live Sports")
        } footer: {
            Text("Optional. Shows live Football & Cricket scores for your favorite teams on Home.")
        }
    }

    private var remoteSection: some View {
        let lockScreen = LockScreenRemote.shared
        return Section {
            Toggle("Lock Screen Controls", isOn: Binding(get: { lockScreen.isEnabled }, set: { lockScreen.isEnabled = $0 }))
        } header: {
            Text("Remote Control")
        } footer: {
            Text("Optional. Shows playback controls on your Lock Screen and Control Center while controlling Streamy on your Mac.")
        }
    }

    private var setupSection: some View {
        Section {
            Button("Retake Onboarding") {
                Onboarding.reset(account: StreamyAccount.shared.user?.id)
            }
        } header: {
            Text("Setup")
        } footer: {
            Text("Re-runs the first-run setup flow for your streaming services, region, and favorite teams.")
        }
    }

    private var devicesSection: some View {
        Section {
            let devices = workspace.devices.devices
            if workspace.devices.others.isEmpty {
                Text("No other devices yet. Sign in to Streamy on your Mac, iPhone or iPad with this account.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                HStack(spacing: 12) {
                    Image(systemName: device.symbol).font(.title3).frame(width: 30).foregroundStyle(.secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(device.id == DeviceDirectory.thisDeviceID ? "This device"
                             : "Seen \(Date(timeIntervalSince1970: device.lastSeen / 1000).formatted(.relative(presentation: .named)))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .swipeActions(edge: .trailing) {
                    if device.id != DeviceDirectory.thisDeviceID {
                        Button("Remove", role: .destructive) {
                            Task { await workspace.devices.remove(device) }
                        }
                    }
                }
            }
        } header: {
            Text("Play-On Devices")
        } footer: {
            Text("Every device signed in to your account. Use Play On in a title’s menu to send it to another one: a Mac opens it in Streamy, an iPhone or iPad in the service’s app.")
        }
    }

    private var aboutSection: some View {
        Section("About") {
            Link("Privacy Policy", destination: URL(string: "https://streamy.adityakinjawadekar.com/privacy")!)
            Link("Terms of Use", destination: URL(string: "https://streamy.adityakinjawadekar.com/terms")!)
            LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        }
    }

    private var creditsSection: some View {
        Section("Credits") {
            Link("TMDB", destination: URL(string: "https://www.themoviedb.org")!)
            Link("Availability by JustWatch", destination: URL(string: "https://www.justwatch.com")!)
            Link("Streaming Availability API by Movie of the Night", destination: URL(string: "https://www.movieofthenight.com/about/api")!)
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    private func regionName(_ code: String) -> String { Locale.current.localizedString(forRegionCode: code) ?? code }

}

/// Which services appear on Home and Search, and in what order. Same settings as the Mac's source list.
private struct SourcesScreen: View {
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
    @AppStorage("serviceOrder") private var serviceOrder = ""

    var body: some View {
        let ordered = StreamingService.ordered(serviceOrder)
        let shown = Set(visible.split(separator: ",").map(String.init))
        List {
            Section {
                ForEach(ordered) { service in
                    Toggle(isOn: Binding(get: { shown.contains(service.rawValue) }, set: { on in
                        var next = shown
                        if on { next.insert(service.rawValue) } else { next.remove(service.rawValue) }
                        visible = ordered.map(\.rawValue).filter(next.contains).joined(separator: ",")
                    })) {
                        HStack(spacing: 12) {
                            ServiceBadge(service: service, size: 28)
                            Text(service.displayName)
                        }
                    }
                }
                .onMove { from, to in
                    var order = ordered
                    order.move(fromOffsets: from, toOffset: to)
                    serviceOrder = order.map(\.rawValue).joined(separator: ",")
                }
            } footer: {
                Text("Drag to reorder. Hidden services are left out of Home discovery and Search.")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Services")
    }
}

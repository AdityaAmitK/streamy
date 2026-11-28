import SwiftUI
import UIKit
import WebKit

/// Sync status, Home and Search preferences, YouTube sign-in, catalog keys and synced devices.
/// Preferences are shared through the Streamy account (`SyncedSettings`); keys and YouTube sign-in stay per device.
struct SettingsScreen: View {
    let workspace: MobileWorkspace
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @AppStorage("homeShowsSubscriptions") private var showsSubscriptions = true
    @AppStorage(LiveSportsStore.enabledKey) private var showsLiveSports = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("destinationMonthlyCap") private var destinationCap = StreamingDestinationsStore.defaultMonthlyCap
    @State private var token = ""
    @State private var destinationKey = ""
    @State private var cricketKey = ""
    @State private var hasCricketKey = LiveSportsStore.shared.hasCricketAPIKey
    @State private var showsYouTubeSignIn = false
    @State private var youTubeSignedIn: Bool?
    @State private var pendingRemoval: CredentialRemoval?

    private var catalog: CatalogStore { workspace.catalog }
    private var sync: AccountSync { AccountSync.shared }
    private var visibleCount: Int { ServiceSelection.services(order: serviceOrder, visible: visible).count }

    var body: some View {
        NavigationStack {
            Form {
                AccountSection()
                syncSection
                homeSection
                sportsSection
                playbackSection
                youtubeSection
                // With Streamy's catalog service, personal keys are not used.
                if StreamyRelay.baseURL == nil {
                    catalogSection
                    linksSection
                }
                devicesSection
                setupSection
                creditsSection
            }
            .navigationTitle("Settings")
            .task { await checkYouTube() }
            .sheet(isPresented: $showsYouTubeSignIn, onDismiss: { Task { await checkYouTube(); await workspace.subscriptions.refresh(force: true) } }) {
                YouTubeSignInSheet { Task { await workspace.subscriptions.refresh(force: true) } }
            }
            .confirmationDialog(pendingRemoval?.title ?? "", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                                titleVisibility: .visible, presenting: pendingRemoval) { removal in
                Button(removal.action, role: .destructive) {
                    switch removal {
                    case .token: catalog.removeToken()
                    case .destinationKey: catalog.destinations.removeKey()
                    case .youtube: signOutOfYouTube()
                    }
                }
            } message: { Text($0.message) }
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
            Toggle("YouTube Subscriptions on Home", isOn: $showsSubscriptions)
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
            if hasCricketKey {
                LabeledContent("CricketData.org Key", value: "Saved")
                Button("Remove Cricket Key", role: .destructive) {
                    LiveSportsStore.shared.removeCricketAPIKey()
                    hasCricketKey = false
                }
            } else {
                SecureField("Optional CricketData.org API key", text: $cricketKey)
                    .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                if !cricketKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Save Cricket Key") {
                        if LiveSportsStore.shared.saveCricketAPIKey(cricketKey) {
                            cricketKey = ""
                            hasCricketKey = true
                            Task { await LiveSportsStore.shared.refresh(force: true) }
                        }
                    }
                }
            }
        } header: {
            Text("Live Sports")
        } footer: {
            Text("Optional. Football scores work automatically via ESPN; add a free CricketData.org key for live cricket scores. Favorite teams sync across your devices.")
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

    private var playbackSection: some View {
        let player = InAppPlayer.shared
        let blocker = AdGuardBlocker.shared
        return Group {
            Section {
                ForEach(StreamingService.allCases) { service in
                    Toggle(isOn: Binding(get: { player.playsInStreamy(service) }, set: { player.setPlaysInStreamy($0, for: service) })) {
                        Label { Text(service.displayName) } icon: { ServiceBadge(service: service, size: 24) }
                    }
                }
            } header: {
                Text("Play Inside Streamy")
            } footer: {
                Text("Off: titles open in the service's own app. On: YouTube plays natively in AVPlayer; other services attempt native FairPlay handoff and fall back to Streamy's built-in video player after you sign in once.")
            }

            Section {
                Toggle("AdGuard Ad Blocking", isOn: Binding(get: { blocker.isEnabled }, set: { blocker.isEnabled = $0 }))
                Button {
                    Task { await blocker.updateFilters() }
                } label: {
                    HStack {
                        Text(blocker.isUpdating ? "Updating AdGuard Filters…" : "Update AdGuard Filters")
                        Spacer()
                        if blocker.isUpdating {
                            ProgressView()
                        } else if blocker.ruleCount > 0 {
                            Text("\(blocker.ruleCount.formatted()) rules")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(blocker.isUpdating)
            } header: {
                Text("Ad Blocking")
            } footer: {
                Text("Blocks ad networks, overlays, and video ad SDKs inside Streamy's in-app player using AdGuard filter lists and scriptlets.")
            }
        }
    }

    private var youtubeSection: some View {
        Section {
            HStack(spacing: 12) {
                ServiceBadge(service: .youtube, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("YouTube").font(.body.weight(.medium))
                    Text(youTubeStatus).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if youTubeSignedIn == true {
                Button("Refresh Subscriptions") { Task { await workspace.subscriptions.refresh(force: true) } }
                Button("Sign Out of YouTube", role: .destructive) { pendingRemoval = .youtube }
            } else {
                Button("Sign In to YouTube") { showsYouTubeSignIn = true }
            }
        } header: {
            Text("Subscriptions")
        } footer: {
            Text("Signing in here only reads your subscriptions feed for Home. Videos open in the YouTube app.")
        }
    }

    private var youTubeStatus: String {
        guard let youTubeSignedIn else { return "Checking…" }
        guard youTubeSignedIn else { return "Not signed in on this device" }
        let feed = workspace.subscriptions
        if case .failed(let message) = feed.status { return message }
        if let updated = feed.updatedAt { return "Signed in · \(feed.videos.count) new videos · updated \(updated.formatted(.relative(presentation: .named)))" }
        return "Signed in"
    }

    private var catalogSection: some View {
        Section {
            credentialStatus(configured: catalog.configured, name: "Catalog token")
            if !catalog.configured || !token.isEmpty {
                SecureField("Paste a TMDB access token", text: $token)
                    .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button(catalog.configured ? "Replace Token" : "Save Token") { if catalog.saveToken(token) { token = "" } }
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Get a Token", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
            }
            if catalog.configured { Button("Remove Token…", role: .destructive) { pendingRemoval = .token } }
            if let error = catalog.error { Text(error).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("Catalog")
        } footer: {
            Text("Powers discovery, posters, availability and episode dates. Saving it here also adds it to your Mac.")
        }
    }

    private var linksSection: some View {
        let links = catalog.destinations
        return Section {
            credentialStatus(configured: links.configured, name: "Movie of the Night key")
            if !links.configured || !destinationKey.isEmpty {
                SecureField("Paste a developer-portal key", text: $destinationKey)
                    .textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button(links.configured ? "Replace Key" : "Save Key") { if links.saveKey(destinationKey) { destinationKey = "" } }
                    .disabled(destinationKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Developer Portal", destination: URL(string: "https://developers.movieofthenight.com")!)
            }
            if links.configured {
                Stepper("Monthly cap on this device: \(destinationCap)", value: $destinationCap, in: 1...1000, step: 50)
                LabeledContent("Usage", value: links.usageLabel)
                LabeledContent("Cached titles", value: "\(links.cachedTitles)")
                Button("Remove Key…", role: .destructive) { pendingRemoval = .destinationKey }
            }
            if let error = links.settingsError { Text(error).font(.footnote).foregroundStyle(.red) }
        } header: {
            Text("Direct Links to Titles")
        } footer: {
            Text("Links are looked up only when you tap Get Direct Links or save a title, then reused for seven days. Your Mac and this device count requests separately, so keep their caps under 1,000 together.")
        }
    }

    private func credentialStatus(configured: Bool, name: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(configured ? "Saved · shared with your Mac" : "Not set").font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: configured ? "key.fill" : "key").foregroundStyle(configured ? Color.accentColor : .secondary)
        }
        .accessibilityElement(children: .combine)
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

    private func checkYouTube() async {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        youTubeSignedIn = cookies.contains { $0.domain.hasSuffix("youtube.com") && YouTubeSignInSheet.sessionCookies.contains($0.name) }
    }

    private func signOutOfYouTube() {
        let store = WKWebsiteDataStore.default()
        let suffixes = ["youtube.com", "google.com", "accounts.google.com"]
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let targets = records.filter { record in suffixes.contains { record.displayName == $0 || record.displayName.hasSuffix("." + $0) } }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: targets) {
                Task { @MainActor in
                    workspace.subscriptions.reset()
                    await checkYouTube()
                }
            }
        }
    }
}

private enum CredentialRemoval {
    case token, destinationKey, youtube
    var title: String {
        switch self {
        case .token: "Remove the catalog token?"
        case .destinationKey: "Remove the developer-portal key?"
        case .youtube: "Sign out of YouTube on this device?"
        }
    }
    var action: String {
        switch self { case .token: "Remove Token"; case .destinationKey: "Remove Key"; case .youtube: "Sign Out" }
    }
    var message: String {
        switch self {
        case .token: "Discovery, posters and availability turn off on every device that syncs with this one."
        case .destinationKey: "Direct links stop on every synced device. Cached links and this month’s usage are kept."
        case .youtube: "Home stops showing new videos from your subscriptions. The YouTube app is not affected."
        }
    }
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
                Text("Drag to reorder. Hidden services are left out of Home discovery and Search. Changes sync with your Mac.")
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Services")
    }
}

/// Google's own sign-in page in a web view that shares WebKit's default cookie store, which is where
/// `YouTubeSubscriptions` reads the session from.
struct YouTubeSignInSheet: View {
    static let sessionCookies: Set<String> = ["SAPISID", "__Secure-3PAPISID", "LOGIN_INFO"]
    private static let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https://www.youtube.com/")!
    let onSignedIn: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true

    var body: some View {
        NavigationStack {
            SignInWebView(url: Self.signInURL, loading: $loading) {
                onSignedIn()
                dismiss()
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("Sign In to YouTube")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { if loading { ProgressView() } }
            }
        }
    }
}

private struct SignInWebView: UIViewRepresentable {
    let url: URL
    @Binding var loading: Bool
    let onSignedIn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.customUserAgent = ServiceWebController.userAgent
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.parent = self }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: SignInWebView
        private var finished = false
        init(parent: SignInWebView) { self.parent = parent }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { parent.loading = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { parent.loading = false }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { parent.loading = false }

        /// Once Google hands back to youtube.com with a session cookie, sign-in is done.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            guard !finished, let host = webView.url?.host, host.hasSuffix("youtube.com") else { return }
            Task {
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                guard !finished, cookies.contains(where: { $0.domain.hasSuffix("youtube.com") && YouTubeSignInSheet.sessionCookies.contains($0.name) }) else { return }
                finished = true
                parent.onSignedIn()
            }
        }
    }
}

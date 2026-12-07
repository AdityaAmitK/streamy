import SwiftUI
#if os(iOS)
import AuthenticationServices
#endif

// Shared by the Mac and iOS apps (listed explicitly in ios/project.yml). `ServiceBadge` exists in both targets.

/// Shows sign-in until there is a Streamy account (or the person chooses "Sign Up Later"), then first-run setup until
/// services are chosen, then the app. Mirrors `useOnboardingStage` in web/src/components/WelcomeFlow.tsx.
struct AccountGate<AppContent: View>: View {
    @ViewBuilder let content: () -> AppContent
    private var account = StreamyAccount.shared
    @AppStorage(Onboarding.completedKey) private var completed = false
    @AppStorage(Onboarding.accountsKey) private var accounts = ""
    @AppStorage(Onboarding.signInDeferredKey) private var signInDeferred = false
    @AppStorage(Onboarding.requestedKey) private var requested = false
    // Observed so settings arriving from another device (or an older install's settings) end setup on their own.
    @AppStorage("visibleServices") private var visible: String?
    @AppStorage("serviceOrder") private var order: String?
    @AppStorage("catalogCountry") private var country: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(@ViewBuilder content: @escaping () -> AppContent) { self.content = content }

    private enum Stage { case welcome, loading, setup, app }
    private var stage: Stage {
        // Without Streamy's backend there is nothing to sign in to, so never lock the person out. "Sign Up Later" (and
        // "Retake Onboarding" while signed out) go on to setup and the app without an account.
        if account.user == nil, StreamyRelay.baseURL != nil, !signInDeferred, !requested { return .welcome }
        // The account's settings decide whether setup is needed, so wait for them to arrive.
        if account.user != nil, AccountSync.shared.isLoading, !Onboarding.isComplete(account: account.user?.id) { return .loading }
        _ = (completed, accounts, visible, order, country)
        return Onboarding.isComplete(account: account.user?.id) ? .app : .setup
    }

    var body: some View {
        ZStack {
            switch stage {
            case .welcome: WelcomeView().transition(.opacity)
            case .loading: LoadingAccountView().transition(.opacity)
            case .setup: SetupView().transition(.opacity)
            case .app: content().transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: stage)
        // Signing in ends "Sign Up Later", so signing out again returns to the welcome screen.
        .onChange(of: account.user?.id, initial: true) { _, id in
            guard let id, signInDeferred else { return }
            Onboarding.adoptSignedOutSetup(account: id)
            signInDeferred = false
        }
    }
}

// MARK: - Shared look

private enum Welcome {
    static let showcase: [StreamingService] = [.zee5, .primevideo, .netflix, .youtube, .jiohotstar, .sonyliv, .fancode]

    static var background: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    static var tileBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }
}

/// A faint wash of the providers' own colours behind the welcome and setup screens; static, so it never competes
/// with the content or moves for people who prefer reduced motion.
private struct ServiceWash: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let strength = scheme == .dark ? 0.22 : 0.12
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.55, 0.45], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: [
            .red.opacity(strength), .clear, .indigo.opacity(strength),
            .clear, .clear, .clear,
            .orange.opacity(strength * 0.7), .clear, .cyan.opacity(strength * 0.8),
        ])
        .background(Welcome.background)
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

// MARK: - Loading

/// Shown briefly after sign-in while the account's library and settings arrive.
private struct LoadingAccountView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("Loading your library…").font(.headline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { ServiceWash() }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Sign in

struct WelcomeView: View {
    private var account = StreamyAccount.shared
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(Onboarding.signInDeferredKey) private var signInDeferred = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var revealed = false

    private var roomy: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        GeometryReader { proxy in
        ScrollView {
            VStack(spacing: roomy ? 40 : 32) {
                BadgeFan(large: roomy)
                    .opacity(revealed ? 1 : 0)
                    .offset(y: revealed || reduceMotion ? 0 : 16)
                VStack(spacing: 12) {
                    Text("Streamy")
                        .font(.system(roomy ? .largeTitle : .title, design: .rounded, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Everything you stream, in one library.")
                        .font(roomy ? .title2 : .title3)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .opacity(revealed ? 1 : 0)
                signIn
                    .opacity(revealed ? 1 : 0)
            }
            .frame(maxWidth: 460)
            .padding(.horizontal, 24)
            .padding(.vertical, 48)
            .frame(maxWidth: .infinity, minHeight: proxy.size.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        }
        .background { ServiceWash() }
        .onAppear {
            if reduceMotion { revealed = true } else { withAnimation(.easeOut(duration: 0.6).delay(0.1)) { revealed = true } }
        }
    }

    private var signIn: some View {
        VStack(spacing: 16) {
            #if os(iOS)
            SignInWithAppleButton(.continue) { account.prepareAppleRequest($0) } onCompletion: { result in
                Task { await account.completeAppleSignIn(result) }
            }
            .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
            .frame(maxWidth: roomy ? 300 : .infinity)
            .frame(height: SignInButtonMetrics.height)
            .clipShape(RoundedRectangle(cornerRadius: SignInButtonMetrics.cornerRadius, style: .continuous))
            .disabled(account.isSigningIn)
            GoogleSignInButton(title: account.isSigningIn ? "Waiting for Sign-In…" : "Continue with Google",
                               busy: account.isSigningIn) { Task { await account.signIn() } }
                .frame(maxWidth: roomy ? 300 : .infinity)
                .disabled(account.isSigningIn)
            #else
            Button {
                Task { await account.signIn() }
            } label: {
                HStack(spacing: 10) {
                    if account.isSigningIn { ProgressView().controlSize(.small) }
                    Text(account.isSigningIn ? "Waiting for Sign-In…" : account.error == nil ? "Continue with Google" : "Try Again")
                }
                .frame(maxWidth: roomy ? 300 : .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(account.isSigningIn)
            .keyboardShortcut(.defaultAction)
            .accessibilityHint("Opens Google sign-in, where you can choose which account to use.")
            #endif

            Button("Sign Up Later") { signInDeferred = true }
                .buttonStyle(.borderless)
                .controlSize(.large)
                .disabled(account.isSigningIn)
                .accessibilityHint("Sets up Streamy on this device without an account. You can sign in from Settings any time.")

            if let notice = account.notice, account.error == nil {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let error = account.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .transition(.opacity)
            }

            Text(signInFootnote)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            #if os(iOS)
            Text("[Privacy Policy](https://streamy.adityakinjawadekar.com/privacy) · [Terms of Use](https://streamy.adityakinjawadekar.com/terms)")
                .font(.footnote)
                .tint(.secondary)
            #endif
        }
        .animation(reduceMotion ? nil : .default, value: account.error)
    }

    private var signInFootnote: String {
        #if os(iOS)
        "Sign in with your Apple Account or any Google account. Your watchlist, history and settings follow you to every device."
        #else
        "Choose any of your Google accounts, or add another. Your watchlist, history and settings follow you to every device."
        #endif
    }
}

/// The providers' real badges fanned like cards on a shelf, the welcome screen's one moving element: each floats a few
/// points on its own slow rhythm. Still for people who prefer reduced motion.
private struct BadgeFan: View {
    let large: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var floating = false

    var body: some View {
        let services = Welcome.showcase
        let middle = Double(services.count - 1) / 2
        HStack(spacing: large ? -10 : -12) {
            ForEach(Array(services.enumerated()), id: \.element) { index, service in
                let distance = abs(Double(index) - middle)
                let size = (large ? 84 : 64) * (1 - distance * 0.13)
                ServiceBadge(service: service, size: size)
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
                    .rotationEffect(.degrees((Double(index) - middle) * 5))
                    .offset(y: distance * distance * (large ? 4 : 3) + (floating ? -3 : 3) * (index.isMultiple(of: 2) ? 1 : -1))
                    .zIndex(-distance)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 2.6 + Double(index) * 0.35).repeatForever(autoreverses: true), value: floating)
            }
        }
        .padding(.top, 12)
        .accessibilityHidden(true)
        .onAppear { if !reduceMotion { floating = true } }
    }
}

// MARK: - First-run setup

struct SetupView: View {
    private enum Step: Int, CaseIterable { case services = 1, region = 2, liveSports = 3, teams = 4 }

    private var account = StreamyAccount.shared
    @AppStorage(Onboarding.signInDeferredKey) private var signInDeferred = false
    @AppStorage(Onboarding.requestedKey) private var requested = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var step = Step.services
    @State private var forward = true
    @State private var chosen: Set<StreamingService> = Onboarding.currentServices
    @State private var country = UserDefaults.standard.string(forKey: "catalogCountry") ?? Onboarding.suggestedCountry
    @State private var watchesLiveSports: Bool? = nil
    @State private var favoriteTeams: [FavoriteTeam] = LiveSportsStore.loadFavoriteTeams()
    #if os(iOS)
    @State private var choosingCountry = false
    #endif

    private let services = StreamingService.ordered(UserDefaults.standard.string(forKey: "serviceOrder") ?? "")
    private var chosenInOrder: [StreamingService] { services.filter(chosen.contains) }
    private var visibleSteps: [Step] {
        watchesLiveSports == true ? [.services, .region, .liveSports, .teams] : [.services, .region, .liveSports]
    }

    private var roomy: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            content
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(isPresented: $choosingCountry) { CountryList(selection: $country) }
        }
        #else
        content
        #endif
    }

    private var content: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: roomy ? 32 : 24) {
                    header
                    Group {
                        switch step {
                        case .services: serviceGrid
                        case .region: region
                        case .liveSports: liveSportsPrompt
                        case .teams: FavoriteTeamsPicker(selection: $favoriteTeams)
                        }
                    }
                    .transition(stepTransition)
                }
                .frame(maxWidth: roomy ? 760 : nil, alignment: .leading)
                .padding(.horizontal, roomy ? 40 : 20)
                .padding(.top, roomy ? 56 : 24)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .background { ServiceWash() }
        .animation(reduceMotion ? nil : .smooth(duration: 0.4), value: step)
    }

    private var stepTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
                           removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity))
    }

    // MARK: Header

    private var firstName: String? {
        guard let name = account.user?.name, let first = name.split(separator: " ").first else { return nil }
        return String(first)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(visibleSteps, id: \.self) { item in
                    Capsule()
                        .fill(item.rawValue <= step.rawValue ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary))
                        .frame(width: item == step ? 28 : 14, height: 6)
                }
                Text("Step \(step.rawValue) of \(visibleSteps.count)")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(step.rawValue) of \(visibleSteps.count)")

            if step == .services, let firstName {
                Text("Welcome, \(firstName)")
                    .font(.system(roomy ? .title2 : .title3, design: .rounded, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.system(roomy ? .largeTitle : .title, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)

            Text(subtitle)
                .font(roomy ? .title3 : .body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .id(step)
    }

    private var title: String {
        switch step {
        case .services: "Which services do you use?"
        case .region: "Where do you watch?"
        case .liveSports: "Do you watch live sports?"
        case .teams: "Favorite teams"
        }
    }

    private var subtitle: String {
        switch step {
        case .services: "Streamy keeps them in one place and searches across all of them. Choose at least one."
        case .region: "What’s on each service depends on the country. Streamy uses this to show what you can actually watch."
        case .liveSports: "Follow live Cricket & Football scores right on Home with one tap to watch."
        case .teams: "Pick your favorite Football & Cricket teams so their live matches appear on Home."
        }
    }

    // MARK: Services

    private var serviceGrid: some View {
        let minimum: CGFloat = typeSize.isAccessibilitySize ? 280 : roomy ? 160 : 140
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: roomy ? 16 : 12)], spacing: roomy ? 16 : 12) {
            ForEach(services) { service in
                ServiceTile(service: service, selected: chosen.contains(service), roomy: roomy, horizontal: typeSize.isAccessibilitySize) {
                    if chosen.contains(service) { chosen.remove(service) } else { chosen.insert(service) }
                }
            }
        }
    }

    // MARK: Region

    private var region: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 0) {
                countryRow
                Divider().padding(.leading, roomy ? 20 : 16)
                HStack(spacing: 12) {
                    Text("Your services")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        ForEach(chosenInOrder.prefix(6)) { ServiceBadge(service: $0, size: 28) }
                    }
                    if chosenInOrder.count > 6 {
                        Text("+\(chosenInOrder.count - 6)").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, roomy ? 20 : 16)
                .padding(.vertical, 14)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Your services: \(chosenInOrder.map(\.displayName).formatted(.list(type: .and)))")
            }
            .background(Welcome.tileBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Label("You can change your services and country anytime in Settings.", systemImage: "gearshape")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var countryRow: some View {
        let label = HStack(spacing: 14) {
            Text(Onboarding.flag(country)).font(.system(size: roomy ? 40 : 34))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(Onboarding.countryName(country)).font(.title3.weight(.semibold))
                Text(country == Onboarding.suggestedCountry ? "From this device’s region" : "Country or region")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
        #if os(macOS)
        HStack {
            label
            Picker("Country or region", selection: $country) {
                ForEach(Onboarding.countryCodes, id: \.self) { code in
                    Text("\(Onboarding.flag(code))  \(Onboarding.countryName(code))").tag(code)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        #else
        Button { choosingCountry = true } label: {
            HStack {
                label
                Text("Change").foregroundStyle(.tint)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, roomy ? 20 : 16)
        .padding(.vertical, 16)
        .accessibilityLabel("Country or region, \(Onboarding.countryName(country))")
        .accessibilityHint("Choose a different country.")
        #endif
    }

    // MARK: Live Sports Gate

    private var liveSportsPrompt: some View {
        VStack(spacing: 14) {
            liveSportsOption(
                selected: watchesLiveSports == true,
                symbol: "sportscourt.fill",
                heading: "Yes, I watch live sports",
                detail: "Pick your favorite Cricket & Football teams to see live scores on Home."
            ) {
                watchesLiveSports = true
            }
            liveSportsOption(
                selected: watchesLiveSports == false,
                symbol: "film.stack",
                heading: "No, skip live sports",
                detail: "Hide the live sports section. You can turn it on anytime in Settings."
            ) {
                watchesLiveSports = false
            }
        }
    }

    private func liveSportsOption(selected: Bool, symbol: String, heading: String, detail: String, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: roomy ? 18 : 16, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: symbol)
                    .font(.title2)
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(heading).font(.headline).foregroundStyle(Color.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            }
            .padding(roomy ? 20 : 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape.fill(Welcome.tileBackground)
                shape.fill(Color.accentColor.opacity(selected ? 0.1 : 0))
            }
            .overlay {
                shape.strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: selected ? 2 : 1)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    // MARK: Footer

    private var canContinue: Bool {
        switch step {
        case .services: !chosen.isEmpty
        case .region: !chosen.isEmpty
        case .liveSports: watchesLiveSports != nil
        case .teams: !chosen.isEmpty
        }
    }

    private var primaryButtonTitle: String {
        switch step {
        case .services, .region: "Continue"
        case .liveSports: watchesLiveSports == false ? "Start Watching" : "Continue"
        case .teams: "Start Watching"
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            if !roomy && step == .teams {
                VStack(spacing: 10) {
                    Button {
                        Onboarding.finish(services: chosenInOrder, country: country, watchesLiveSports: true, favoriteTeams: favoriteTeams, account: account.user?.id)
                    } label: {
                        Text("Start Watching").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(chosen.isEmpty)
                    .keyboardShortcut(.defaultAction)

                    HStack {
                        Button("Back") { go(to: .liveSports) }
                            .keyboardShortcut(.cancelAction)
                        Spacer()
                        Button("Choose Later") {
                            Onboarding.finish(services: chosenInOrder, country: country, watchesLiveSports: true, favoriteTeams: nil, account: account.user?.id)
                        }
                    }
                    .font(.callout)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: 12) {
                    if step == .services, account.user == nil, signInDeferred, !requested {
                        // Came here from "Sign Up Later": go back to the welcome screen to sign in instead.
                        Button("Back") { signInDeferred = false }
                            .controlSize(.large)
                            .keyboardShortcut(.cancelAction)
                            .accessibilityHint("Returns to sign-in")
                    } else if step != .services {
                        Button("Back") {
                            switch step {
                            case .region: go(to: .services)
                            case .liveSports: go(to: .region)
                            case .teams: go(to: .liveSports)
                            case .services: break
                            }
                        }
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)
                    } else {
                        Text(chosen.isEmpty ? "None selected" : "\(chosen.count) selected")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .animation(reduceMotion ? nil : .default, value: chosen.count)
                    }
                    Spacer(minLength: 0)
                    if step == .teams {
                        Button("Choose Later") {
                            Onboarding.finish(services: chosenInOrder, country: country, watchesLiveSports: true, favoriteTeams: nil, account: account.user?.id)
                        }
                        .controlSize(.large)
                    }
                    Button {
                        switch step {
                        case .services: go(to: .region)
                        case .region: go(to: .liveSports)
                        case .liveSports:
                            if watchesLiveSports == true {
                                go(to: .teams)
                            } else {
                                Onboarding.finish(services: chosenInOrder, country: country, watchesLiveSports: false, favoriteTeams: [], account: account.user?.id)
                            }
                        case .teams:
                            Onboarding.finish(services: chosenInOrder, country: country, watchesLiveSports: true, favoriteTeams: favoriteTeams, account: account.user?.id)
                        }
                    } label: {
                        Text(primaryButtonTitle)
                            .frame(minWidth: roomy ? 140 : 120)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!canContinue)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityHint(chosen.isEmpty ? "Choose at least one service first." : "")
                }
                .frame(maxWidth: roomy ? 760 : nil)
                .padding(.horizontal, roomy ? 40 : 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
        }
        .background(.bar)
    }

    private func go(to next: Step) {
        forward = next.rawValue > step.rawValue
        step = next
    }
}

/// One selectable service: the provider's badge, its name and a check. Selection tints the tile in the provider's colour.
private struct ServiceTile: View {
    let service: StreamingService
    let selected: Bool
    let roomy: Bool
    let horizontal: Bool
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: roomy ? 18 : 16, style: .continuous)
        Button(action: toggle) {
            Group {
                if horizontal {
                    HStack(spacing: 14) {
                        ServiceBadge(service: service, size: 44)
                        Text(service.displayName).font(.headline)
                        Spacer(minLength: 8)
                        check
                    }
                } else {
                    VStack(spacing: 12) {
                        ServiceBadge(service: service, size: roomy ? 60 : 52)
                            .shadow(color: .black.opacity(selected ? 0.2 : 0.1), radius: selected ? 8 : 4, y: selected ? 4 : 2)
                            .scaleEffect(selected && !reduceMotion ? 1.04 : 1)
                        Text(service.displayName)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .topTrailing) { check.offset(x: roomy ? 6 : 4, y: roomy ? -6 : -4) }
                }
            }
            .padding(roomy ? 20 : 16)
            .frame(maxWidth: .infinity)
            .background {
                shape.fill(Welcome.tileBackground)
                shape.fill(service.accentColor.opacity(selected ? 0.12 : 0))
            }
            .overlay {
                shape.strokeBorder(selected ? AnyShapeStyle(service.accentColor) : AnyShapeStyle(.separator), lineWidth: selected ? 2 : 1)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.35), value: selected)
        .accessibilityLabel(service.displayName)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityHint(selected ? "Removes this service." : "Adds this service.")
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: selected)
        #endif
    }

    private var check: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary), selected ? AnyShapeStyle(service.accentColor) : AnyShapeStyle(.clear))
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

#if os(iOS)
/// Every country, searchable, with the device's own region pinned first.
private struct CountryList: View {
    @Binding var selection: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let all = Onboarding.countryCodes
        let matches = query.isEmpty ? all : all.filter { Onboarding.countryName($0).localizedStandardContains(query) || $0.localizedCaseInsensitiveContains(query) }
        List {
            if query.isEmpty {
                Section("This Device") { row(Onboarding.suggestedCountry) }
            }
            Section(query.isEmpty ? "All Countries and Regions" : "Results") {
                ForEach(matches, id: \.self, content: row)
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .navigationTitle("Country or Region")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ code: String) -> some View {
        Button {
            selection = code
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Text(Onboarding.flag(code)).accessibilityHidden(true)
                Text(Onboarding.countryName(code)).foregroundStyle(Color.primary)
                Spacer()
                if code == selection { Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold) }
            }
        }
        .accessibilityAddTraits(code == selection ? [.isSelected] : [])
    }
}
#endif

#if os(iOS)
/// Shared size for the two sign-in buttons, so Sign in with Apple and Google match wherever they appear.
enum SignInButtonMetrics {
    static let height: CGFloat = 50
    static let cornerRadius: CGFloat = 12
}

/// "Continue with Google", drawn to match the system Sign in with Apple button: same height, corners and type, a
/// Google "G" in place of the Apple logo, and a neutral fill so neither choice looks more important.
struct GoogleSignInButton: View {
    let title: String
    var busy = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Text("G")
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.26, green: 0.52, blue: 0.96))
                        .accessibilityHidden(true)
                }
                Text(title).font(.system(size: 19, weight: .medium))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: SignInButtonMetrics.height)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: SignInButtonMetrics.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SignInButtonMetrics.cornerRadius, style: .continuous).strokeBorder(.separator))
            .contentShape(RoundedRectangle(cornerRadius: SignInButtonMetrics.cornerRadius, style: .continuous))
            .opacity(isEnabled || busy ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Google sign-in, where you can choose which account to use.")
    }
}
#endif

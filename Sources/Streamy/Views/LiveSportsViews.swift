import SwiftUI

private enum SportsStyle {
    static var cardBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    static var fieldBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .tertiarySystemFill)
        #endif
    }
}

/// A red "LIVE" capsule used across the sports surfaces.
private struct LiveBadge: View {
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(.white).frame(width: 5, height: 5)
            Text(count.map { "LIVE \($0)" } ?? "LIVE")
                .font(.caption2.weight(.heavy))
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.red, in: Capsule())
        .accessibilityLabel(count.map { "\($0) live" } ?? "Live")
    }
}

// MARK: - Favorite teams picker

/// Choose favorite Football and Cricket teams from the catalog, or add a custom one by name.
struct FavoriteTeamsPicker: View {
    @Binding var selection: [FavoriteTeam]

    private enum Filter: String, CaseIterable, Identifiable {
        case all, football, cricket
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "All"
            case .football: "Football"
            case .cricket: "Cricket"
            }
        }
        var sport: SportKind? {
            switch self {
            case .all: nil
            case .football: .football
            case .cricket: .cricket
            }
        }
    }

    @State private var filter = Filter.all
    @State private var query = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleTeams: [FavoriteTeam] {
        let q = trimmedQuery
        return FavoriteTeam.catalog.filter { team in
            if let sport = filter.sport, team.sport != sport { return false }
            guard !q.isEmpty else { return true }
            return team.name.localizedStandardContains(q)
                || team.shortName.localizedStandardContains(q)
                || team.leagueHint.localizedStandardContains(q)
        }
    }

    /// True when the query names a team that isn't already in the catalog or the selection.
    private var offersCustom: Bool {
        let q = trimmedQuery
        guard !q.isEmpty else { return false }
        let all = FavoriteTeam.catalog + selection
        return !all.contains { $0.name.compare(q, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            || $0.shortName.compare(q, options: .caseInsensitive) == .orderedSame }
    }

    private var customSports: [SportKind] { filter.sport.map { [$0] } ?? SportKind.allCases }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Sport", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            searchField

            if !selection.isEmpty { selectedBar }

            if offersCustom {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(customSports) { sport in
                        Button {
                            add(FavoriteTeam.custom(name: trimmedQuery, sport: sport))
                            query = ""
                        } label: {
                            Label("Add \"\(trimmedQuery)\" as \(sport.displayName) team", systemImage: "plus.circle.fill")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if visibleTeams.isEmpty && !offersCustom {
                Text("No teams match.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
                    ForEach(visibleTeams) { team in
                        TeamTile(team: team, selected: isSelected(team)) { toggle(team) }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: selection)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search teams or leagues", text: $query)
                .textFieldStyle(.plain)
                #if os(iOS)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
                #endif
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(SportsStyle.fieldBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator, lineWidth: 0.5) }
    }

    private var selectedBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(selection) { team in
                    HStack(spacing: 6) {
                        TeamLogoView(url: team.logoURL, fallbackSymbol: team.sport.symbolName, size: 16)
                        Text(team.name).font(.callout.weight(.medium)).lineLimit(1)
                        Button { remove(team) } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(team.name)")
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 6)
                    .padding(.vertical, 5)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.4), lineWidth: 1) }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func isSelected(_ team: FavoriteTeam) -> Bool { selection.contains { $0.id == team.id } }

    private func toggle(_ team: FavoriteTeam) {
        if isSelected(team) { remove(team) } else { add(team) }
    }

    private func add(_ team: FavoriteTeam) {
        guard !isSelected(team) else { return }
        selection.append(team)
    }

    private func remove(_ team: FavoriteTeam) {
        selection.removeAll { $0.id == team.id }
    }
}

private struct TeamLogoView: View {
    let url: URL?
    let fallbackSymbol: String
    let size: CGFloat

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                    } else {
                        fallbackIcon
                    }
                }
            } else {
                fallbackIcon
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var fallbackIcon: some View {
        Image(systemName: fallbackSymbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(Color.accentColor)
    }
}

private struct TeamTile: View {
    let team: FavoriteTeam
    let selected: Bool
    let toggle: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: toggle) {
            HStack(spacing: 10) {
                TeamLogoView(url: team.logoURL, fallbackSymbol: team.sport.symbolName, size: 28)
                    .padding(3)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(team.name).font(.callout.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                    Text(team.leagueHint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                    .contentTransition(.symbolEffect(.replace))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background {
                shape.fill(SportsStyle.cardBackground)
                shape.fill(Color.accentColor.opacity(selected ? 0.1 : 0))
            }
            .overlay {
                shape.strokeBorder(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator), lineWidth: selected ? 1.5 : 0.5)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(team.name), \(team.sport.displayName), \(team.leagueHint)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: selected)
        #endif
    }
}

// MARK: - Home tray

/// Live and upcoming matches for favorite teams. Takes no space when disabled, unconfigured or empty.
struct LiveSportsTray: View {
    let sports: LiveSportsStore
    let onOpen: (URL, StreamingService) -> Void

    @AppStorage(LiveSportsStore.enabledKey) private var enabled = true
    @AppStorage(LiveSportsStore.favoriteTeamsKey) private var favoriteTeamsRaw = ""

    private var followsCricket: Bool {
        favoriteTeamsRaw.split(separator: ",").contains { FavoriteTeam.byID(String($0))?.sport == .cricket }
    }

    var body: some View {
        if !enabled || favoriteTeamsRaw.isEmpty || (sports.matches.isEmpty && !sports.isRefreshing) {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                header
                if followsCricket && !sports.hasCricketAPIKey {
                    Label("Add a free CricketData.org key in Settings for live cricket scores.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        if sports.matches.isEmpty {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(SportsStyle.cardBackground)
                                    .frame(width: 265, height: 128)
                                    .redacted(reason: .placeholder)
                            }
                        } else {
                            ForEach(sports.matches) { match in
                                LiveMatchCard(match: match, onOpen: onOpen)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Live & Upcoming Sports")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if !sports.liveMatches.isEmpty {
                LiveBadge(count: sports.liveMatches.count)
            }
            Spacer(minLength: 8)
            Button {
                Task { await sports.refresh(force: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.callout.weight(.medium))
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: sports.isRefreshing)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(sports.isRefreshing)
            .help("Refresh scores")
            .accessibilityLabel("Refresh scores")
        }
    }
}

private struct LiveMatchCard: View {
    let match: LiveSportsMatch
    let onOpen: (URL, StreamingService) -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button { onOpen(match.watchURL, match.suggestedService) } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    if match.isLive {
                        LiveBadge()
                        Text(match.statusText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else {
                        Text(match.statusText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(match.competition)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                VStack(spacing: 6) {
                    TeamScoreRow(name: match.homeTeam, score: match.homeScore, logo: match.homeLogo, sport: match.sport)
                    TeamScoreRow(name: match.awayTeam, score: match.awayScore, logo: match.awayLogo, sport: match.sport)
                }

                Divider()

                HStack(spacing: 6) {
                    ServiceBadge(service: match.suggestedService, size: 16)
                    Text("Watch on \(match.suggestedService.displayName)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .frame(width: 265, alignment: .leading)
            .background(SportsStyle.cardBackground, in: shape)
            .overlay {
                shape.strokeBorder(match.isLive ? AnyShapeStyle(Color.red.opacity(0.5)) : AnyShapeStyle(.separator),
                                   lineWidth: match.isLive ? 1 : 0.5)
            }
            .shadow(color: .black.opacity(hovering ? 0.12 : 0.05), radius: hovering ? 8 : 3, y: hovering ? 4 : 1)
            .scaleEffect(hovering ? 1.015 : 1)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.smooth(duration: 0.18), value: hovering)
        .accessibilityLabel("\(match.tickerText). Watch on \(match.suggestedService.displayName)")
        .contextMenu {
            Button("Watch on \(match.suggestedService.displayName)") {
                onOpen(match.watchURL, match.suggestedService)
            }
            Menu("Open on Another Service") {
                ForEach(LiveSportsMatch.sportsServices, id: \.self) { service in
                    Button(service.displayName) { onOpen(LiveSportsMatch.sportsURL(for: service), service) }
                }
            }
            PlayOnDeviceMenu(title: match.title, url: match.watchURL)
        }
    }
}

private struct TeamScoreRow: View {
    let name: String
    let score: String?
    let logo: URL?
    let sport: SportKind

    var body: some View {
        HStack(spacing: 8) {
            AsyncImage(url: logo) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: sport.symbolName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)
            Text(name)
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 6)
            if let score, !score.isEmpty {
                Text(score)
                    .font(.callout.weight(.bold).monospacedDigit())
                    .fontDesign(.monospaced)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Menu bar

#if os(macOS)
/// Compact menu bar popover: live matches first, then upcoming, each a one-click open.
struct LiveSportsMenuBarContent: View {
    let sports: LiveSportsStore
    let onOpen: (URL, StreamingService) -> Void
    let onOpenStreamy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Live Sports").font(.headline)
                if !sports.liveMatches.isEmpty { LiveBadge(count: sports.liveMatches.count) }
                Spacer()
                if sports.isRefreshing { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if sports.liveMatches.isEmpty && sports.upcomingMatches.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "sportscourt")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(LiveSportsStore.loadFavoriteTeams().isEmpty
                         ? "Choose favorite teams in Settings."
                         : "No live or upcoming matches for your teams.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 14)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if !sports.liveMatches.isEmpty {
                            sectionTitle("Live")
                            ForEach(sports.liveMatches) { row($0) }
                        }
                        if !sports.upcomingMatches.isEmpty {
                            sectionTitle("Upcoming")
                            ForEach(sports.upcomingMatches) { row($0) }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 360)
            }

            Divider()

            HStack {
                Button {
                    Task { await sports.refresh(force: true) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(sports.isRefreshing)
                Spacer()
                Button("Open Streamy", action: onOpenStreamy)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 320)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    private func row(_ match: LiveSportsMatch) -> some View {
        MenuBarMatchRow(match: match) { onOpen(match.watchURL, match.suggestedService) }
    }
}

private struct MenuBarMatchRow: View {
    let match: LiveSportsMatch
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ServiceBadge(service: match.suggestedService, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(match.tickerText)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if match.isLive {
                            Circle().fill(.red).frame(width: 6, height: 6)
                        }
                        Text(match.statusText)
                            .foregroundStyle(match.isLive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
                        Text("· \(match.competition)").foregroundStyle(.tertiary)
                    }
                    .font(.caption)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "play.fill")
                    .font(.caption2)
                    .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .onHover { hovering = $0 }
        .help("Watch on \(match.suggestedService.displayName)")
    }
}
#endif

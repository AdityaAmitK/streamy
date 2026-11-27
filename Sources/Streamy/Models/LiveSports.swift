import Foundation
import Observation

enum SportKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case football
    case cricket

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .football: "Football"
        case .cricket: "Cricket"
        }
    }
    var symbolName: String {
        switch self {
        case .football: "soccerball"
        case .cricket: "figure.cricket"
        }
    }
}

struct FavoriteTeam: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let shortName: String
    let sport: SportKind
    let leagueHint: String
    let aliases: [String]
    let logoURL: URL?

    init(id: String, name: String, shortName: String, sport: SportKind, leagueHint: String, aliases: [String] = [], logo: String? = nil) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.sport = sport
        self.leagueHint = leagueHint
        self.aliases = aliases
        self.logoURL = logo.flatMap(URL.init(string:))
    }

    static func custom(name: String, sport: SportKind) -> FavoriteTeam {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = trimmed.lowercased().filter { $0.isLetter || $0.isNumber }
        let short = String(trimmed.prefix(3)).uppercased()
        return FavoriteTeam(
            id: "custom:\(sport.rawValue):\(slug)",
            name: trimmed,
            shortName: short.isEmpty ? "TM" : short,
            sport: sport,
            leagueHint: "Custom",
            aliases: [trimmed]
        )
    }

    func matches(teamName: String) -> Bool {
        let candidate = Self.normalize(teamName)
        guard !candidate.isEmpty else { return false }
        let terms = ([name] + aliases).map(Self.normalize).filter { !$0.isEmpty }
        for term in terms {
            if candidate == term { return true }
            if term.count >= 5 && (candidate.contains(term) || term.contains(candidate)) { return true }
        }
        return false
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: "fc ", with: "")
            .replacingOccurrences(of: " fc", with: "")
            .replacingOccurrences(of: "cf ", with: "")
            .replacingOccurrences(of: " cf", with: "")
            .replacingOccurrences(of: "afc ", with: "")
            .replacingOccurrences(of: " afc", with: "")
            .filter { $0.isLetter || $0.isNumber || $0 == " " }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let catalog: [FavoriteTeam] = [
        // Premier League
        FavoriteTeam(id: "arsenal", name: "Arsenal", shortName: "ARS", sport: .football, leagueHint: "Premier League", aliases: ["Arsenal FC"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/359.png"),
        FavoriteTeam(id: "chelsea", name: "Chelsea", shortName: "CHE", sport: .football, leagueHint: "Premier League", aliases: ["Chelsea FC"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/363.png"),
        FavoriteTeam(id: "liverpool", name: "Liverpool", shortName: "LIV", sport: .football, leagueHint: "Premier League", aliases: ["Liverpool FC"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/364.png"),
        FavoriteTeam(id: "man-city", name: "Manchester City", shortName: "MCI", sport: .football, leagueHint: "Premier League", aliases: ["Man City", "Manchester City FC"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/382.png"),
        FavoriteTeam(id: "man-utd", name: "Manchester United", shortName: "MUN", sport: .football, leagueHint: "Premier League", aliases: ["Man United", "Man Utd", "Manchester Utd"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/360.png"),
        FavoriteTeam(id: "tottenham", name: "Tottenham Hotspur", shortName: "TOT", sport: .football, leagueHint: "Premier League", aliases: ["Tottenham", "Spurs"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/367.png"),
        FavoriteTeam(id: "newcastle", name: "Newcastle United", shortName: "NEW", sport: .football, leagueHint: "Premier League", aliases: ["Newcastle"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/361.png"),
        FavoriteTeam(id: "aston-villa", name: "Aston Villa", shortName: "AVL", sport: .football, leagueHint: "Premier League", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/362.png"),
        // La Liga & Europe
        FavoriteTeam(id: "real-madrid", name: "Real Madrid", shortName: "RMA", sport: .football, leagueHint: "La Liga", aliases: ["Real Madrid CF"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/86.png"),
        FavoriteTeam(id: "barcelona", name: "Barcelona", shortName: "BAR", sport: .football, leagueHint: "La Liga", aliases: ["FC Barcelona", "Barca"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/83.png"),
        FavoriteTeam(id: "atletico", name: "Atlético Madrid", shortName: "ATM", sport: .football, leagueHint: "La Liga", aliases: ["Atletico Madrid", "Atletico de Madrid"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/1068.png"),
        FavoriteTeam(id: "bayern", name: "Bayern Munich", shortName: "BAY", sport: .football, leagueHint: "Bundesliga", aliases: ["FC Bayern Munich", "Bayern München", "FC Bayern München"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/132.png"),
        FavoriteTeam(id: "dortmund", name: "Borussia Dortmund", shortName: "BVB", sport: .football, leagueHint: "Bundesliga", aliases: ["Dortmund"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/124.png"),
        FavoriteTeam(id: "leverkusen", name: "Bayer Leverkusen", shortName: "B04", sport: .football, leagueHint: "Bundesliga", aliases: ["Leverkusen"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/131.png"),
        FavoriteTeam(id: "psg", name: "Paris Saint-Germain", shortName: "PSG", sport: .football, leagueHint: "Ligue 1", aliases: ["PSG", "Paris SG"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/160.png"),
        FavoriteTeam(id: "inter-milan", name: "Inter Milan", shortName: "INT", sport: .football, leagueHint: "Serie A", aliases: ["Internazionale", "FC Internazionale Milano", "Inter"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/110.png"),
        FavoriteTeam(id: "ac-milan", name: "AC Milan", shortName: "ACM", sport: .football, leagueHint: "Serie A", aliases: ["Milan"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/103.png"),
        FavoriteTeam(id: "juventus", name: "Juventus", shortName: "JUV", sport: .football, leagueHint: "Serie A", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/111.png"),
        FavoriteTeam(id: "napoli", name: "Napoli", shortName: "NAP", sport: .football, leagueHint: "Serie A", aliases: ["SSC Napoli"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/114.png"),
        FavoriteTeam(id: "inter-miami", name: "Inter Miami", shortName: "MIA", sport: .football, leagueHint: "MLS", aliases: ["Inter Miami CF"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/20232.png"),
        FavoriteTeam(id: "al-nassr", name: "Al Nassr", shortName: "NAS", sport: .football, leagueHint: "Saudi Pro League", aliases: ["Al-Nassr"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/817.png"),
        // ISL & Football National Teams
        FavoriteTeam(id: "mohun-bagan", name: "Mohun Bagan SG", shortName: "MBSG", sport: .football, leagueHint: "ISL", aliases: ["Mohun Bagan", "Mohun Bagan Super Giant"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/20774.png"),
        FavoriteTeam(id: "mumbai-city", name: "Mumbai City", shortName: "MCFC", sport: .football, leagueHint: "ISL", aliases: ["Mumbai City FC"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/18002.png"),
        FavoriteTeam(id: "bengaluru-fc", name: "Bengaluru FC", shortName: "BFC", sport: .football, leagueHint: "ISL", aliases: ["Bengaluru"], logo: "https://a.espncdn.com/i/teamlogos/soccer/500/18851.png"),
        FavoriteTeam(id: "kerala-blasters", name: "Kerala Blasters", shortName: "KBFC", sport: .football, leagueHint: "ISL", logo: "https://a.espncdn.com/i/teamlogos/soccer/500/17997.png"),
        FavoriteTeam(id: "india-football", name: "India", shortName: "IND", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/ind.png"),
        FavoriteTeam(id: "argentina-football", name: "Argentina", shortName: "ARG", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/arg.png"),
        FavoriteTeam(id: "brazil-football", name: "Brazil", shortName: "BRA", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/bra.png"),
        FavoriteTeam(id: "england-football", name: "England", shortName: "ENG", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/eng.png"),
        FavoriteTeam(id: "spain-football", name: "Spain", shortName: "ESP", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/esp.png"),
        FavoriteTeam(id: "france-football", name: "France", shortName: "FRA", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/fra.png"),
        FavoriteTeam(id: "portugal-football", name: "Portugal", shortName: "POR", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/por.png"),
        FavoriteTeam(id: "germany-football", name: "Germany", shortName: "GER", sport: .football, leagueHint: "International", logo: "https://a.espncdn.com/i/teamlogos/countries/500/ger.png"),

        // Cricket International
        FavoriteTeam(id: "india-cricket", name: "India", shortName: "IND", sport: .cricket, leagueHint: "International", aliases: ["India", "IND", "India Women"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/ind.png"),
        FavoriteTeam(id: "australia-cricket", name: "Australia", shortName: "AUS", sport: .cricket, leagueHint: "International", aliases: ["Australia", "AUS"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/aus.png"),
        FavoriteTeam(id: "england-cricket", name: "England", shortName: "ENG", sport: .cricket, leagueHint: "International", aliases: ["England", "ENG"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/eng.png"),
        FavoriteTeam(id: "south-africa-cricket", name: "South Africa", shortName: "SA", sport: .cricket, leagueHint: "International", aliases: ["South Africa", "RSA"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/rsa.png"),
        FavoriteTeam(id: "new-zealand-cricket", name: "New Zealand", shortName: "NZ", sport: .cricket, leagueHint: "International", aliases: ["New Zealand", "NZ"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/nzl.png"),
        FavoriteTeam(id: "pakistan-cricket", name: "Pakistan", shortName: "PAK", sport: .cricket, leagueHint: "International", aliases: ["Pakistan", "PAK"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/pak.png"),
        FavoriteTeam(id: "sri-lanka-cricket", name: "Sri Lanka", shortName: "SL", sport: .cricket, leagueHint: "International", aliases: ["Sri Lanka", "SL"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/sri.png"),
        FavoriteTeam(id: "west-indies-cricket", name: "West Indies", shortName: "WI", sport: .cricket, leagueHint: "International", aliases: ["West Indies", "WI"], logo: "https://a.espncdn.com/i/teamlogos/cricket/500/4.png"),
        FavoriteTeam(id: "afghanistan-cricket", name: "Afghanistan", shortName: "AFG", sport: .cricket, leagueHint: "International", aliases: ["Afghanistan", "AFG"], logo: "https://a.espncdn.com/i/teamlogos/countries/500/afg.png"),
        // IPL
        FavoriteTeam(id: "mi", name: "Mumbai Indians", shortName: "MI", sport: .cricket, leagueHint: "IPL", aliases: ["Mumbai Indians", "MI"], logo: "https://scores.iplt20.com/ipl/teamlogos/MI.png"),
        FavoriteTeam(id: "csk", name: "Chennai Super Kings", shortName: "CSK", sport: .cricket, leagueHint: "IPL", aliases: ["Chennai Super Kings", "CSK"], logo: "https://scores.iplt20.com/ipl/teamlogos/CSK.png"),
        FavoriteTeam(id: "rcb", name: "Royal Challengers Bengaluru", shortName: "RCB", sport: .cricket, leagueHint: "IPL", aliases: ["Royal Challengers Bangalore", "Royal Challengers Bengaluru", "RCB"], logo: "https://scores.iplt20.com/ipl/teamlogos/RCB.png"),
        FavoriteTeam(id: "kkr", name: "Kolkata Knight Riders", shortName: "KKR", sport: .cricket, leagueHint: "IPL", aliases: ["Kolkata Knight Riders", "KKR"], logo: "https://scores.iplt20.com/ipl/teamlogos/KKR.png"),
        FavoriteTeam(id: "srh", name: "Sunrisers Hyderabad", shortName: "SRH", sport: .cricket, leagueHint: "IPL", aliases: ["Sunrisers Hyderabad", "SRH"], logo: "https://scores.iplt20.com/ipl/teamlogos/SRH.png"),
        FavoriteTeam(id: "rr", name: "Rajasthan Royals", shortName: "RR", sport: .cricket, leagueHint: "IPL", aliases: ["Rajasthan Royals", "RR"], logo: "https://scores.iplt20.com/ipl/teamlogos/RR.png"),
        FavoriteTeam(id: "dc", name: "Delhi Capitals", shortName: "DC", sport: .cricket, leagueHint: "IPL", aliases: ["Delhi Capitals", "DC"], logo: "https://scores.iplt20.com/ipl/teamlogos/DC.png"),
        FavoriteTeam(id: "pbks", name: "Punjab Kings", shortName: "PBKS", sport: .cricket, leagueHint: "IPL", aliases: ["Punjab Kings", "PBKS"], logo: "https://scores.iplt20.com/ipl/teamlogos/PBKS.png"),
        FavoriteTeam(id: "gt", name: "Gujarat Titans", shortName: "GT", sport: .cricket, leagueHint: "IPL", aliases: ["Gujarat Titans", "GT"], logo: "https://scores.iplt20.com/ipl/teamlogos/GT.png"),
        FavoriteTeam(id: "lsg", name: "Lucknow Super Giants", shortName: "LSG", sport: .cricket, leagueHint: "IPL", aliases: ["Lucknow Super Giants", "LSG"], logo: "https://scores.iplt20.com/ipl/teamlogos/LSG.png"),
    ]

    static func byID(_ id: String) -> FavoriteTeam? {
        if let known = catalog.first(where: { $0.id == id }) { return known }
        if id.hasPrefix("custom:") {
            let parts = id.split(separator: ":", maxSplits: 2).map(String.init)
            if parts.count == 3, let sport = SportKind(rawValue: parts[1]) {
                return FavoriteTeam(id: id, name: parts[2], shortName: String(parts[2].prefix(3)).uppercased(), sport: sport, leagueHint: "Custom", aliases: [parts[2]])
            }
        }
        return nil
    }
}

struct LiveSportsMatch: Identifiable, Hashable, Codable, Sendable {
    enum MatchState: String, Codable, Sendable { case live, upcoming, finished }

    let id: String
    let sport: SportKind
    let competition: String
    let competitionSlug: String
    let homeTeam: String
    let homeShort: String
    let homeScore: String?
    let homeLogo: URL?
    let awayTeam: String
    let awayShort: String
    let awayScore: String?
    let awayLogo: URL?
    let state: MatchState
    let statusText: String
    let startDate: Date?
    let matchedTeamIDs: [String]

    var isLive: Bool { state == .live }
    var title: String { "\(homeTeam) vs \(awayTeam)" }

    /// Short live ticker suitable for the macOS menu bar.
    var tickerText: String {
        let score: String
        if let h = homeScore, let a = awayScore, !h.isEmpty || !a.isEmpty {
            score = "\(homeShort) \(h)–\(a) \(awayShort)"
        } else {
            score = "\(homeShort) vs \(awayShort)"
        }
        return statusText.isEmpty ? score : "\(score) · \(statusText)"
    }

    /// Maps a competition to the Indian OTT service that carries its broadcast rights.
    var suggestedService: StreamingService {
        let slug = competitionSlug.lowercased()
        let comp = competition.lowercased()

        // Football rights in India
        if slug.contains("premier-league") || slug.hasPrefix("eng.1") || comp.contains("premier league") { return .jiohotstar }
        if slug.contains("uefa") || slug.contains("champions-league") || slug.contains("europa-league") || slug.contains("conference-league")
            || comp.contains("champions league") || comp.contains("europa league") || comp.contains("conference league") { return .sonyliv }
        if slug.contains("bundesliga") || slug.hasPrefix("ger.") || comp.contains("bundesliga") { return .sonyliv }
        if slug.contains("fa-cup") || slug.hasPrefix("eng.fa") || comp.contains("fa cup") { return .sonyliv }
        if slug.contains("laliga") || slug.contains("la-liga") || slug.contains("copa-del-rey") || slug.hasPrefix("esp.")
            || comp.contains("la liga") || comp.contains("laliga") || comp.contains("copa del rey") { return .fancode }
        if slug.contains("carabao") || slug.contains("efl") || slug.hasPrefix("eng.league_cup") || slug.hasPrefix("eng.2")
            || comp.contains("carabao") || comp.contains("efl") { return .fancode }
        if slug.contains("indian-super-league") || slug.hasPrefix("ind.") || comp.contains("indian super league") || comp.contains("isl") { return .jiohotstar }
        if slug.contains("serie-a") || slug.hasPrefix("ita.") || comp.contains("serie a") { return .fancode }
        if slug.contains("ligue-1") || slug.hasPrefix("fra.") || comp.contains("ligue 1") { return .fancode }
        if slug.contains("nations-league") || slug.contains("euro") || slug.contains("friendly") || slug.contains("friendlies")
            || comp.contains("nations league") || comp.contains("friendly") { return .sonyliv }
        if slug.contains("saudi") || comp.contains("saudi") { return .sonyliv }
        if slug.contains("mls") || comp.contains("mls") { return .fancode }

        // Cricket rights in India
        if sport == .cricket {
            if comp.contains("ipl") || comp.contains("indian premier") || comp.contains("icc") || comp.contains("world cup") || comp.contains("champions trophy") || comp.contains("wpl") {
                return .jiohotstar
            }
            if comp.contains("ilt20") { return .zee5 }
            if comp.contains("big bash") || comp.contains("bbl") || comp.contains("cpl") || comp.contains("sa20") || comp.contains("super smash") || comp.contains("the hundred") {
                return .fancode
            }
            if comp.contains("england") || comp.contains("australia") || comp.contains("sri lanka") || comp.contains("asia cup") {
                return .sonyliv
            }
            return .jiohotstar
        }

        return .jiohotstar
    }

    var watchURL: URL { Self.sportsURL(for: suggestedService) }

    static func sportsURL(for service: StreamingService) -> URL {
        switch service {
        case .jiohotstar: URL(string: "https://www.hotstar.com/in/sports")!
        case .sonyliv: URL(string: "https://www.sonyliv.com/custompage/sports-2245")!
        case .fancode: URL(string: "https://www.fancode.com")!
        case .zee5: URL(string: "https://www.zee5.com/sports")!
        default: service.homeURL
        }
    }

    static let sportsServices: [StreamingService] = [.jiohotstar, .sonyliv, .fancode, .zee5]
}

/// Live and upcoming Football & Cricket matches for the user's favorite teams.
///
/// - Football uses ESPN's public scoreboard JSON (no API key required).
/// - Cricket uses CricketData.org when an optional API key is saved in `LocalCredentials`.
/// - Results are cached on disk and polled gently (60s when a favorite team is live, 10 min otherwise).
@MainActor @Observable
final class LiveSportsStore {
    static let shared = LiveSportsStore()
    static let favoriteTeamsKey = "favoriteSportsTeams"
    static let enabledKey = "homeShowsLiveSports"
    static let menuBarKey = "menuBarShowsLiveSports"
    static let cricketAPIKeyName = "CRICKETDATA_API_KEY"

    private(set) var matches: [LiveSportsMatch] = []
    private(set) var isRefreshing = false
    private(set) var updatedAt: Date?
    private(set) var error: String?

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var lastCricketFetch: Date?
    @ObservationIgnored private let cacheFile: URL

    private struct Cache: Codable { var matches: [LiveSportsMatch]; var updatedAt: Date }

    var liveMatches: [LiveSportsMatch] { matches.filter { $0.state == .live } }
    var upcomingMatches: [LiveSportsMatch] { matches.filter { $0.state == .upcoming } }
    var hasCricketAPIKey: Bool { LocalCredentials.get(Self.cricketAPIKeyName) != nil }

    init() {
        cacheFile = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("live-sports.json")
        if let data = try? Data(contentsOf: cacheFile), let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            matches = cache.matches
            updatedAt = cache.updatedAt
        }
    }

    static func loadFavoriteTeams(_ defaults: UserDefaults = .standard) -> [FavoriteTeam] {
        let raw = defaults.string(forKey: favoriteTeamsKey) ?? ""
        return raw.split(separator: ",").compactMap { FavoriteTeam.byID(String($0)) }
    }

    static func saveFavoriteTeams(_ teams: [FavoriteTeam], _ defaults: UserDefaults = .standard) {
        var seen: Set<String> = []
        let unique = teams.filter { seen.insert($0.id).inserted }
        defaults.set(unique.map(\.id).joined(separator: ","), forKey: favoriteTeamsKey)
    }

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: enabledKey) == nil { return true }
        return defaults.bool(forKey: enabledKey)
    }

    func saveCricketAPIKey(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try LocalCredentials.set(Self.cricketAPIKeyName, value: trimmed)
            return true
        } catch {
            self.error = "Couldn't save CricketData API key."
            return false
        }
    }

    func removeCricketAPIKey() {
        try? LocalCredentials.set(Self.cricketAPIKeyName, value: nil)
        lastCricketFetch = nil
    }

    func refresh(force: Bool = false) async {
        if let refreshing { return await refreshing.value }
        let favorites = Self.loadFavoriteTeams()
        guard !favorites.isEmpty, Self.isEnabled() else {
            matches = []
            error = nil
            return
        }

        let minInterval: TimeInterval = liveMatches.isEmpty ? 180 : 45
        if !force, let updatedAt, Date().timeIntervalSince(updatedAt) < minInterval { return }

        let task = Task { await performRefresh(favorites: favorites, force: force) }
        refreshing = task
        isRefreshing = true
        await task.value
        isRefreshing = false
        refreshing = nil
    }

    private func performRefresh(favorites: [FavoriteTeam], force: Bool) async {
        let footballFavs = favorites.filter { $0.sport == .football }
        let cricketFavs = favorites.filter { $0.sport == .cricket }
        let cricketKey = LocalCredentials.get(Self.cricketAPIKeyName)

        var collected: [LiveSportsMatch] = []
        var fetchError: String?

        if !footballFavs.isEmpty {
            do {
                let football = try await Self.fetchESPNFootball(favorites: footballFavs)
                collected.append(contentsOf: football)
            } catch {
                fetchError = "Couldn't reach ESPN football scores."
            }
        }

        if !cricketFavs.isEmpty, let cricketKey {
            // Respect CricketData.org's 100 req/day free tier: throttle to 5 min unless forced.
            let shouldFetchCricket = force || lastCricketFetch == nil || Date().timeIntervalSince(lastCricketFetch!) >= 300
            if shouldFetchCricket {
                do {
                    let cricket = try await Self.fetchCricketData(apiKey: cricketKey, favorites: cricketFavs)
                    lastCricketFetch = Date()
                    collected.append(contentsOf: cricket)
                } catch {
                    if fetchError == nil { fetchError = "Couldn't reach CricketData.org." }
                }
            } else {
                // Keep previously fetched cricket matches between throttled refreshes.
                collected.append(contentsOf: matches.filter { $0.sport == .cricket })
            }
        }

        // Deduplicate by match ID and sort: live first, then upcoming by start time, then recently finished.
        var byID: [String: LiveSportsMatch] = [:]
        for match in collected { byID[match.id] = match }
        let sorted = byID.values.sorted { lhs, rhs in
            func rank(_ s: LiveSportsMatch.MatchState) -> Int {
                switch s { case .live: 0; case .upcoming: 1; case .finished: 2 }
            }
            if rank(lhs.state) != rank(rhs.state) { return rank(lhs.state) < rank(rhs.state) }
            return (lhs.startDate ?? .distantFuture) < (rhs.startDate ?? .distantFuture)
        }

        matches = sorted
        updatedAt = Date()
        error = sorted.isEmpty ? fetchError : nil
        if let data = try? JSONEncoder().encode(Cache(matches: sorted, updatedAt: Date())) {
            try? data.write(to: cacheFile, options: .atomic)
        }
    }

    // MARK: - ESPN Public Soccer Scoreboard

    private static func fetchESPNFootball(favorites: [FavoriteTeam]) async throws -> [LiveSportsMatch] {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd"

        let today = Date()
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today) ?? today
        let dates = [formatter.string(from: today), formatter.string(from: tomorrow)]

        return try await withThrowingTaskGroup(of: [LiveSportsMatch].self) { group in
            for dateParam in dates {
                group.addTask {
                    let url = URL(string: "https://site.api.espn.com/apis/site/v2/sports/soccer/all/scoreboard?dates=\(dateParam)")!
                    var req = URLRequest(url: url, timeoutInterval: 12)
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    let (data, response) = try await URLSession.shared.data(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw URLError(.badServerResponse)
                    }
                    return Self.parseESPNFootball(data: data, favorites: favorites)
                }
            }
            var all: [LiveSportsMatch] = []
            for try await chunk in group { all.append(contentsOf: chunk) }
            return all
        }
    }

    private nonisolated static func parseESPNFootball(data: Data, favorites: [FavoriteTeam]) -> [LiveSportsMatch] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { return [] }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()
        let espnShortDate = DateFormatter()
        espnShortDate.locale = Locale(identifier: "en_US_POSIX")
        espnShortDate.dateFormat = "yyyy-MM-dd'T'HH:mmX"
        let timeFmt = DateFormatter()
        timeFmt.dateStyle = .none
        timeFmt.timeStyle = .short

        var results: [LiveSportsMatch] = []
        let now = Date()

        for event in events {
            guard let id = event["id"] as? String,
                  let competitions = event["competitions"] as? [[String: Any]],
                  let comp = competitions.first,
                  let competitors = comp["competitors"] as? [[String: Any]],
                  competitors.count >= 2 else { continue }

            let home = competitors.first { ($0["homeAway"] as? String) == "home" } ?? competitors[0]
            let away = competitors.first { ($0["homeAway"] as? String) == "away" } ?? competitors[1]

            let homeTeamDict = home["team"] as? [String: Any] ?? [:]
            let awayTeamDict = away["team"] as? [String: Any] ?? [:]
            let homeName = (homeTeamDict["displayName"] as? String) ?? (homeTeamDict["name"] as? String) ?? "Home"
            let awayName = (awayTeamDict["displayName"] as? String) ?? (awayTeamDict["name"] as? String) ?? "Away"

            let matched = favorites.filter { $0.matches(teamName: homeName) || $0.matches(teamName: awayName) }
            guard !matched.isEmpty else { continue }

            let status = (comp["status"] as? [String: Any]) ?? (event["status"] as? [String: Any]) ?? [:]
            let statusType = status["type"] as? [String: Any] ?? [:]
            let rawState = (statusType["state"] as? String ?? "pre").lowercased()
            let state: LiveSportsMatch.MatchState = rawState == "in" ? .live : (rawState == "post" ? .finished : .upcoming)

            let dateStr = (event["date"] as? String) ?? ""
            let startDate = iso.date(from: dateStr) ?? isoFallback.date(from: dateStr) ?? espnShortDate.date(from: dateStr)
            // Keep finished matches only if they ended recently (within 6 hours).
            if state == .finished, let startDate, now.timeIntervalSince(startDate) > 6 * 3600 { continue }

            let shortDetail = (statusType["shortDetail"] as? String) ?? ""
            let displayClock = (status["displayClock"] as? String) ?? ""
            let statusText: String
            switch state {
            case .live:
                statusText = shortDetail.isEmpty ? (displayClock.isEmpty ? "LIVE" : displayClock) : shortDetail
            case .upcoming:
                if let startDate {
                    let prefix = Calendar.current.isDateInToday(startDate) ? "Today" : "Tomorrow"
                    statusText = "\(prefix) · \(timeFmt.string(from: startDate))"
                } else {
                    statusText = shortDetail.isEmpty ? "Upcoming" : shortDetail
                }
            case .finished:
                statusText = shortDetail.isEmpty ? "FT" : shortDetail
            }

            let league = (event["league"] as? [String: Any]) ?? [:]
            let seasonSlug = (event["season"] as? [String: Any])?["slug"] as? String ?? ""
            let competitionSlug = (league["slug"] as? String) ?? (comp["league"] as? [String: Any])?["slug"] as? String ?? seasonSlug
            let competitionName = (league["name"] as? String)
                ?? (league["abbreviation"] as? String)
                ?? Self.displayCompetitionName(fromSlug: competitionSlug)
                ?? "Football"

            let homeShort = (homeTeamDict["abbreviation"] as? String) ?? String(homeName.prefix(3)).uppercased()
            let awayShort = (awayTeamDict["abbreviation"] as? String) ?? String(awayName.prefix(3)).uppercased()
            let homeLogo = (homeTeamDict["logo"] as? String).flatMap(URL.init(string:))
            let awayLogo = (awayTeamDict["logo"] as? String).flatMap(URL.init(string:))

            results.append(LiveSportsMatch(
                id: "espn-\(id)",
                sport: .football,
                competition: competitionName,
                competitionSlug: competitionSlug,
                homeTeam: homeName,
                homeShort: homeShort,
                homeScore: state == .upcoming ? nil : (home["score"] as? String),
                homeLogo: homeLogo,
                awayTeam: awayName,
                awayShort: awayShort,
                awayScore: state == .upcoming ? nil : (away["score"] as? String),
                awayLogo: awayLogo,
                state: state,
                statusText: statusText,
                startDate: startDate,
                matchedTeamIDs: matched.map(\.id)
            ))
        }
        return results
    }

    private nonisolated static func displayCompetitionName(fromSlug slug: String) -> String? {
        let lower = slug.lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("premier-league") { return "Premier League" }
        if lower.contains("laliga") || lower.contains("la-liga") { return "La Liga" }
        if lower.contains("champions-league") { return "UEFA Champions League" }
        if lower.contains("europa-league") { return "UEFA Europa League" }
        if lower.contains("conference-league") { return "UEFA Conference League" }
        if lower.contains("bundesliga") { return "Bundesliga" }
        if lower.contains("serie-a") { return "Serie A" }
        if lower.contains("ligue-1") { return "Ligue 1" }
        if lower.contains("fa-cup") { return "FA Cup" }
        if lower.contains("carabao") { return "Carabao Cup" }
        if lower.contains("indian-super-league") { return "ISL" }
        if lower.contains("friendly") || lower.contains("friendlies") { return "International Friendly" }
        // Strip leading season year prefix like "2026-27-" or "2026-"
        let stripped = slug.replacingOccurrences(of: #"^\d{4}(-\d{2,4})?-"#, with: "", options: .regularExpression)
        let cleaned = stripped.replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned.capitalized
    }

    // MARK: - CricketData.org (Optional API Key)

    private static func fetchCricketData(apiKey: String, favorites: [FavoriteTeam]) async throws -> [LiveSportsMatch] {
        guard var components = URLComponents(string: "https://api.cricapi.com/v1/currentMatches") else { return [] }
        components.queryItems = [
            URLQueryItem(name: "apikey", value: apiKey),
            URLQueryItem(name: "offset", value: "0"),
        ]
        guard let url = components.url else { return [] }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12))
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return Self.parseCricketData(data: data, favorites: favorites)
    }

    private nonisolated static func parseCricketData(data: Data, favorites: [FavoriteTeam]) -> [LiveSportsMatch] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return [] }

        let iso = ISO8601DateFormatter()
        var results: [LiveSportsMatch] = []

        for item in list {
            guard let id = item["id"] as? String,
                  let teams = item["teams"] as? [String], teams.count >= 2 else { continue }
            let homeName = teams[0]
            let awayName = teams[1]
            let matched = favorites.filter { $0.matches(teamName: homeName) || $0.matches(teamName: awayName) }
            guard !matched.isEmpty else { continue }

            let matchStarted = item["matchStarted"] as? Bool ?? false
            let matchEnded = item["matchEnded"] as? Bool ?? false
            let state: LiveSportsMatch.MatchState = matchStarted && !matchEnded ? .live : (matchEnded ? .finished : .upcoming)
            let statusText = (item["status"] as? String) ?? (state == .live ? "LIVE" : "Upcoming")
            let competition = (item["name"] as? String) ?? (item["matchType"] as? String)?.uppercased() ?? "Cricket"
            let dateTimeGMT = (item["dateTimeGMT"] as? String).flatMap { iso.date(from: $0 + "Z") ?? iso.date(from: $0) }

            let teamInfo = item["teamInfo"] as? [[String: Any]] ?? []
            let homeInfo = teamInfo.first { ($0["name"] as? String)?.lowercased() == homeName.lowercased() }
            let awayInfo = teamInfo.first { ($0["name"] as? String)?.lowercased() == awayName.lowercased() }
            let homeShort = (homeInfo?["shortname"] as? String) ?? String(homeName.prefix(3)).uppercased()
            let awayShort = (awayInfo?["shortname"] as? String) ?? String(awayName.prefix(3)).uppercased()
            let homeLogo = (homeInfo?["img"] as? String).flatMap(URL.init(string:))
            let awayLogo = (awayInfo?["img"] as? String).flatMap(URL.init(string:))

            let scores = item["score"] as? [[String: Any]] ?? []
            func formatScore(for team: String) -> String? {
                let matching = scores.filter { (($0["inning"] as? String) ?? "").lowercased().contains(team.lowercased()) }
                guard let latest = matching.last, let runs = latest["r"] as? Int else { return nil }
                let wickets = latest["w"] as? Int ?? 0
                if let overs = latest["o"] as? Double {
                    return "\(runs)/\(wickets) (\(overs))"
                }
                return "\(runs)/\(wickets)"
            }

            results.append(LiveSportsMatch(
                id: "cric-\(id)",
                sport: .cricket,
                competition: competition,
                competitionSlug: (item["matchType"] as? String) ?? "cricket",
                homeTeam: homeName,
                homeShort: homeShort,
                homeScore: formatScore(for: homeName),
                homeLogo: homeLogo,
                awayTeam: awayName,
                awayShort: awayShort,
                awayScore: formatScore(for: awayName),
                awayLogo: awayLogo,
                state: state,
                statusText: statusText,
                startDate: dateTimeGMT,
                matchedTeamIDs: matched.map(\.id)
            ))
        }
        return results
    }
}

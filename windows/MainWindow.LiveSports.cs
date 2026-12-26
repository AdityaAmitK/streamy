using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace Streamy
{
    // Live Sports on Home, mirroring LiveSportsStore in LiveSports.swift and the web LiveSportsTray: football matches
    // for the person's favorite teams from ESPN's public scoreboard (today and tomorrow). Only runs for a signed-in
    // account with live sports turned on and at least one favorite team; otherwise nothing is fetched or shown.
    public partial class MainWindow
    {
        private enum MatchState { Live = 0, Upcoming = 1, Finished = 2 }

        private sealed class LiveSportsMatch
        {
            public string Id { get; set; }
            public string Competition { get; set; }
            public string CompetitionSlug { get; set; }
            public string HomeTeam { get; set; }
            public string HomeShort { get; set; }
            public string HomeScore { get; set; }
            public string AwayTeam { get; set; }
            public string AwayShort { get; set; }
            public string AwayScore { get; set; }
            public MatchState State { get; set; }
            public string StatusText { get; set; }
            public DateTimeOffset? StartDate { get; set; }
            public string ServiceId { get; set; }
            public string WatchUrl { get; set; }
            public bool IsLive => State == MatchState.Live;
        }

        private sealed class LiveSportsFavorite
        {
            public LiveSportsFavorite(string id, string name, string[] aliases)
            {
                Id = id;
                Name = name;
                Aliases = aliases ?? new string[0];
            }

            public string Id { get; }
            public string Name { get; }
            public string[] Aliases { get; }
        }

        // FavoriteTeam aliases in LiveSports.swift, keyed by the same catalog ids.
        private static readonly Dictionary<string, string[]> FavoriteTeamAliases = new Dictionary<string, string[]>(StringComparer.Ordinal)
        {
            { "arsenal", new[] { "Arsenal FC" } },
            { "chelsea", new[] { "Chelsea FC" } },
            { "liverpool", new[] { "Liverpool FC" } },
            { "man-city", new[] { "Man City", "Manchester City FC" } },
            { "man-utd", new[] { "Man United", "Man Utd", "Manchester Utd" } },
            { "tottenham", new[] { "Tottenham", "Spurs" } },
            { "newcastle", new[] { "Newcastle" } },
            { "real-madrid", new[] { "Real Madrid CF" } },
            { "barcelona", new[] { "FC Barcelona", "Barca" } },
            { "atletico", new[] { "Atletico Madrid", "Atletico de Madrid" } },
            { "bayern", new[] { "FC Bayern Munich", "Bayern München", "FC Bayern München" } },
            { "dortmund", new[] { "Dortmund" } },
            { "leverkusen", new[] { "Leverkusen" } },
            { "psg", new[] { "PSG", "Paris SG" } },
            { "inter-milan", new[] { "Internazionale", "FC Internazionale Milano", "Inter" } },
            { "ac-milan", new[] { "Milan" } },
            { "napoli", new[] { "SSC Napoli" } },
            { "inter-miami", new[] { "Inter Miami CF" } },
            { "al-nassr", new[] { "Al-Nassr" } },
            { "mohun-bagan", new[] { "Mohun Bagan", "Mohun Bagan Super Giant" } },
            { "mumbai-city", new[] { "Mumbai City FC" } },
            { "bengaluru-fc", new[] { "Bengaluru" } },
        };

        // LiveSportsMatch.sportsURL(for:) in LiveSports.swift.
        private static readonly Dictionary<string, string> SportsWatchUrls = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            { "jiohotstar", "https://www.hotstar.com/in/sports" },
            { "sonyliv", "https://www.sonyliv.com/custompage/sports-2245" },
            { "fancode", "https://www.fancode.com" },
            { "zee5", "https://www.zee5.com/sports" },
        };

        private const string EspnScoreboardUrl = "https://site.api.espn.com/apis/site/v2/sports/soccer/all/scoreboard?dates=";
        private static readonly Regex SeasonPrefix = new Regex(@"^\d{4}(-\d{2,4})?-", RegexOptions.Compiled);
        private static readonly HttpClient LiveSportsHttp = CreateLiveSportsHttp();

        private List<LiveSportsMatch> _liveMatches = new List<LiveSportsMatch>();
        private bool _liveSportsLoading;
        private DateTime? _liveSportsFetchedAt;
        // The favorite teams the current (or in-flight) fetch was made for; a change triggers a new fetch.
        private string _liveSportsKey;
        // Bumped on every fetch and every reset, so a stale response never lands after sign-out or a newer fetch.
        private int _liveSportsGeneration;
        private DispatcherTimer _liveSportsTimer;
        private Border _liveSportsHost;

        private static HttpClient CreateLiveSportsHttp()
        {
            var client = new HttpClient { Timeout = TimeSpan.FromSeconds(12) };
            client.DefaultRequestHeaders.UserAgent.TryParseAdd("Mozilla/5.0");
            return client;
        }

        private bool LiveSportsEligible =>
            _backend.IsSignedIn && _homeShowsLiveSports == true && _favoriteSportsTeams != null && _favoriteSportsTeams.Count > 0;

        private TimeSpan LiveSportsInterval => _liveMatches.Any(m => m.IsLive) ? TimeSpan.FromSeconds(60) : TimeSpan.FromMinutes(5);

        private string CurrentLiveSportsKey() => string.Join(",", (_favoriteSportsTeams ?? new List<string>()).OrderBy(id => id, StringComparer.Ordinal));

        // ============================================================
        // State
        // ============================================================

        /// Re-evaluates the gate after sign-in/out, settings sync, onboarding or the Settings toggle. Fetches when
        /// forced, when the favorite teams changed, or when the last result is older than the polling interval.
        private void UpdateLiveSports(bool force = false)
        {
            if (!LiveSportsEligible)
            {
                ClearLiveSports();
                return;
            }
            var needsFetch = force
                || !string.Equals(_liveSportsKey, CurrentLiveSportsKey(), StringComparison.Ordinal)
                || (!_liveSportsLoading && (_liveSportsFetchedAt == null || DateTime.UtcNow - _liveSportsFetchedAt.Value >= LiveSportsInterval));
            if (needsFetch) _ = RefreshLiveSportsAsync();
            else EnsureLiveSportsTimer();
        }

        private void ClearLiveSports()
        {
            _liveSportsGeneration++;
            _liveMatches = new List<LiveSportsMatch>();
            _liveSportsLoading = false;
            _liveSportsFetchedAt = null;
            _liveSportsKey = null;
            _liveSportsTimer?.Stop();
            RenderLiveSportsTray();
        }

        private async Task RefreshLiveSportsAsync()
        {
            if (!LiveSportsEligible)
            {
                ClearLiveSports();
                return;
            }

            var generation = ++_liveSportsGeneration;
            var favorites = FootballFavorites();
            _liveSportsKey = CurrentLiveSportsKey();
            _liveSportsLoading = true;
            RenderLiveSportsTray();

            List<LiveSportsMatch> result = null;
            if (favorites.Count == 0)
            {
                // Only cricket teams: ESPN's football scoreboard has nothing for them, so don't ask it.
                result = new List<LiveSportsMatch>();
            }
            else
            {
                try { result = await FetchEspnFootballAsync(favorites); }
                catch { result = null; }
            }

            if (generation != _liveSportsGeneration) return;
            _liveSportsLoading = false;
            _liveSportsFetchedAt = DateTime.UtcNow;
            // A failed refresh keeps the last scores rather than blanking the tray.
            if (result != null) _liveMatches = result;
            EnsureLiveSportsTimer();
            RenderLiveSportsTray();
        }

        /// 60 seconds while a match is live, five minutes otherwise; ticks only refresh while Home is on screen
        /// (returning to Home refreshes a stale tray straight away).
        private void EnsureLiveSportsTimer()
        {
            if (!LiveSportsEligible)
            {
                _liveSportsTimer?.Stop();
                return;
            }
            if (_liveSportsTimer == null)
            {
                _liveSportsTimer = new DispatcherTimer(DispatcherPriority.Background);
                _liveSportsTimer.Tick += (s, e) =>
                {
                    if (!LiveSportsEligible)
                    {
                        ClearLiveSports();
                        return;
                    }
                    if (!_liveSportsLoading && _activeSection == "home" && WindowState != WindowState.Minimized) _ = RefreshLiveSportsAsync();
                };
            }
            var interval = LiveSportsInterval;
            if (_liveSportsTimer.Interval != interval) _liveSportsTimer.Interval = interval;
            if (!_liveSportsTimer.IsEnabled) _liveSportsTimer.Start();
        }

        // ============================================================
        // Favorite teams and matching (FavoriteTeam.matches in LiveSports.swift)
        // ============================================================

        private List<LiveSportsFavorite> FootballFavorites()
        {
            var result = new List<LiveSportsFavorite>();
            foreach (var id in _favoriteSportsTeams ?? new List<string>())
            {
                var team = SportsTeamCatalog.FirstOrDefault(t => t.Id == id);
                if (team != null)
                {
                    if (team.Sport == SportFootball)
                        result.Add(new LiveSportsFavorite(team.Id, team.Name, FavoriteTeamAliases.TryGetValue(team.Id, out var aliases) ? aliases : null));
                    continue;
                }
                // Custom teams are stored as "custom:<sport>:<name>".
                if (id != null && id.StartsWith("custom:", StringComparison.Ordinal))
                {
                    var parts = id.Split(new[] { ':' }, 3);
                    if (parts.Length == 3 && parts[1] == SportFootball && parts[2].Trim().Length > 0)
                        result.Add(new LiveSportsFavorite(id, parts[2], new[] { parts[2] }));
                }
            }
            return result;
        }

        private static string NormalizeTeamName(string value)
        {
            var lowered = (value ?? string.Empty).ToLowerInvariant()
                .Replace("&", "and")
                .Replace("fc ", string.Empty)
                .Replace(" fc", string.Empty)
                .Replace("cf ", string.Empty)
                .Replace(" cf", string.Empty)
                .Replace("afc ", string.Empty)
                .Replace(" afc", string.Empty);
            var sb = new StringBuilder(lowered.Length);
            foreach (var ch in lowered)
                if (char.IsLetterOrDigit(ch) || ch == ' ') sb.Append(ch);
            return sb.ToString().Trim();
        }

        private static bool FavoriteMatches(LiveSportsFavorite favorite, string teamName)
        {
            var candidate = NormalizeTeamName(teamName);
            if (candidate.Length == 0) return false;
            foreach (var raw in new[] { favorite.Name }.Concat(favorite.Aliases))
            {
                var term = NormalizeTeamName(raw);
                if (term.Length == 0) continue;
                if (candidate == term) return true;
                if (term.Length >= 5 && (candidate.Contains(term) || term.Contains(candidate))) return true;
            }
            return false;
        }

        // ============================================================
        // ESPN public soccer scoreboard
        // ============================================================

        private static async Task<List<LiveSportsMatch>> FetchEspnFootballAsync(List<LiveSportsFavorite> favorites)
        {
            var today = DateTime.Now;
            var dates = new[] { today, today.AddDays(1) }.Select(d => d.ToString("yyyyMMdd", CultureInfo.InvariantCulture)).ToList();
            var tasks = dates.Select(d => FetchEspnDayAsync(d, favorites)).ToList();
            try { await Task.WhenAll(tasks).ConfigureAwait(false); }
            catch { /* inspected per day below */ }

            var ok = tasks.Where(t => t.Status == TaskStatus.RanToCompletion).ToList();
            if (ok.Count == 0) throw new HttpRequestException("ESPN scoreboard unavailable");

            // Deduplicate by match id, then live first, upcoming by kickoff, then recently finished.
            var byId = new Dictionary<string, LiveSportsMatch>(StringComparer.Ordinal);
            foreach (var match in ok.SelectMany(t => t.Result)) byId[match.Id] = match;
            return byId.Values
                .OrderBy(m => (int)m.State)
                .ThenBy(m => m.StartDate ?? DateTimeOffset.MaxValue)
                .ToList();
        }

        private static async Task<List<LiveSportsMatch>> FetchEspnDayAsync(string date, List<LiveSportsFavorite> favorites)
        {
            using (var response = await LiveSportsHttp.GetAsync(EspnScoreboardUrl + date).ConfigureAwait(false))
            {
                response.EnsureSuccessStatusCode();
                var json = await response.Content.ReadAsStringAsync().ConfigureAwait(false);
                return ParseEspnFootball(json, favorites);
            }
        }

        private static List<LiveSportsMatch> ParseEspnFootball(string json, List<LiveSportsFavorite> favorites)
        {
            var results = new List<LiveSportsMatch>();
            using var doc = JsonDocument.Parse(json);
            var events = Child(doc.RootElement, "events");
            if (events.ValueKind != JsonValueKind.Array) return results;
            var now = DateTimeOffset.UtcNow;

            foreach (var ev in events.EnumerateArray())
            {
                var id = Str(ev, "id");
                var competitions = Child(ev, "competitions");
                if (id == null || competitions.ValueKind != JsonValueKind.Array || competitions.GetArrayLength() == 0) continue;
                var comp = competitions[0];
                var competitors = Child(comp, "competitors");
                if (competitors.ValueKind != JsonValueKind.Array || competitors.GetArrayLength() < 2) continue;

                var list = competitors.EnumerateArray().ToList();
                var home = list.FirstOrDefault(c => Str(c, "homeAway") == "home");
                if (home.ValueKind != JsonValueKind.Object) home = list[0];
                var away = list.FirstOrDefault(c => Str(c, "homeAway") == "away");
                if (away.ValueKind != JsonValueKind.Object) away = list[1];

                var homeTeam = Child(home, "team");
                var awayTeam = Child(away, "team");
                var homeName = Str(homeTeam, "displayName") ?? Str(homeTeam, "name") ?? "Home";
                var awayName = Str(awayTeam, "displayName") ?? Str(awayTeam, "name") ?? "Away";

                if (!favorites.Any(f => FavoriteMatches(f, homeName) || FavoriteMatches(f, awayName))) continue;

                var status = Child(comp, "status");
                if (status.ValueKind != JsonValueKind.Object) status = Child(ev, "status");
                var statusType = Child(status, "type");
                var rawState = (Str(statusType, "state") ?? "pre").ToLowerInvariant();
                var state = rawState == "in" ? MatchState.Live : (rawState == "post" ? MatchState.Finished : MatchState.Upcoming);

                var startDate = ParseEspnDate(Str(ev, "date"));
                // Keep finished matches only when they ended recently (kicked off within the last 6 hours).
                if (state == MatchState.Finished && startDate.HasValue && now - startDate.Value > TimeSpan.FromHours(6)) continue;

                var shortDetail = Str(statusType, "shortDetail") ?? string.Empty;
                var displayClock = Str(status, "displayClock") ?? string.Empty;
                string statusText;
                switch (state)
                {
                    case MatchState.Live:
                        statusText = shortDetail.Length > 0 ? shortDetail : (displayClock.Length > 0 ? displayClock : "LIVE");
                        break;
                    case MatchState.Upcoming:
                        statusText = startDate.HasValue ? KickoffText(startDate.Value) : (shortDetail.Length > 0 ? shortDetail : "Upcoming");
                        break;
                    default:
                        statusText = shortDetail.Length > 0 ? shortDetail : "FT";
                        break;
                }

                var league = Child(ev, "league");
                var competitionSlug = Str(league, "slug") ?? Str(Child(comp, "league"), "slug") ?? Str(Child(ev, "season"), "slug") ?? string.Empty;
                var competitionName = Str(league, "name") ?? Str(league, "abbreviation") ?? DisplayCompetitionName(competitionSlug) ?? "Football";
                var serviceId = SuggestedSportsService(competitionSlug, competitionName);

                results.Add(new LiveSportsMatch
                {
                    Id = "espn-" + id,
                    Competition = competitionName,
                    CompetitionSlug = competitionSlug,
                    HomeTeam = homeName,
                    HomeShort = Str(homeTeam, "abbreviation") ?? ShortCode(homeName),
                    HomeScore = state == MatchState.Upcoming ? null : Str(home, "score"),
                    AwayTeam = awayName,
                    AwayShort = Str(awayTeam, "abbreviation") ?? ShortCode(awayName),
                    AwayScore = state == MatchState.Upcoming ? null : Str(away, "score"),
                    State = state,
                    StatusText = statusText,
                    StartDate = startDate,
                    ServiceId = serviceId,
                    WatchUrl = SportsWatchUrls.TryGetValue(serviceId, out var url) ? url : SportsWatchUrls["jiohotstar"],
                });
            }
            return results;
        }

        private static JsonElement Child(JsonElement element, string name)
        {
            return element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var value) ? value : default(JsonElement);
        }

        private static string Str(JsonElement element, string name)
        {
            var value = Child(element, name);
            if (value.ValueKind == JsonValueKind.String) return value.GetString();
            if (value.ValueKind == JsonValueKind.Number) return value.GetRawText();
            return null;
        }

        private static string ShortCode(string name)
        {
            var trimmed = (name ?? string.Empty).Trim();
            return (trimmed.Length > 3 ? trimmed.Substring(0, 3) : trimmed).ToUpperInvariant();
        }

        private static DateTimeOffset? ParseEspnDate(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            string[] formats = { "yyyy-MM-dd'T'HH:mmK", "yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK" };
            if (DateTimeOffset.TryParseExact(raw, formats, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var exact)) return exact;
            if (DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var loose)) return loose;
            return null;
        }

        private static string KickoffText(DateTimeOffset start)
        {
            var local = start.ToLocalTime();
            var day = local.Date == DateTime.Today ? "Today"
                : local.Date == DateTime.Today.AddDays(1) ? "Tomorrow"
                : local.ToString("ddd", CultureInfo.CurrentCulture);
            return day + " · " + local.ToString("t", CultureInfo.CurrentCulture);
        }

        private static string DisplayCompetitionName(string slug)
        {
            var lower = (slug ?? string.Empty).ToLowerInvariant();
            if (lower.Length == 0) return null;
            if (lower.Contains("premier-league")) return "Premier League";
            if (lower.Contains("laliga") || lower.Contains("la-liga")) return "La Liga";
            if (lower.Contains("champions-league")) return "UEFA Champions League";
            if (lower.Contains("europa-league")) return "UEFA Europa League";
            if (lower.Contains("conference-league")) return "UEFA Conference League";
            if (lower.Contains("bundesliga")) return "Bundesliga";
            if (lower.Contains("serie-a")) return "Serie A";
            if (lower.Contains("ligue-1")) return "Ligue 1";
            if (lower.Contains("fa-cup")) return "FA Cup";
            if (lower.Contains("carabao")) return "Carabao Cup";
            if (lower.Contains("indian-super-league")) return "ISL";
            if (lower.Contains("friendly") || lower.Contains("friendlies")) return "International Friendly";
            var cleaned = SeasonPrefix.Replace(slug, string.Empty).Replace("-", " ").Trim();
            return cleaned.Length == 0 ? null : CultureInfo.InvariantCulture.TextInfo.ToTitleCase(cleaned.ToLowerInvariant());
        }

        /// LiveSportsMatch.suggestedService in LiveSports.swift: the Indian OTT service with the competition's rights.
        private static string SuggestedSportsService(string competitionSlug, string competition)
        {
            var slug = (competitionSlug ?? string.Empty).ToLowerInvariant();
            var comp = (competition ?? string.Empty).ToLowerInvariant();

            if (slug.Contains("premier-league") || slug.StartsWith("eng.1", StringComparison.Ordinal) || comp.Contains("premier league")) return "jiohotstar";
            if (slug.Contains("uefa") || slug.Contains("champions-league") || slug.Contains("europa-league") || slug.Contains("conference-league")
                || comp.Contains("champions league") || comp.Contains("europa league") || comp.Contains("conference league")) return "sonyliv";
            if (slug.Contains("bundesliga") || slug.StartsWith("ger.", StringComparison.Ordinal) || comp.Contains("bundesliga")) return "sonyliv";
            if (slug.Contains("fa-cup") || slug.StartsWith("eng.fa", StringComparison.Ordinal) || comp.Contains("fa cup")) return "sonyliv";
            if (slug.Contains("laliga") || slug.Contains("la-liga") || slug.Contains("copa-del-rey") || slug.StartsWith("esp.", StringComparison.Ordinal)
                || comp.Contains("la liga") || comp.Contains("laliga") || comp.Contains("copa del rey")) return "fancode";
            if (slug.Contains("carabao") || slug.Contains("efl") || slug.StartsWith("eng.league_cup", StringComparison.Ordinal) || slug.StartsWith("eng.2", StringComparison.Ordinal)
                || comp.Contains("carabao") || comp.Contains("efl")) return "fancode";
            if (slug.Contains("indian-super-league") || slug.StartsWith("ind.", StringComparison.Ordinal) || comp.Contains("indian super league") || comp.Contains("isl")) return "jiohotstar";
            if (slug.Contains("serie-a") || slug.StartsWith("ita.", StringComparison.Ordinal) || comp.Contains("serie a")) return "fancode";
            if (slug.Contains("ligue-1") || slug.StartsWith("fra.", StringComparison.Ordinal) || comp.Contains("ligue 1")) return "fancode";
            if (slug.Contains("nations-league") || slug.Contains("euro") || slug.Contains("friendly") || slug.Contains("friendlies")
                || comp.Contains("nations league") || comp.Contains("friendly")) return "sonyliv";
            if (slug.Contains("saudi") || comp.Contains("saudi")) return "sonyliv";
            if (slug.Contains("mls") || comp.Contains("mls")) return "fancode";
            return "jiohotstar";
        }

        // ============================================================
        // Home tray
        // ============================================================

        /// Adds the tray's slot to Home and refreshes it if due. The slot stays empty unless the gate passes and
        /// there is something to show, so Home looks exactly as before for everyone else.
        private void AddLiveSportsTray()
        {
            _liveSportsHost = new Border();
            LibraryContent.Children.Add(_liveSportsHost);
            RenderLiveSportsTray();
            UpdateLiveSports();
        }

        /// Rebuilds only the tray, so a score refresh doesn't reload the shelves around it.
        private void RenderLiveSportsTray()
        {
            if (_liveSportsHost == null || _activeSection != "home") return;
            _liveSportsHost.Child = BuildLiveSportsTray();
        }

        private FrameworkElement BuildLiveSportsTray()
        {
            if (!LiveSportsEligible) return null;
            var firstLoad = _liveSportsLoading && _liveSportsFetchedAt == null;
            if (_liveMatches.Count == 0 && !firstLoad) return null;

            var cards = _liveMatches.Count > 0
                ? _liveMatches.Select(m => (FrameworkElement)MakeMatchCard(m)).ToList()
                : Enumerable.Range(0, 3).Select(_ => (FrameworkElement)MakeMatchSkeleton()).ToList();
            var shelf = MakeShelf("Live Sports", cards);

            // MakeShelf's header: arrows docked right, then the title row. Add the live count and Refresh to it.
            if (shelf is StackPanel root && root.Children.Count > 0 && root.Children[0] is DockPanel header && header.Children.Count >= 2
                && header.Children[0] is StackPanel arrows && header.Children[1] is StackPanel titleRow)
            {
                var liveCount = _liveMatches.Count(m => m.IsLive);
                if (liveCount > 0) titleRow.Children.Add(MakeLiveCountPill(liveCount));

                var refresh = new Button
                {
                    Style = (Style)FindResource("GhostButton"),
                    IsEnabled = !_liveSportsLoading,
                    Margin = new Thickness(0, 0, 8, 0),
                    MinHeight = 32,
                    ToolTip = "Refresh scores",
                };
                var refreshContent = new StackPanel { Orientation = Orientation.Horizontal };
                refreshContent.Children.Add(Glyph("", 12, Res("TextSecondary")));
                refreshContent.Children.Add(new TextBlock { Text = _liveSportsLoading ? "Refreshing…" : "Refresh", FontSize = 12.5, Margin = new Thickness(7, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
                refresh.Content = refreshContent;
                AutomationProperties.SetName(refresh, "Refresh scores");
                refresh.Click += (s, e) => _ = RefreshLiveSportsAsync();
                // The arrows hide when nothing scrolls, so Refresh sits beside them rather than inside them.
                header.Children.Remove(arrows);
                var trailing = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                trailing.Children.Add(refresh);
                trailing.Children.Add(arrows);
                DockPanel.SetDock(trailing, Dock.Right);
                header.Children.Insert(0, trailing);
            }
            AutomationProperties.SetName(shelf, "Live Sports");
            return shelf;
        }

        private FrameworkElement MakeLiveCountPill(int count)
        {
            var content = new StackPanel { Orientation = Orientation.Horizontal };
            content.Children.Add(MakeLiveDot(Res("DangerBrush")));
            content.Children.Add(new TextBlock { Text = count + " live", FontSize = 11.5, FontWeight = FontWeights.SemiBold, Foreground = Res("DangerBrush"), Margin = new Thickness(5, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            var pill = new Border
            {
                Background = Res("DangerSoft"),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(8, 2, 9, 3),
                Margin = new Thickness(10, 1, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = content,
            };
            AutomationProperties.SetName(pill, count + " live now");
            return pill;
        }

        private static FrameworkElement MakeLiveDot(Brush fill)
        {
            var dot = new Ellipse { Width = 6, Height = 6, Fill = fill, VerticalAlignment = VerticalAlignment.Center };
            if (MotionEnabled)
            {
                dot.BeginAnimation(UIElement.OpacityProperty, new DoubleAnimation(1, 0.35, TimeSpan.FromSeconds(0.8))
                {
                    AutoReverse = true,
                    RepeatBehavior = RepeatBehavior.Forever,
                    EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
                });
            }
            return dot;
        }

        private FrameworkElement MakeMatchCard(LiveSportsMatch match)
        {
            var stack = new StackPanel();

            // Top line: LIVE pill or kickoff/status, competition on the right.
            var top = new Grid { Margin = new Thickness(0, 0, 0, 10) };
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            if (match.IsLive)
            {
                var pillContent = new StackPanel { Orientation = Orientation.Horizontal };
                pillContent.Children.Add(MakeLiveDot(Brushes.White));
                pillContent.Children.Add(new TextBlock { Text = "LIVE", FontSize = 10, FontWeight = FontWeights.Bold, Foreground = Brushes.White, Margin = new Thickness(4, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
                var pill = new Border
                {
                    // #DC2626 keeps white 10pt bold text above 4.5:1.
                    Background = new SolidColorBrush(Color.FromRgb(0xDC, 0x26, 0x26)),
                    CornerRadius = new CornerRadius(9),
                    Padding = new Thickness(6, 1, 7, 2),
                    Margin = new Thickness(0, 0, 6, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = pillContent,
                };
                Grid.SetColumn(pill, 0);
                top.Children.Add(pill);
            }
            var statusText = match.IsLive && match.StatusText == "LIVE" ? string.Empty : match.StatusText;
            if (!string.IsNullOrEmpty(statusText))
            {
                var status = new TextBlock
                {
                    Text = statusText,
                    FontSize = 11.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = match.IsLive ? Res("DangerBrush") : Res("TextSecondary"),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 8, 0),
                };
                Grid.SetColumn(status, 1);
                top.Children.Add(status);
            }
            var competition = new TextBlock
            {
                Text = match.Competition,
                FontSize = 11.5,
                Foreground = Res("TextTertiary"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center,
                ToolTip = match.Competition,
            };
            Grid.SetColumn(competition, 2);
            top.Children.Add(competition);
            stack.Children.Add(top);

            stack.Children.Add(MakeTeamRow(match.HomeTeam, match.HomeShort, match.HomeScore, new Thickness(0, 0, 0, 6)));
            stack.Children.Add(MakeTeamRow(match.AwayTeam, match.AwayShort, match.AwayScore, new Thickness(0, 0, 0, 12)));

            // Watch button: opens the rights holder's sports page in Streamy's player.
            var src = Routes.FindSourceById(match.ServiceId);
            var serviceName = src?.Name ?? match.ServiceId;
            var watchContent = new Grid();
            watchContent.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            watchContent.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            watchContent.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var icon = LoadServiceIcon(src);
            if (icon != null)
            {
                var iconHost = new Border
                {
                    Width = 18,
                    Height = 18,
                    CornerRadius = new CornerRadius(4),
                    Margin = new Thickness(0, 0, 8, 0),
                    Background = new ImageBrush(icon) { Stretch = Stretch.UniformToFill },
                    VerticalAlignment = VerticalAlignment.Center,
                };
                RenderOptions.SetBitmapScalingMode(iconHost, BitmapScalingMode.HighQuality);
                watchContent.Children.Add(iconHost);
            }
            var watchLabel = new TextBlock { Text = "Watch on " + serviceName, FontSize = 12.5, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
            Grid.SetColumn(watchLabel, 1);
            watchContent.Children.Add(watchLabel);
            var play = Glyph("", 11, Res("TextSecondary"));
            play.VerticalAlignment = VerticalAlignment.Center;
            play.Margin = new Thickness(8, 0, 0, 0);
            Grid.SetColumn(play, 2);
            watchContent.Children.Add(play);

            var watch = new Button
            {
                Style = (Style)FindResource("SecondaryButton"),
                Content = watchContent,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Padding = new Thickness(10, 0, 12, 0),
                MinHeight = 34,
                ToolTip = "Open " + serviceName + " sports in Streamy",
            };
            AutomationProperties.SetName(watch, "Watch " + match.HomeTeam + " vs " + match.AwayTeam + " on " + serviceName);
            var watchUrl = match.WatchUrl;
            watch.Click += (s, e) => OpenStreamingUrl(watchUrl);
            stack.Children.Add(watch);
            stack.Children.Add(MakePlayOnButton(device => SendPlayOnAsync(match.HomeTeam + " vs " + match.AwayTeam, watchUrl, device)));

            var card = new Border
            {
                Width = 272,
                Margin = new Thickness(0, 0, 12, 0),
                Padding = new Thickness(14, 12, 14, 12),
                CornerRadius = new CornerRadius(14),
                Background = Res("BgCard"),
                BorderBrush = match.IsLive ? new SolidColorBrush(Color.FromArgb(0x80, 0xF8, 0x71, 0x71)) : Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                Child = stack,
            };
            AutomationProperties.SetName(card, match.HomeTeam + " vs " + match.AwayTeam + ", " + (match.IsLive ? "live, " : string.Empty) + match.StatusText + ", " + match.Competition);
            return card;
        }

        private FrameworkElement MakeTeamRow(string name, string shortName, string score, Thickness margin)
        {
            var row = new Grid { Margin = margin };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var code = (shortName ?? string.Empty).Trim();
            if (code.Length > 4) code = code.Substring(0, 4);
            var badge = new Border
            {
                MinWidth = 36,
                Height = 22,
                CornerRadius = new CornerRadius(6),
                Background = Res("BgControl"),
                BorderBrush = Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(5, 0, 5, 0),
                Margin = new Thickness(0, 0, 10, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock { Text = code.ToUpperInvariant(), FontSize = 10, FontWeight = FontWeights.Bold, Foreground = Res("TextSecondary"), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
            };
            row.Children.Add(badge);

            var label = new TextBlock { Text = name, FontSize = 13.5, Foreground = Res("TextPrimary"), TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center, ToolTip = name };
            Grid.SetColumn(label, 1);
            row.Children.Add(label);

            if (!string.IsNullOrEmpty(score))
            {
                var scoreText = new TextBlock { Text = score, FontSize = 15, FontWeight = FontWeights.Bold, Foreground = Res("TextPrimary"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 0, 0) };
                Grid.SetColumn(scoreText, 2);
                row.Children.Add(scoreText);
            }
            return row;
        }

        private FrameworkElement MakeMatchSkeleton()
        {
            var card = new Border
            {
                Width = 272,
                Height = 148,
                Margin = new Thickness(0, 0, 12, 0),
                CornerRadius = new CornerRadius(14),
                Background = Res("BgCard"),
            };
            AutomationProperties.SetName(card, "Loading scores");
            return card;
        }

        // ============================================================
        // Settings
        // ============================================================

        private FrameworkElement MakeLiveSportsSettingsRow()
        {
            var toggle = new CheckBox { Style = (Style)FindResource("ToggleSwitch"), IsChecked = _homeShowsLiveSports == true };
            AutomationProperties.SetName(toggle, "Live sports on Home");
            toggle.Checked += (s, e) => SetHomeShowsLiveSports(true);
            toggle.Unchecked += (s, e) => SetHomeShowsLiveSports(false);

            var teamCount = _favoriteSportsTeams?.Count ?? 0;
            var description = teamCount > 0
                ? "Scores and kickoffs for your " + (teamCount == 1 ? "favorite team" : teamCount + " favorite teams") + " at the top of Home."
                : "Pick favorite teams in onboarding to see their matches at the top of Home.";
            return MakeSettingsRow("", "Live sports on Home", description, toggle);
        }

        private void SetHomeShowsLiveSports(bool on)
        {
            if (_homeShowsLiveSports == on) return;
            _homeShowsLiveSports = on;
            SavePrefs();
            PushSyncedSettings();
            UpdateLiveSports(force: on);
        }
    }
}

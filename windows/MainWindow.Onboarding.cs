using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using System.Windows.Threading;

namespace Streamy
{
    // First-run onboarding (sign-in, then services, region, live sports and favorite teams), mirroring
    // WelcomeFlow.swift / Onboarding.swift. Setup runs once per Streamy account; the accounts that finished it travel
    // with the synced settings, so finishing on one device skips it on the rest. Signed out, "Sign up later" runs setup
    // for this PC only, and the first account signed in afterwards adopts those choices instead of repeating setup.
    public partial class MainWindow
    {
        private const string OnboardingWelcome = "welcome";
        private const string OnboardingLoading = "loading";
        private const string OnboardingSetup = "setup";

        private const int StepServices = 1;
        private const int StepRegion = 2;
        private const int StepLiveSports = 3;
        private const int StepTeams = 4;

        private const string TeamFilterAll = "all";
        private const string SportFootball = "football";
        private const string SportCricket = "cricket";

        // Same order as the Mac and iPhone welcome screens.
        private static readonly string[] ShowcaseServiceIds = { "zee5", "primevideo", "netflix", "youtube", "jiohotstar", "sonyliv", "fancode" };

        private List<string> _visibleServices = new List<string>();
        private List<string> _serviceOrder = new List<string>();
        private List<string> _onboardedAccounts = new List<string>();
        private bool _onboardingCompleted;
        private bool _regionConfigured;
        private string _settingsAccountId;
        // Live sports on Home (synced as "homeShowsLiveSports"); null until chosen here or on another device.
        private bool? _homeShowsLiveSports;
        // Canonical FavoriteTeam ids (synced as "favoriteSportsTeams"); null until chosen here or on another device.
        private List<string> _favoriteSportsTeams;
        // Setup finished while signed out; the next account without setup adopts these choices.
        private bool _localOnboardingPending;

        private string _onboardingStage;
        private bool _onboardingForced;
        private bool _signUpLater;
        private bool _signingIn;
        private string _signInError;
        private int _accountLoads;
        private int _setupStep = 1;
        private HashSet<string> _setupChosen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        private string _setupRegion = "IN";
        private bool? _setupWatchesLiveSports;
        private List<string> _setupTeams = new List<string>();
        private string _setupTeamFilter = TeamFilterAll;
        private string _setupTeamQuery = string.Empty;
        private TextBlock _setupCountText;
        private Button _setupContinueButton;
        private StackPanel _setupProgress;
        private UIElement _onboardingFocus;

        private bool OnboardingActive => OnboardingOverlay.Visibility == Visibility.Visible;

        private string CurrentAccountId
        {
            get
            {
                var id = _backend.IsSignedIn ? _backend.CurrentUser?.Id : null;
                return string.IsNullOrEmpty(id) ? null : id;
            }
        }

        // ============================================================
        // Services and region
        // ============================================================

        private static List<string> SplitIds(string csv)
        {
            return (csv ?? string.Empty).Split(',')
                .Select(x => x.Trim())
                .Where(x => x.Length > 0)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
        }

        private static string NormalizeRegion(string raw)
        {
            var code = (raw ?? string.Empty).Trim().ToUpperInvariant();
            return code.Length == 2 && char.IsLetter(code[0]) && char.IsLetter(code[1]) ? code : null;
        }

        /// The PC's region when it is a real country, so availability matches where the person is.
        private static string SuggestedRegion()
        {
            try { return NormalizeRegion(System.Globalization.RegionInfo.CurrentRegion.TwoLetterISORegionName) ?? "IN"; }
            catch { return "IN"; }
        }

        private static string RegionDisplayName(string code)
        {
            try { return new System.Globalization.RegionInfo(code).EnglishName; }
            catch { return RegionNames.TryGetValue(code ?? string.Empty, out var name) ? name : code; }
        }

        private List<string> RegionChoices(string selected)
        {
            var list = RegionNames.Keys.ToList();
            foreach (var extra in new[] { SuggestedRegion(), _region, selected })
                if (!string.IsNullOrEmpty(extra) && !list.Contains(extra)) list.Add(extra);
            return list;
        }

        /// Every built-in service, in the person's saved order; services missing from the order follow in default order.
        private List<SourceDefinition> OrderedSources()
        {
            var result = new List<SourceDefinition>();
            foreach (var id in _serviceOrder)
            {
                var src = Routes.FindSourceById(id);
                if (src != null && !result.Contains(src)) result.Add(src);
            }
            foreach (var src in Routes.BuiltInSources)
                if (!result.Contains(src)) result.Add(src);
            return result;
        }

        /// The services shown in the sidebar and on Ctrl+1…N. No choice yet means all of them.
        private List<SourceDefinition> VisibleSources()
        {
            var ordered = OrderedSources();
            if (_visibleServices.Count == 0) return ordered;
            var visible = ordered.Where(s => _visibleServices.Contains(s.Id, StringComparer.OrdinalIgnoreCase)).ToList();
            return visible.Count > 0 ? visible : ordered;
        }

        private bool IsOnboardingComplete()
        {
            var account = CurrentAccountId;
            // Without an account, any services or region chosen on this PC count as set up.
            if (account == null) return _onboardingCompleted || _visibleServices.Count > 0 || _serviceOrder.Count > 0 || _regionConfigured;
            return _onboardedAccounts.Contains(account);
        }

        private void SetVisibleServices(IEnumerable<string> knownIds)
        {
            // Services this app doesn't know (added on another device) stay in the list so they survive a round trip.
            var unknown = _visibleServices.Where(id => Routes.FindSourceById(id) == null);
            _visibleServices = knownIds.Concat(unknown).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        }

        private void ToggleVisibleService(string id)
        {
            var current = new HashSet<string>(VisibleSources().Select(s => s.Id), StringComparer.OrdinalIgnoreCase);
            if (current.Contains(id))
            {
                if (current.Count <= 1) return;
                current.Remove(id);
            }
            else
            {
                current.Add(id);
            }
            SetVisibleServices(OrderedSources().Where(s => current.Contains(s.Id)).Select(s => s.Id));
            SavePrefs();
            BuildSourcesSidebar();
            PushSyncedSettings();
        }

        private void SetRegion(string code)
        {
            code = NormalizeRegion(code);
            if (code == null) return;
            var changed = code != _region;
            _region = code;
            _regionConfigured = true;
            SavePrefs();
            PushSyncedSettings();
            if (changed) _ = LoadDiscoverAsync();
        }

        // ============================================================
        // Live sports teams
        // ============================================================

        private sealed class SportsTeam
        {
            public SportsTeam(string id, string name, string shortName, string sport, string league)
            {
                Id = id;
                Name = name;
                ShortName = shortName;
                Sport = sport;
                League = league;
            }

            public string Id { get; }
            public string Name { get; }
            public string ShortName { get; }
            public string Sport { get; }
            public string League { get; }
        }

        // FavoriteTeam.catalog in LiveSports.swift, in the same order and with the same ids, so a selection made here
        // means the same teams on the Mac, iPhone and web.
        private static readonly SportsTeam[] SportsTeamCatalog =
        {
            new SportsTeam("arsenal", "Arsenal", "ARS", SportFootball, "Premier League"),
            new SportsTeam("chelsea", "Chelsea", "CHE", SportFootball, "Premier League"),
            new SportsTeam("liverpool", "Liverpool", "LIV", SportFootball, "Premier League"),
            new SportsTeam("man-city", "Manchester City", "MCI", SportFootball, "Premier League"),
            new SportsTeam("man-utd", "Manchester United", "MUN", SportFootball, "Premier League"),
            new SportsTeam("tottenham", "Tottenham Hotspur", "TOT", SportFootball, "Premier League"),
            new SportsTeam("newcastle", "Newcastle United", "NEW", SportFootball, "Premier League"),
            new SportsTeam("aston-villa", "Aston Villa", "AVL", SportFootball, "Premier League"),
            new SportsTeam("real-madrid", "Real Madrid", "RMA", SportFootball, "La Liga"),
            new SportsTeam("barcelona", "Barcelona", "BAR", SportFootball, "La Liga"),
            new SportsTeam("atletico", "Atlético Madrid", "ATM", SportFootball, "La Liga"),
            new SportsTeam("bayern", "Bayern Munich", "BAY", SportFootball, "Bundesliga"),
            new SportsTeam("dortmund", "Borussia Dortmund", "BVB", SportFootball, "Bundesliga"),
            new SportsTeam("leverkusen", "Bayer Leverkusen", "B04", SportFootball, "Bundesliga"),
            new SportsTeam("psg", "Paris Saint-Germain", "PSG", SportFootball, "Ligue 1"),
            new SportsTeam("inter-milan", "Inter Milan", "INT", SportFootball, "Serie A"),
            new SportsTeam("ac-milan", "AC Milan", "ACM", SportFootball, "Serie A"),
            new SportsTeam("juventus", "Juventus", "JUV", SportFootball, "Serie A"),
            new SportsTeam("napoli", "Napoli", "NAP", SportFootball, "Serie A"),
            new SportsTeam("inter-miami", "Inter Miami", "MIA", SportFootball, "MLS"),
            new SportsTeam("al-nassr", "Al Nassr", "NAS", SportFootball, "Saudi Pro League"),
            new SportsTeam("mohun-bagan", "Mohun Bagan SG", "MBSG", SportFootball, "ISL"),
            new SportsTeam("mumbai-city", "Mumbai City", "MCFC", SportFootball, "ISL"),
            new SportsTeam("bengaluru-fc", "Bengaluru FC", "BFC", SportFootball, "ISL"),
            new SportsTeam("kerala-blasters", "Kerala Blasters", "KBFC", SportFootball, "ISL"),
            new SportsTeam("india-football", "India", "IND", SportFootball, "International"),
            new SportsTeam("argentina-football", "Argentina", "ARG", SportFootball, "International"),
            new SportsTeam("brazil-football", "Brazil", "BRA", SportFootball, "International"),
            new SportsTeam("england-football", "England", "ENG", SportFootball, "International"),
            new SportsTeam("spain-football", "Spain", "ESP", SportFootball, "International"),
            new SportsTeam("france-football", "France", "FRA", SportFootball, "International"),
            new SportsTeam("portugal-football", "Portugal", "POR", SportFootball, "International"),
            new SportsTeam("germany-football", "Germany", "GER", SportFootball, "International"),
            new SportsTeam("india-cricket", "India", "IND", SportCricket, "International"),
            new SportsTeam("australia-cricket", "Australia", "AUS", SportCricket, "International"),
            new SportsTeam("england-cricket", "England", "ENG", SportCricket, "International"),
            new SportsTeam("south-africa-cricket", "South Africa", "SA", SportCricket, "International"),
            new SportsTeam("new-zealand-cricket", "New Zealand", "NZ", SportCricket, "International"),
            new SportsTeam("pakistan-cricket", "Pakistan", "PAK", SportCricket, "International"),
            new SportsTeam("sri-lanka-cricket", "Sri Lanka", "SL", SportCricket, "International"),
            new SportsTeam("west-indies-cricket", "West Indies", "WI", SportCricket, "International"),
            new SportsTeam("afghanistan-cricket", "Afghanistan", "AFG", SportCricket, "International"),
            new SportsTeam("mi", "Mumbai Indians", "MI", SportCricket, "IPL"),
            new SportsTeam("csk", "Chennai Super Kings", "CSK", SportCricket, "IPL"),
            new SportsTeam("rcb", "Royal Challengers Bengaluru", "RCB", SportCricket, "IPL"),
            new SportsTeam("kkr", "Kolkata Knight Riders", "KKR", SportCricket, "IPL"),
            new SportsTeam("srh", "Sunrisers Hyderabad", "SRH", SportCricket, "IPL"),
            new SportsTeam("rr", "Rajasthan Royals", "RR", SportCricket, "IPL"),
            new SportsTeam("dc", "Delhi Capitals", "DC", SportCricket, "IPL"),
            new SportsTeam("pbks", "Punjab Kings", "PBKS", SportCricket, "IPL"),
            new SportsTeam("gt", "Gujarat Titans", "GT", SportCricket, "IPL"),
            new SportsTeam("lsg", "Lucknow Super Giants", "LSG", SportCricket, "IPL"),
        };

        private static string SportDisplayName(string sport) => sport == SportCricket ? "Cricket" : "Football";

        private static bool TeamMatches(SportsTeam team, string query)
        {
            if (string.IsNullOrEmpty(query)) return true;
            var culture = System.Globalization.CultureInfo.CurrentCulture.CompareInfo;
            const System.Globalization.CompareOptions options = System.Globalization.CompareOptions.IgnoreCase | System.Globalization.CompareOptions.IgnoreNonSpace;
            return culture.IndexOf(team.Name, query, options) >= 0
                || culture.IndexOf(team.ShortName, query, options) >= 0
                || culture.IndexOf(team.League, query, options) >= 0;
        }

        // ============================================================
        // Cross-device settings
        // ============================================================

        /// Uploads the settings Windows manages; every other synced key (languages, subscriptions…) is kept by
        /// LibraryStore from the account's last snapshot. Live-sports keys go up only once they have a value here.
        private void PushSyncedSettings()
        {
            if (!_backend.IsSignedIn) return;
            var strings = new Dictionary<string, string>
            {
                { "visibleServices", _visibleServices.Count > 0 ? string.Join(",", _visibleServices) : null },
                { "serviceOrder", _serviceOrder.Count > 0 ? string.Join(",", _serviceOrder) : null },
                { "onboardedAccounts", _onboardedAccounts.Count > 0 ? string.Join(",", _onboardedAccounts) : null },
            };
            if (_regionConfigured) strings["catalogCountry"] = _region;
            if (_favoriteSportsTeams != null) strings["favoriteSportsTeams"] = string.Join(",", _favoriteSportsTeams);
            var bools = new Dictionary<string, bool> { { "onboardingCompleted", _onboardingCompleted } };
            if (_homeShowsLiveSports.HasValue) bools["homeShowsLiveSports"] = _homeShowsLiveSports.Value;
            _ = _library.PushSettingsAsync(strings, bools);
        }

        private void ApplySyncedSettings(SyncedSettingsSnapshot snapshot)
        {
            if (snapshot == null) return;
            var account = CurrentAccountId;
            var remoteAccounts = SplitIds(snapshot.GetString("onboardedAccounts"));
            // Setup finished signed out and this account has never been set up: keep this PC's choices so they can
            // be adopted for the account once the sync finishes (AdoptLocalOnboardingIfNeeded).
            var keepLocal = _localOnboardingPending && account != null && !remoteAccounts.Contains(account);
            if (_localOnboardingPending && account != null && remoteAccounts.Contains(account)) _localOnboardingPending = false;

            var regionChanged = false;
            if (!keepLocal)
            {
                var country = NormalizeRegion(snapshot.GetString("catalogCountry"));
                if (country != null)
                {
                    regionChanged = country != _region;
                    _region = country;
                    _regionConfigured = true;
                }
                // Like SyncedSettings.swift: a key missing from the account's settings means it was never set there.
                _visibleServices = SplitIds(snapshot.GetString("visibleServices"));
                _serviceOrder = SplitIds(snapshot.GetString("serviceOrder"));
                _homeShowsLiveSports = snapshot.GetBool("homeShowsLiveSports");
                var teams = snapshot.GetString("favoriteSportsTeams");
                _favoriteSportsTeams = teams == null ? null : SplitIds(teams);
                var completed = snapshot.GetBool("onboardingCompleted");
                if (completed.HasValue) _onboardingCompleted = completed.Value;
            }
            _onboardedAccounts = remoteAccounts;

            SavePrefs();
            BuildSourcesSidebar();
            if (regionChanged) _ = LoadDiscoverAsync();
            AdoptLocalOnboardingIfNeeded();
            if (_activeSection == "settings") RenderSettings();
            UpdateOnboardingGate();
            UpdateLiveSports();
        }

        /// Syncs the signed-in account, showing "Loading your library…" while its settings decide whether setup is needed.
        private async Task SyncAccountAsync(bool resetCursor = false)
        {
            _accountLoads++;
            UpdateOnboardingGate();
            try
            {
                await _library.SyncNowAsync(resetCursor);
            }
            finally
            {
                _accountLoads = Math.Max(0, _accountLoads - 1);
                AdoptLocalOnboardingIfNeeded();
                UpdateOnboardingGate();
            }
        }

        /// After "Sign up later", the first account signed in that hasn't been set up anywhere takes this PC's
        /// services, region and live-sports choices instead of asking again. Waits for a complete sync of the
        /// account, so choices made on another device are never overwritten by an offline guess.
        private void AdoptLocalOnboardingIfNeeded()
        {
            if (!_localOnboardingPending || _onboardingForced || _accountLoads > 0 || _library.IsSyncing) return;
            if (!_library.HasSettingsBaseline) return;
            var account = CurrentAccountId;
            if (account == null) return;
            _localOnboardingPending = false;
            if (_onboardedAccounts.Contains(account))
            {
                SavePrefs();
                return;
            }
            _onboardedAccounts.Add(account);
            _onboardingCompleted = true;
            SavePrefs();
            BuildSourcesSidebar();
            PushSyncedSettings();
            if (_activeSection == "settings") RenderSettings();
        }

        private async Task<string> StartSignInAsync()
        {
            if (_signingIn) return null;
            _signingIn = true;
            try { return await _backend.SignInAsync(); }
            finally { _signingIn = false; }
        }

        private void TryJoinPendingParty()
        {
            if (string.IsNullOrEmpty(_pendingPartyCode) || !_backend.IsSignedIn || OnboardingActive) return;
            var pending = _pendingPartyCode;
            _pendingPartyCode = null;
            OpenPartyDrawer();
            JoinCodeBox.Text = pending;
            _ = _party.JoinPartyAsync(pending);
        }

        // ============================================================
        // Gate
        // ============================================================

        /// Re-opens setup so services and region can be reviewed; it closes again on "Start Watching".
        private void RetakeOnboarding()
        {
            _onboardingForced = true;
            UpdateOnboardingGate();
        }

        private void UpdateOnboardingGate(bool rerender = false)
        {
            string stage;
            if (_onboardingForced) stage = OnboardingSetup;
            else if (IsOnboardingComplete()) stage = null;
            else if (!_backend.IsSignedIn) stage = _signUpLater ? OnboardingSetup : OnboardingWelcome;
            // The account's settings decide whether setup is needed, so wait for them to arrive.
            else if (_accountLoads > 0 || _library.IsSyncing) stage = OnboardingLoading;
            else stage = OnboardingSetup;

            if (stage == null)
            {
                if (_onboardingStage != null || OnboardingActive) HideOnboarding();
                return;
            }

            var changed = stage != _onboardingStage;
            if (changed && stage == OnboardingSetup) BeginSetup();
            _onboardingStage = stage;
            if (!OnboardingActive) ShowOnboardingOverlay();
            if (changed || rerender) RenderOnboarding();
        }

        private void BeginSetup()
        {
            // Setup starts from this PC's current choices, so a returning account just confirms.
            _setupStep = StepServices;
            _setupChosen = new HashSet<string>(_visibleServices.Where(id => Routes.FindSourceById(id) != null), StringComparer.OrdinalIgnoreCase);
            _setupRegion = _regionConfigured ? _region : SuggestedRegion();
            // Asked every time, like the Mac; saved teams stay pre-selected if the answer is yes.
            _setupWatchesLiveSports = null;
            _setupTeams = _favoriteSportsTeams != null ? new List<string>(_favoriteSportsTeams) : new List<string>();
            _setupTeamFilter = TeamFilterAll;
            _setupTeamQuery = string.Empty;
        }

        private void ShowOnboardingOverlay()
        {
            // The player is a native WebView2 window that would draw over the overlay.
            if (_activeSection == "player") ShowSection("home");
            OnboardingOverlay.Visibility = Visibility.Visible;
            if (MotionEnabled) OnboardingOverlay.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(220)));
        }

        private void HideOnboarding()
        {
            _onboardingStage = null;
            _signUpLater = false;
            _signInError = null;
            OnboardingOverlay.BeginAnimation(OpacityProperty, null);
            OnboardingOverlay.Visibility = Visibility.Collapsed;
            OnboardingContent.Children.Clear();
            _onboardingFocus = null;
            _setupCountText = null;
            _setupContinueButton = null;
            _setupProgress = null;
            UpdateAccountFooter();
            TryJoinPendingParty();
        }

        private void RenderOnboarding()
        {
            OnboardingContent.Children.Clear();
            _onboardingFocus = null;
            FrameworkElement view;
            if (_onboardingStage == OnboardingWelcome) view = BuildWelcomeStage();
            else if (_onboardingStage == OnboardingLoading) view = BuildLoadingStage();
            else view = BuildSetupStage();
            OnboardingContent.Children.Add(view);

            if (MotionEnabled) view.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(260)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
            var focus = _onboardingFocus;
            if (focus != null) Dispatcher.BeginInvoke(new Action(() => { if (focus.IsVisible) focus.Focus(); }), DispatcherPriority.Input);
        }

        // ============================================================
        // Shared pieces
        // ============================================================

        private FrameworkElement MakeServiceBadge(SourceDefinition src, double size)
        {
            var badge = new Border
            {
                Width = size,
                Height = size,
                CornerRadius = new CornerRadius(Math.Round(size * 0.24)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(0x26, 0xFF, 0xFF, 0xFF)),
                BorderThickness = new Thickness(1),
                SnapsToDevicePixels = true,
            };
            var icon = LoadServiceIcon(src);
            if (icon != null)
            {
                badge.Background = new ImageBrush(icon) { Stretch = Stretch.UniformToFill };
                RenderOptions.SetBitmapScalingMode(badge, BitmapScalingMode.HighQuality);
            }
            else
            {
                badge.Background = new SolidColorBrush(TintFor(src?.Id));
                badge.Child = new TextBlock
                {
                    Text = string.IsNullOrEmpty(src?.Name) ? "?" : src.Name.Substring(0, 1),
                    FontSize = Math.Round(size * 0.42),
                    FontWeight = FontWeights.Bold,
                    Foreground = Brushes.White,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                };
            }
            return badge;
        }

        private static Color Lighten(Color c, double amount)
        {
            return Color.FromRgb(
                (byte)(c.R + (255 - c.R) * amount),
                (byte)(c.G + (255 - c.G) * amount),
                (byte)(c.B + (255 - c.B) * amount));
        }

        /// The providers' real badges fanned like cards on a shelf: the welcome screen's one moving element. Each floats
        /// a few pixels on its own slow rhythm, and stays still when Windows animations are turned off.
        private FrameworkElement BuildBadgeFan()
        {
            var fan = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 12, 0, 8), IsHitTestVisible = false };
            var middle = (ShowcaseServiceIds.Length - 1) / 2.0;
            for (int i = 0; i < ShowcaseServiceIds.Length; i++)
            {
                var src = Routes.FindSourceById(ShowcaseServiceIds[i]);
                if (src == null) continue;
                var distance = Math.Abs(i - middle);
                var size = Math.Round(84 * (1 - distance * 0.13));
                var baseY = distance * distance * 4;

                var badge = MakeServiceBadge(src, size);
                badge.VerticalAlignment = VerticalAlignment.Center;
                badge.Margin = new Thickness(fan.Children.Count == 0 ? 0 : -10, 0, 0, 0);
                badge.Effect = new DropShadowEffect { BlurRadius = 20, ShadowDepth = 6, Direction = 270, Opacity = 0.4, Color = Colors.Black };
                Panel.SetZIndex(badge, (int)Math.Round(-distance * 10));

                var translate = new TranslateTransform(0, baseY);
                var group = new TransformGroup();
                group.Children.Add(new RotateTransform((i - middle) * 5));
                group.Children.Add(translate);
                badge.RenderTransformOrigin = new Point(0.5, 0.5);
                badge.RenderTransform = group;

                if (MotionEnabled)
                {
                    var dir = i % 2 == 0 ? 1 : -1;
                    translate.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(baseY + 3 * dir, baseY - 3 * dir, TimeSpan.FromSeconds(2.6 + i * 0.35))
                    {
                        AutoReverse = true,
                        RepeatBehavior = RepeatBehavior.Forever,
                        EasingFunction = new SineEase { EasingMode = EasingMode.EaseInOut },
                    });
                }
                fan.Children.Add(badge);
            }
            return fan;
        }

        private FrameworkElement BuildSpinner(double size)
        {
            var host = new Grid { Width = size, Height = size };
            host.Children.Add(new Ellipse { Stroke = new SolidColorBrush(Color.FromArgb(0x26, 0xFF, 0xFF, 0xFF)), StrokeThickness = 3 });
            var r = size / 2 - 1.5;
            var c = size / 2;
            var arc = new Path
            {
                Data = new PathGeometry(new[]
                {
                    new PathFigure(new Point(c, c - r), new PathSegment[]
                    {
                        new ArcSegment(new Point(c + r, c), new Size(r, r), 0, false, SweepDirection.Clockwise, true),
                    }, false),
                }),
                Stroke = Res("AccentBrush"),
                StrokeThickness = 3,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round,
                RenderTransformOrigin = new Point(0.5, 0.5),
            };
            var rotate = new RotateTransform(0);
            arc.RenderTransform = rotate;
            if (MotionEnabled)
                rotate.BeginAnimation(RotateTransform.AngleProperty, new DoubleAnimation(0, 360, TimeSpan.FromSeconds(0.9)) { RepeatBehavior = RepeatBehavior.Forever });
            host.Children.Add(arc);
            return host;
        }

        private static ScrollViewer MakeOnboardingScroll(UIElement content) => new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Focusable = false,
            Content = content,
        };

        // ============================================================
        // Welcome (sign in)
        // ============================================================

        private FrameworkElement BuildWelcomeStage()
        {
            var column = new StackPanel
            {
                MaxWidth = 460,
                Margin = new Thickness(24, 48, 24, 48),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };

            column.Children.Add(BuildBadgeFan());

            column.Children.Add(new TextBlock
            {
                Text = "Streamy",
                FontFamily = (FontFamily)FindResource("DisplayFont"),
                FontSize = 44,
                FontWeight = FontWeights.Bold,
                Foreground = Res("TextPrimary"),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 36, 0, 0),
            });
            column.Children.Add(new TextBlock
            {
                Text = "Everything you stream, in one library.",
                FontSize = 17,
                Foreground = Res("TextSecondary"),
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 10, 0, 0),
            });

            var actions = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 40, 0, 0), Width = 300 };

            var googleLabel = new StackPanel { Orientation = Orientation.Horizontal };
            if (_signingIn)
            {
                var spinner = BuildSpinner(16);
                spinner.Margin = new Thickness(0, 0, 10, 0);
                googleLabel.Children.Add(spinner);
            }
            googleLabel.Children.Add(new TextBlock
            {
                Text = _signingIn ? "Waiting for Sign-In…" : _signInError == null ? "Continue with Google" : "Try Again",
                VerticalAlignment = VerticalAlignment.Center,
            });
            var google = new Button
            {
                Content = googleLabel,
                Style = (Style)FindResource("PrimaryButton"),
                MinHeight = 44,
                FontSize = 14,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                IsEnabled = !_signingIn,
            };
            AutomationProperties.SetName(google, _signingIn ? "Waiting for Sign-In" : "Continue with Google");
            google.Click += async (s, e) =>
            {
                _signInError = null;
                var task = StartSignInAsync();
                RenderOnboarding();
                var err = await task;
                if (!string.IsNullOrEmpty(err)) _signInError = err;
                // Signed in: SessionChanged has already moved on to loading or the app. Otherwise show the result here.
                if (_onboardingStage == OnboardingWelcome) RenderOnboarding();
            };
            actions.Children.Add(google);

            if (!string.IsNullOrEmpty(_signInError))
            {
                actions.Children.Add(new TextBlock
                {
                    Text = _signInError,
                    Foreground = Res("DangerBrush"),
                    FontSize = 12.5,
                    TextAlignment = TextAlignment.Center,
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 10, 0, 0),
                });
            }

            var later = new Button
            {
                Content = "Sign up later",
                Style = (Style)FindResource("GhostButton"),
                MinHeight = 36,
                FontSize = 13,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 10, 0, 0),
                ToolTip = "Choose your services and country now; sign in from the sidebar anytime.",
            };
            later.Click += (s, e) =>
            {
                _signUpLater = true;
                _signInError = null;
                UpdateOnboardingGate();
            };
            actions.Children.Add(later);
            column.Children.Add(actions);

            column.Children.Add(new TextBlock
            {
                Text = "Choose any of your Google accounts, or add another. Your watchlist, history and settings follow you to every device.",
                FontSize = 12.5,
                LineHeight = 18,
                Foreground = Res("TextTertiary"),
                TextAlignment = TextAlignment.Center,
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 360,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 22, 0, 0),
            });

            _onboardingFocus = _signingIn ? (UIElement)later : google;
            return MakeOnboardingScroll(column);
        }

        // ============================================================
        // Loading
        // ============================================================

        private FrameworkElement BuildLoadingStage()
        {
            var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            var spinner = BuildSpinner(30);
            spinner.HorizontalAlignment = HorizontalAlignment.Center;
            stack.Children.Add(spinner);
            stack.Children.Add(new TextBlock
            {
                Text = "Loading your library…",
                FontSize = 15,
                FontWeight = FontWeights.SemiBold,
                Foreground = Res("TextSecondary"),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 14, 0, 0),
            });
            AutomationProperties.SetName(stack, "Loading your library");
            return stack;
        }

        // ============================================================
        // Setup: services, region, live sports, then favorite teams
        // ============================================================

        private FrameworkElement BuildSetupStage()
        {
            var root = new DockPanel { LastChildFill = true };

            var footer = BuildSetupFooter();
            DockPanel.SetDock(footer, Dock.Bottom);
            root.Children.Add(footer);

            var column = new StackPanel { MaxWidth = 760, Margin = new Thickness(40, 56, 40, 24), HorizontalAlignment = HorizontalAlignment.Stretch };
            column.Children.Add(BuildSetupHeader());
            FrameworkElement body;
            switch (_setupStep)
            {
                case StepRegion: body = BuildRegionStep(); break;
                case StepLiveSports: body = BuildLiveSportsStep(); break;
                case StepTeams: body = BuildTeamsStep(); break;
                default: body = BuildServicesStep(); break;
            }
            column.Children.Add(body);
            root.Children.Add(MakeOnboardingScroll(column));
            return root;
        }

        private FrameworkElement BuildSetupHeader()
        {
            var header = new StackPanel { Margin = new Thickness(0, 0, 0, 28) };

            _setupProgress = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 10) };
            FillSetupProgress();
            header.Children.Add(_setupProgress);

            var name = _backend.IsSignedIn ? _backend.CurrentUser?.Name : null;
            var firstName = string.IsNullOrWhiteSpace(name) ? null : name.Trim().Split(' ')[0];
            if (_setupStep == StepServices && !string.IsNullOrEmpty(firstName))
            {
                header.Children.Add(new TextBlock
                {
                    Text = "Welcome, " + firstName,
                    FontSize = 14,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Res("AccentText"),
                    Margin = new Thickness(0, 6, 0, 0),
                });
            }

            header.Children.Add(new TextBlock
            {
                Text = SetupTitle(),
                FontFamily = (FontFamily)FindResource("DisplayFont"),
                FontSize = 30,
                FontWeight = FontWeights.Bold,
                Foreground = Res("TextPrimary"),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 4, 0, 0),
            });
            header.Children.Add(new TextBlock
            {
                Text = SetupSubtitle(),
                FontSize = 14.5,
                LineHeight = 21,
                Foreground = Res("TextSecondary"),
                TextWrapping = TextWrapping.Wrap,
                MaxWidth = 560,
                HorizontalAlignment = HorizontalAlignment.Left,
                Margin = new Thickness(0, 8, 0, 0),
            });
            return header;
        }

        private string SetupTitle()
        {
            switch (_setupStep)
            {
                case StepRegion: return "Where do you watch?";
                case StepLiveSports: return "Do you watch live sports?";
                case StepTeams: return "Favorite teams";
                default: return "Which services do you use?";
            }
        }

        private string SetupSubtitle()
        {
            switch (_setupStep)
            {
                case StepRegion: return "What’s on each service depends on the country. Streamy uses this to show what you can actually watch.";
                case StepLiveSports: return "Follow live Cricket & Football scores right on Home with one tap to watch.";
                case StepTeams: return "Pick your favorite Football & Cricket teams so their live matches appear on Home.";
                default: return "Streamy keeps them in one place and searches across all of them. Choose at least one.";
            }
        }

        /// Three steps, or four once "Yes, I watch live sports" adds the favorite-teams step.
        private int SetupStepCount => _setupWatchesLiveSports == true ? StepTeams : StepLiveSports;

        private void FillSetupProgress()
        {
            if (_setupProgress == null) return;
            _setupProgress.Children.Clear();
            var total = SetupStepCount;
            for (int step = 1; step <= total; step++)
            {
                _setupProgress.Children.Add(new Border
                {
                    Width = step == _setupStep ? 28 : 14,
                    Height = 6,
                    CornerRadius = new CornerRadius(3),
                    Background = step <= _setupStep ? Res("AccentBrush") : new SolidColorBrush(Color.FromArgb(0x33, 0xFF, 0xFF, 0xFF)),
                    Margin = new Thickness(0, 0, 6, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }
            var label = "Step " + _setupStep + " of " + total;
            _setupProgress.Children.Add(new TextBlock
            {
                Text = label,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = Res("TextTertiary"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(4, 0, 0, 0),
            });
            AutomationProperties.SetName(_setupProgress, label);
        }

        private FrameworkElement BuildServicesStep()
        {
            const double minTile = 168;
            var grid = new UniformGrid { Margin = new Thickness(-8), Columns = 3 };
            grid.SizeChanged += (s, e) =>
            {
                if (!e.WidthChanged) return;
                var cols = Math.Max(2, (int)((e.NewSize.Width + 16) / (minTile + 16)));
                cols = Math.Min(cols, Math.Max(1, grid.Children.Count));
                if (grid.Columns != cols) grid.Columns = cols;
            };

            Button first = null;
            foreach (var src in OrderedSources())
            {
                var tile = MakeServiceTile(src);
                grid.Children.Add(tile);
                if (first == null) first = tile;
            }
            _onboardingFocus = first;
            return grid;
        }

        private Button MakeServiceTile(SourceDefinition src)
        {
            var tint = TintFor(src.Id);
            var bright = Lighten(tint, 0.35);

            var shape = new Border { CornerRadius = new CornerRadius(18), MinHeight = 132, SnapsToDevicePixels = true };
            var inner = new Grid();

            var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            var badge = MakeServiceBadge(src, 56);
            badge.HorizontalAlignment = HorizontalAlignment.Center;
            var badgeScale = new ScaleTransform(1, 1);
            badge.RenderTransformOrigin = new Point(0.5, 0.5);
            badge.RenderTransform = badgeScale;
            var shadow = new DropShadowEffect { BlurRadius = 8, ShadowDepth = 2, Direction = 270, Opacity = 0.25, Color = Colors.Black };
            badge.Effect = shadow;
            stack.Children.Add(badge);
            stack.Children.Add(new TextBlock
            {
                Text = src.Name,
                FontSize = 14,
                FontWeight = FontWeights.SemiBold,
                Foreground = Res("TextPrimary"),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 12, 0, 0),
            });
            inner.Children.Add(stack);

            var checkGlyph = Glyph("", 11, Brushes.White);
            checkGlyph.HorizontalAlignment = HorizontalAlignment.Center;
            var check = new Border
            {
                Width = 22,
                Height = 22,
                CornerRadius = new CornerRadius(11),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Child = checkGlyph,
            };
            inner.Children.Add(check);
            shape.Child = inner;

            var tile = new Button { Style = (Style)FindResource("CardButton"), Content = shape, Margin = new Thickness(8) };
            AutomationProperties.SetName(tile, src.Name);

            void Apply()
            {
                var selected = _setupChosen.Contains(src.Id);
                shape.Background = selected ? new SolidColorBrush(Color.FromArgb(0x2E, tint.R, tint.G, tint.B)) : Res("BgCard");
                shape.BorderBrush = selected ? new SolidColorBrush(bright) : (tile.IsMouseOver ? Res("BorderStrong") : Res("BorderSubtle"));
                shape.BorderThickness = new Thickness(selected ? 2 : 1);
                // Padding shrinks as the border grows so the content never shifts.
                shape.Padding = selected ? new Thickness(13, 17, 13, 15) : new Thickness(14, 18, 14, 16);
                check.Background = selected ? new SolidColorBrush(bright) : Brushes.Transparent;
                check.BorderBrush = selected ? Brushes.Transparent : Res("BorderStrong");
                check.BorderThickness = new Thickness(selected ? 0 : 1.5);
                checkGlyph.Visibility = selected ? Visibility.Visible : Visibility.Hidden;
                var scale = selected && MotionEnabled ? 1.04 : 1;
                badgeScale.ScaleX = scale;
                badgeScale.ScaleY = scale;
                shadow.Opacity = selected ? 0.4 : 0.25;
                shadow.BlurRadius = selected ? 14 : 8;
                AutomationProperties.SetItemStatus(tile, selected ? "Selected" : "Not selected");
            }

            tile.Click += (s, e) =>
            {
                if (!_setupChosen.Remove(src.Id)) _setupChosen.Add(src.Id);
                Apply();
                UpdateSetupFooter();
            };
            tile.MouseEnter += (s, e) => Apply();
            tile.MouseLeave += (s, e) => Apply();
            Apply();
            return tile;
        }

        private FrameworkElement BuildRegionStep()
        {
            var stack = new StackPanel();
            var card = new Border
            {
                Background = Res("BgCard"),
                BorderBrush = Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(16),
            };
            var cardStack = new StackPanel();

            // Selected country
            var head = new DockPanel { Margin = new Thickness(20, 18, 20, 14) };
            var globe = Glyph("", 28, Res("AccentText"));
            globe.Margin = new Thickness(0, 0, 14, 0);
            DockPanel.SetDock(globe, Dock.Left);
            head.Children.Add(globe);
            var headText = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            var regionName = new TextBlock { FontSize = 18, FontWeight = FontWeights.SemiBold, Foreground = Res("TextPrimary"), TextTrimming = TextTrimming.CharacterEllipsis };
            var regionHint = new TextBlock { FontSize = 12.5, Foreground = Res("TextSecondary"), Margin = new Thickness(0, 2, 0, 0) };
            headText.Children.Add(regionName);
            headText.Children.Add(regionHint);
            head.Children.Add(headText);
            cardStack.Children.Add(head);

            // Choices
            var pills = new WrapPanel { Margin = new Thickness(20, 0, 14, 16) };
            var pillButtons = new List<Button>();
            void ApplyRegion()
            {
                regionName.Text = RegionDisplayName(_setupRegion);
                regionHint.Text = _setupRegion == SuggestedRegion() ? "From this PC’s region" : "Country or region";
                foreach (var b in pillButtons) b.Tag = (string)b.CommandParameter == _setupRegion ? "active" : null;
            }
            foreach (var code in RegionChoices(_setupRegion))
            {
                var pill = new Button
                {
                    Content = RegionDisplayName(code),
                    CommandParameter = code,
                    Style = (Style)FindResource("ChipButton"),
                    Margin = new Thickness(0, 3, 6, 3),
                };
                AutomationProperties.SetName(pill, RegionDisplayName(code));
                pill.Click += (s, e) => { _setupRegion = (string)pill.CommandParameter; ApplyRegion(); };
                pillButtons.Add(pill);
                pills.Children.Add(pill);
            }
            ApplyRegion();
            cardStack.Children.Add(pills);

            cardStack.Children.Add(new Border { Height = 1, Background = Res("BorderSubtle"), Margin = new Thickness(20, 0, 0, 0) });

            // Chosen services
            var servicesRow = new DockPanel { Margin = new Thickness(20, 14, 20, 14), LastChildFill = false };
            var label = new TextBlock { Text = "Your services", FontSize = 13.5, Foreground = Res("TextPrimary"), VerticalAlignment = VerticalAlignment.Center };
            DockPanel.SetDock(label, Dock.Left);
            servicesRow.Children.Add(label);
            var icons = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var chosen = OrderedSources().Where(s => _setupChosen.Contains(s.Id)).ToList();
            foreach (var src in chosen.Take(6))
            {
                var b = MakeServiceBadge(src, 26);
                b.Margin = new Thickness(6, 0, 0, 0);
                b.ToolTip = src.Name;
                icons.Children.Add(b);
            }
            if (chosen.Count > 6)
            {
                icons.Children.Add(new TextBlock { Text = "+" + (chosen.Count - 6), FontSize = 13, FontWeight = FontWeights.Medium, Foreground = Res("TextSecondary"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) });
            }
            AutomationProperties.SetName(icons, string.Join(", ", chosen.Select(s => s.Name)));
            DockPanel.SetDock(icons, Dock.Right);
            servicesRow.Children.Add(icons);
            cardStack.Children.Add(servicesRow);

            card.Child = cardStack;
            stack.Children.Add(card);

            stack.Children.Add(new TextBlock
            {
                Text = "You can change your services and country anytime in Settings.",
                FontSize = 12.5,
                Foreground = Res("TextTertiary"),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(4, 14, 0, 0),
            });

            _onboardingFocus = pillButtons.FirstOrDefault(b => (string)b.CommandParameter == _setupRegion) ?? pillButtons.FirstOrDefault();
            return stack;
        }

        // ============================================================
        // Setup: live sports
        // ============================================================

        private FrameworkElement BuildLiveSportsStep()
        {
            var stack = new StackPanel { MaxWidth = 640, HorizontalAlignment = HorizontalAlignment.Left };
            var applies = new List<Action>();
            var yes = MakeLiveSportsChoice("", "Yes, I watch live sports", "Pick your favorite Cricket & Football teams to see live scores on Home.", true, applies);
            var no = MakeLiveSportsChoice("", "No, skip live sports", "Hide the live sports section. You can turn it on anytime in Settings.", false, applies);
            no.Margin = new Thickness(0, 14, 0, 0);
            stack.Children.Add(yes);
            stack.Children.Add(no);
            _onboardingFocus = _setupWatchesLiveSports == false ? no : yes;
            return stack;
        }

        private Button MakeLiveSportsChoice(string glyph, string heading, string detail, bool answer, List<Action> applies)
        {
            var shape = new Border { CornerRadius = new CornerRadius(18), SnapsToDevicePixels = true };
            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(36) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var icon = Glyph(glyph, 22);
            icon.HorizontalAlignment = HorizontalAlignment.Center;
            grid.Children.Add(icon);

            var text = new StackPanel { Margin = new Thickness(16, 0, 8, 0), VerticalAlignment = VerticalAlignment.Center };
            text.Children.Add(new TextBlock { Text = heading, FontSize = 15, FontWeight = FontWeights.SemiBold, Foreground = Res("TextPrimary"), TextWrapping = TextWrapping.Wrap });
            text.Children.Add(new TextBlock { Text = detail, FontSize = 13, LineHeight = 19, Foreground = Res("TextSecondary"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 3, 0, 0) });
            Grid.SetColumn(text, 1);
            grid.Children.Add(text);

            var checkGlyph = Glyph("", 11, Brushes.White);
            checkGlyph.HorizontalAlignment = HorizontalAlignment.Center;
            var indicator = new Border { Width = 22, Height = 22, CornerRadius = new CornerRadius(11), VerticalAlignment = VerticalAlignment.Center, Child = checkGlyph };
            Grid.SetColumn(indicator, 2);
            grid.Children.Add(indicator);
            shape.Child = grid;

            var tile = new Button { Style = (Style)FindResource("CardButton"), Content = shape };
            AutomationProperties.SetName(tile, heading);
            AutomationProperties.SetHelpText(tile, detail);

            void Apply()
            {
                var selected = _setupWatchesLiveSports == answer;
                shape.Background = selected ? new SolidColorBrush(Color.FromArgb(0x1F, 0x0A, 0x84, 0xFF)) : Res("BgCard");
                shape.BorderBrush = selected ? Res("AccentBrush") : (tile.IsMouseOver ? Res("BorderStrong") : Res("BorderSubtle"));
                shape.BorderThickness = new Thickness(selected ? 2 : 1);
                // Padding shrinks as the border grows so the content never shifts.
                shape.Padding = selected ? new Thickness(19) : new Thickness(20);
                icon.Foreground = selected ? Res("AccentText") : Res("TextSecondary");
                indicator.Background = selected ? Res("AccentBrush") : Brushes.Transparent;
                indicator.BorderBrush = selected ? Brushes.Transparent : Res("BorderStrong");
                indicator.BorderThickness = new Thickness(selected ? 0 : 1.5);
                checkGlyph.Visibility = selected ? Visibility.Visible : Visibility.Hidden;
                AutomationProperties.SetItemStatus(tile, selected ? "Selected" : "Not selected");
            }
            applies.Add(Apply);

            tile.Click += (s, e) =>
            {
                _setupWatchesLiveSports = answer;
                foreach (var apply in applies) apply();
                FillSetupProgress();
                UpdateSetupFooter();
            };
            tile.MouseEnter += (s, e) => Apply();
            tile.MouseLeave += (s, e) => Apply();
            Apply();
            return tile;
        }

        // ============================================================
        // Setup: favorite teams
        // ============================================================

        private FrameworkElement BuildTeamsStep()
        {
            var stack = new StackPanel();

            // Sport filter and search
            var controls = new DockPanel { LastChildFill = true };
            var filters = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            DockPanel.SetDock(filters, Dock.Left);
            controls.Children.Add(filters);

            var searchField = new Border
            {
                Style = (Style)FindResource("InputField"),
                Background = Res("BgInput"),
                CornerRadius = new CornerRadius(8),
                Height = 34,
                Width = 260,
                Padding = new Thickness(10, 0, 10, 0),
                Margin = new Thickness(12, 0, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Right,
            };
            var searchGrid = new Grid();
            searchGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            searchGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var searchIcon = Glyph("", 13, Res("TextTertiary"));
            searchIcon.Margin = new Thickness(0, 0, 8, 0);
            searchGrid.Children.Add(searchIcon);
            var placeholder = new TextBlock
            {
                Text = "Search teams or leagues",
                FontSize = 13,
                Foreground = Res("TextTertiary"),
                VerticalAlignment = VerticalAlignment.Center,
                IsHitTestVisible = false,
                Visibility = string.IsNullOrEmpty(_setupTeamQuery) ? Visibility.Visible : Visibility.Collapsed,
            };
            Grid.SetColumn(placeholder, 1);
            searchGrid.Children.Add(placeholder);
            var searchBox = new TextBox { Style = (Style)FindResource("BareInput"), Text = _setupTeamQuery };
            AutomationProperties.SetName(searchBox, "Search teams");
            Grid.SetColumn(searchBox, 1);
            searchGrid.Children.Add(searchBox);
            searchField.Child = searchGrid;
            controls.Children.Add(searchField);
            stack.Children.Add(controls);

            var countText = new TextBlock { FontSize = 12.5, Foreground = Res("TextSecondary"), Margin = new Thickness(2, 14, 0, 0) };
            AutomationProperties.SetLiveSetting(countText, AutomationLiveSetting.Polite);
            stack.Children.Add(countText);

            var teamsHost = new StackPanel();
            stack.Children.Add(teamsHost);

            stack.Children.Add(new TextBlock
            {
                Text = "You can change your teams anytime in Settings.",
                FontSize = 12.5,
                Foreground = Res("TextTertiary"),
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(2, 22, 0, 0),
            });

            void UpdateCount()
            {
                var count = _setupTeams.Count;
                countText.Text = count == 0 ? "No teams selected" : count == 1 ? "1 team selected" : count + " teams selected";
            }

            Button MakeTeamChip(SportsTeam team)
            {
                var check = new TextBlock
                {
                    Text = "",
                    FontFamily = (FontFamily)FindResource("IconFont"),
                    FontSize = 10,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 7, 0),
                };
                var label = new StackPanel { Orientation = Orientation.Horizontal };
                label.Children.Add(check);
                label.Children.Add(new TextBlock { Text = team.Name, VerticalAlignment = VerticalAlignment.Center });
                label.Children.Add(new TextBlock { Text = team.ShortName, FontSize = 11, Opacity = 0.65, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(7, 0, 0, 0) });

                var chip = new Button
                {
                    Content = label,
                    Style = (Style)FindResource("ChipButton"),
                    Height = 34,
                    Padding = new Thickness(13, 0, 13, 0),
                    FontSize = 13,
                    Margin = new Thickness(0, 4, 8, 4),
                    ToolTip = team.League + " · " + SportDisplayName(team.Sport),
                };
                AutomationProperties.SetName(chip, team.Name + ", " + SportDisplayName(team.Sport));

                void ApplyChip()
                {
                    var selected = _setupTeams.Contains(team.Id);
                    chip.Tag = selected ? "active" : null;
                    check.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
                    AutomationProperties.SetItemStatus(chip, selected ? "Selected" : "Not selected");
                }

                chip.Click += (s, e) =>
                {
                    if (!_setupTeams.Remove(team.Id)) _setupTeams.Add(team.Id);
                    ApplyChip();
                    UpdateCount();
                };
                ApplyChip();
                return chip;
            }

            void FillTeams()
            {
                teamsHost.Children.Clear();
                var query = (_setupTeamQuery ?? string.Empty).Trim();
                var visible = SportsTeamCatalog
                    .Where(t => _setupTeamFilter == TeamFilterAll || t.Sport == _setupTeamFilter)
                    .Where(t => TeamMatches(t, query))
                    .ToList();
                if (visible.Count == 0)
                {
                    teamsHost.Children.Add(new TextBlock
                    {
                        Text = "No teams match “" + query + "”.",
                        FontSize = 13.5,
                        Foreground = Res("TextSecondary"),
                        TextWrapping = TextWrapping.Wrap,
                        Margin = new Thickness(2, 20, 0, 0),
                    });
                    return;
                }
                foreach (var leagueTeams in visible.GroupBy(t => t.Sport + "|" + t.League))
                {
                    var first = leagueTeams.First();
                    teamsHost.Children.Add(new TextBlock
                    {
                        Text = _setupTeamFilter == TeamFilterAll ? SportDisplayName(first.Sport) + " · " + first.League : first.League,
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = Res("TextTertiary"),
                        Margin = new Thickness(2, 18, 0, 6),
                    });
                    var wrap = new WrapPanel();
                    foreach (var team in leagueTeams) wrap.Children.Add(MakeTeamChip(team));
                    teamsHost.Children.Add(wrap);
                }
            }

            var filterButtons = new List<Button>();
            foreach (var option in new[] { TeamFilterAll, SportFootball, SportCricket })
            {
                var title = option == TeamFilterAll ? "All" : SportDisplayName(option);
                var pill = new Button
                {
                    Content = title,
                    CommandParameter = option,
                    Style = (Style)FindResource("ChipButton"),
                    Height = 32,
                    MinWidth = 76,
                    FontSize = 13,
                    Margin = new Thickness(0, 0, 8, 0),
                };
                AutomationProperties.SetName(pill, title);
                pill.Click += (s, e) =>
                {
                    _setupTeamFilter = (string)pill.CommandParameter;
                    foreach (var b in filterButtons)
                    {
                        var active = (string)b.CommandParameter == _setupTeamFilter;
                        b.Tag = active ? "active" : null;
                        AutomationProperties.SetItemStatus(b, active ? "Selected" : "Not selected");
                    }
                    FillTeams();
                };
                var isActive = option == _setupTeamFilter;
                pill.Tag = isActive ? "active" : null;
                AutomationProperties.SetItemStatus(pill, isActive ? "Selected" : "Not selected");
                filterButtons.Add(pill);
                filters.Children.Add(pill);
            }

            searchBox.TextChanged += (s, e) =>
            {
                _setupTeamQuery = searchBox.Text;
                placeholder.Visibility = string.IsNullOrEmpty(searchBox.Text) ? Visibility.Visible : Visibility.Collapsed;
                FillTeams();
            };

            UpdateCount();
            FillTeams();
            _onboardingFocus = filterButtons.FirstOrDefault(b => (string)b.CommandParameter == _setupTeamFilter) ?? filterButtons.FirstOrDefault();
            return stack;
        }

        // ============================================================
        // Setup: footer and finish
        // ============================================================

        private FrameworkElement BuildSetupFooter()
        {
            var bar = new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(0xE6, 0x0B, 0x0C, 0x10)),
                BorderBrush = Res("Divider"),
                BorderThickness = new Thickness(0, 1, 0, 0),
            };
            var grid = new Grid { MaxWidth = 760, Margin = new Thickness(40, 14, 40, 14) };
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            _setupCountText = null;
            _setupContinueButton = null;

            if (_setupStep == StepServices)
            {
                _setupCountText = new TextBlock { FontSize = 13, Foreground = Res("TextSecondary"), VerticalAlignment = VerticalAlignment.Center };
                AutomationProperties.SetLiveSetting(_setupCountText, AutomationLiveSetting.Polite);
                grid.Children.Add(_setupCountText);
            }
            else
            {
                var back = new Button
                {
                    Content = "Back",
                    Style = (Style)FindResource("SecondaryButton"),
                    MinHeight = 36,
                    MinWidth = 90,
                    HorizontalAlignment = HorizontalAlignment.Left,
                };
                back.Click += (s, e) => GoToSetupStep(_setupStep - 1);
                grid.Children.Add(back);
            }

            var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
            Grid.SetColumn(actions, 1);
            grid.Children.Add(actions);

            if (_setupStep == StepTeams)
            {
                var later = new Button
                {
                    Content = "Choose Later",
                    Style = (Style)FindResource("SecondaryButton"),
                    MinHeight = 36,
                    MinWidth = 120,
                    FontSize = 13.5,
                    Margin = new Thickness(0, 0, 10, 0),
                };
                later.Click += (s, e) => FinishOnboarding(true, null);
                actions.Children.Add(later);

                var start = new Button
                {
                    Content = "Start Watching",
                    Style = (Style)FindResource("PrimaryButton"),
                    MinHeight = 36,
                    MinWidth = 140,
                    FontSize = 13.5,
                };
                start.Click += (s, e) => FinishOnboarding(true, _setupTeams);
                actions.Children.Add(start);
            }
            else
            {
                _setupContinueButton = new Button
                {
                    Content = "Continue",
                    Style = (Style)FindResource("PrimaryButton"),
                    MinHeight = 36,
                    MinWidth = 140,
                    FontSize = 13.5,
                };
                _setupContinueButton.Click += (s, e) => AdvanceSetup();
                actions.Children.Add(_setupContinueButton);
                UpdateSetupFooter();
            }
            bar.Child = grid;
            return bar;
        }

        private void GoToSetupStep(int step)
        {
            _setupStep = Math.Max(StepServices, Math.Min(StepTeams, step));
            RenderOnboarding();
        }

        private void AdvanceSetup()
        {
            if (!_setupChosen.Any(id => Routes.FindSourceById(id) != null)) return;
            switch (_setupStep)
            {
                case StepServices:
                    GoToSetupStep(StepRegion);
                    break;
                case StepRegion:
                    GoToSetupStep(StepLiveSports);
                    break;
                case StepLiveSports:
                    if (_setupWatchesLiveSports == true) GoToSetupStep(StepTeams);
                    else if (_setupWatchesLiveSports == false) FinishOnboarding(false, null);
                    break;
            }
        }

        private void UpdateSetupFooter()
        {
            var count = _setupChosen.Count(id => Routes.FindSourceById(id) != null);
            if (_setupCountText != null) _setupCountText.Text = count == 0 ? "None selected" : count + " selected";
            if (_setupContinueButton == null) return;
            var title = _setupStep == StepLiveSports && _setupWatchesLiveSports == false ? "Start Watching" : "Continue";
            _setupContinueButton.Content = title;
            AutomationProperties.SetName(_setupContinueButton, title);
            _setupContinueButton.IsEnabled = count > 0 && (_setupStep != StepLiveSports || _setupWatchesLiveSports.HasValue);
        }

        /// Writes the choices into the settings the rest of the app reads. Chosen services move to the front of the
        /// sidebar order, keeping their relative order; unchosen ones stay available to turn on later in Settings.
        /// Live sports follows Onboarding.finish: "No" clears the teams and hides the Home section; "Yes" shows it
        /// and saves the picked teams, while "Choose Later" (teams == null) keeps any teams already saved.
        private void FinishOnboarding(bool watchesLiveSports, IEnumerable<string> teams)
        {
            var ordered = OrderedSources();
            var chosen = ordered.Where(s => _setupChosen.Contains(s.Id)).Select(s => s.Id).ToList();
            if (chosen.Count == 0) return;

            var unknownOrder = _serviceOrder.Where(id => Routes.FindSourceById(id) == null).ToList();
            _serviceOrder = chosen
                .Concat(ordered.Select(s => s.Id).Where(id => !chosen.Contains(id)))
                .Concat(unknownOrder)
                .ToList();
            SetVisibleServices(chosen);

            var regionChanged = _region != _setupRegion;
            _region = _setupRegion;
            _regionConfigured = true;

            _homeShowsLiveSports = watchesLiveSports;
            if (!watchesLiveSports) _favoriteSportsTeams = new List<string>();
            else if (teams != null) _favoriteSportsTeams = teams.Where(id => !string.IsNullOrWhiteSpace(id)).Distinct(StringComparer.Ordinal).ToList();
            else if (_favoriteSportsTeams == null) _favoriteSportsTeams = new List<string>();

            var account = CurrentAccountId;
            if (account != null && !_onboardedAccounts.Contains(account)) _onboardedAccounts.Add(account);
            // Signed out, these choices wait for the first account signed in later (AdoptLocalOnboardingIfNeeded).
            _localOnboardingPending = account == null;
            _onboardingCompleted = true;
            _onboardingForced = false;
            _signUpLater = false;

            SavePrefs();
            BuildSourcesSidebar();
            PushSyncedSettings();
            UpdateOnboardingGate();
            UpdateLiveSports(force: true);
            if (regionChanged || !_catalogLoaded) _ = LoadDiscoverAsync();
            if (_activeSection == "settings") RenderSettings();
        }
    }
}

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
    // First-run onboarding (sign-in, then services and region), mirroring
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

        // Same order as the Mac and iPhone welcome screens.
        private static readonly string[] ShowcaseServiceIds = { "zee5", "primevideo", "netflix", "youtube", "jiohotstar", "sonyliv", "fancode" };

        private List<string> _visibleServices = new List<string>();
        private List<string> _serviceOrder = new List<string>();
        private List<string> _onboardedAccounts = new List<string>();
        private bool _onboardingCompleted;
        private bool _regionConfigured;
        private string _settingsAccountId;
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
        private TextBlock _setupCountText;
        private Button _setupContinueButton;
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
        // Cross-device settings
        // ============================================================

        /// Uploads the settings Windows manages; every other synced key (languages, subscriptions…) is kept by
        /// LibraryStore from the account's last snapshot.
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
            var bools = new Dictionary<string, bool> { { "onboardingCompleted", _onboardingCompleted } };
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
        /// services and region instead of asking again. Waits for a complete sync of the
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
        // Setup: services, then region
        // ============================================================

        private FrameworkElement BuildSetupStage()
        {
            var root = new DockPanel { LastChildFill = true };

            var footer = BuildSetupFooter();
            DockPanel.SetDock(footer, Dock.Bottom);
            root.Children.Add(footer);

            var column = new StackPanel { MaxWidth = 760, Margin = new Thickness(40, 56, 40, 24), HorizontalAlignment = HorizontalAlignment.Stretch };
            column.Children.Add(BuildSetupHeader());
            column.Children.Add(_setupStep == StepRegion ? BuildRegionStep() : BuildServicesStep());
            root.Children.Add(MakeOnboardingScroll(column));
            return root;
        }

        private FrameworkElement BuildSetupHeader()
        {
            var header = new StackPanel { Margin = new Thickness(0, 0, 0, 28) };

            header.Children.Add(BuildSetupProgress());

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

        private string SetupTitle() => _setupStep == StepRegion ? "Where do you watch?" : "Which services do you use?";

        private string SetupSubtitle() => _setupStep == StepRegion
            ? "What’s on each service depends on the country. Streamy uses this to show what you can actually watch."
            : "Streamy keeps them in one place and searches across all of them. Choose at least one.";

        private FrameworkElement BuildSetupProgress()
        {
            var progress = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 10) };
            for (int step = StepServices; step <= StepRegion; step++)
            {
                progress.Children.Add(new Border
                {
                    Width = step == _setupStep ? 28 : 14,
                    Height = 6,
                    CornerRadius = new CornerRadius(3),
                    Background = step <= _setupStep ? Res("AccentBrush") : new SolidColorBrush(Color.FromArgb(0x33, 0xFF, 0xFF, 0xFF)),
                    Margin = new Thickness(0, 0, 6, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }
            var label = "Step " + _setupStep + " of " + StepRegion;
            progress.Children.Add(new TextBlock
            {
                Text = label,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                Foreground = Res("TextTertiary"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(4, 0, 0, 0),
            });
            AutomationProperties.SetName(progress, label);
            return progress;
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
                back.Click += (s, e) => GoToSetupStep(StepServices);
                grid.Children.Add(back);
            }

            var title = _setupStep == StepRegion ? "Start Watching" : "Continue";
            _setupContinueButton = new Button
            {
                Content = title,
                Style = (Style)FindResource("PrimaryButton"),
                MinHeight = 36,
                MinWidth = 140,
                FontSize = 13.5,
                HorizontalAlignment = HorizontalAlignment.Right,
            };
            AutomationProperties.SetName(_setupContinueButton, title);
            _setupContinueButton.Click += (s, e) => AdvanceSetup();
            Grid.SetColumn(_setupContinueButton, 1);
            grid.Children.Add(_setupContinueButton);
            UpdateSetupFooter();
            bar.Child = grid;
            return bar;
        }

        private void GoToSetupStep(int step)
        {
            _setupStep = step;
            RenderOnboarding();
        }

        private void AdvanceSetup()
        {
            if (!_setupChosen.Any(id => Routes.FindSourceById(id) != null)) return;
            if (_setupStep == StepServices) GoToSetupStep(StepRegion);
            else FinishOnboarding();
        }

        private void UpdateSetupFooter()
        {
            var count = _setupChosen.Count(id => Routes.FindSourceById(id) != null);
            if (_setupCountText != null) _setupCountText.Text = count == 0 ? "None selected" : count + " selected";
            if (_setupContinueButton != null) _setupContinueButton.IsEnabled = count > 0;
        }

        /// Writes the choices into the settings the rest of the app reads. Chosen services move to the front of the
        /// sidebar order, keeping their relative order; unchosen ones stay available to turn on later in Settings.
        private void FinishOnboarding()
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
            if (regionChanged || !_catalogLoaded) _ = LoadDiscoverAsync();
            if (_activeSection == "settings") RenderSettings();
        }
    }
}

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Automation;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using Microsoft.Web.WebView2.Core;

namespace Streamy
{
    public partial class MainWindow : Window
    {
        private readonly BackendClient _backend = new BackendClient();
        private readonly LibraryStore _library;
        private readonly VoiceBridgeController _voice;
        private readonly WatchPartyController _party;
        private readonly SharedWatchlistController _sharedWatchlists;
        private readonly AdGuardEngine _adGuard = new AdGuardEngine();

        private CoreWebView2Environment _playerEnv;
        private bool _playerInitialized;
        private bool _adGuardEnabled = true;
        private string _adGuardScriptId;
        private string _navigatingPlayerUrl;
        private readonly string _prefsPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Streamy",
            "prefs.json");
        private bool _sidebarVisible = true;
        private string _region = "IN";
        private string _activeSection = "home";
        private string _activeSourceId;
        private string _watchlistFilter = "all";
        private string _currentPlayerUrl;
        private string _currentPlayerTitle;
        private string _activeVideoFrameId;
        private double _lastVideoPos;
        private double _lastVideoDuration;
        private bool _lastVideoPlaying;
        private bool _lastVideoMuted;
        private bool _lastVideoZoom;
        private bool _scrubberDragging;
        private bool _isFullscreen;
        private DateTime _lastDiagWriteUtc = DateTime.MinValue;
        private readonly string _diagnosticsPath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Streamy",
            "diagnostics.json");
        private WindowState _savedWindowState;
        private WindowStyle _savedWindowStyle;
        private ResizeMode _savedResizeMode;
        private List<CatalogItem> _popularMovies = new List<CatalogItem>();
        private List<CatalogItem> _popularShows = new List<CatalogItem>();
        private bool _catalogLoaded;
        private List<CatalogItem> _searchResults = new List<CatalogItem>();
        private string _lastSearchQuery = string.Empty;
        private UpdateCheckResult _latestUpdate;
        private bool _checkingUpdates;
        private bool _downloadingUpdate;
        private string _updateStatusText;

        public MainWindow(string[] startupArgs)
        {
            InitializeComponent();
            LoadPrefs();
            _ = RefreshAdGuardBundleAsync();
            _ = CheckForUpdatesAsync(userInitiated: false);
            App.EnableDarkTitleBar(this);
            ClampWindowToWorkArea();

            _backend.OpenPlayOnUrlAsync = url => Dispatcher.InvokeAsync(() => OpenStreamingUrlAsync(url)).Task.Unwrap();
            Closed += (s, e) => _backend.StopPlayOn();
            _library = new LibraryStore(_backend);
            _voice = new VoiceBridgeController(VoiceWebView);
            _party = new WatchPartyController(_backend, _voice);
            _sharedWatchlists = new SharedWatchlistController(_backend);
            _sharedWatchlists.Changed += () => Dispatcher.BeginInvoke(() =>
            {
                if (_activeSection == "watchlist") RenderWatchlist();
            });

            _backend.SessionChanged += () => Dispatcher.Invoke(() =>
            {
                _backend.StartPlayOn();
                UpdateAccountFooter();
                if (_backend.IsSignedIn)
                {
                    // A different account: its settings come from the account, not from the previous one's snapshot.
                    var accountId = CurrentAccountId;
                    if (accountId != null && !string.Equals(accountId, _settingsAccountId, StringComparison.Ordinal))
                    {
                        _library.ResetSyncedSettings();
                        _settingsAccountId = accountId;
                        SavePrefs();
                    }
                    _ = SyncAccountAsync();
                    _ = _party.RefreshSavedRoomsAsync();
                    _ = _sharedWatchlists.RefreshListsAsync();
                    // Waits behind onboarding when the account still needs setup; HideOnboarding joins it after.
                    TryJoinPendingParty();
                }
                UpdateOnboardingGate();
                UpdateLiveSports();
                if (_activeSection == "settings") RenderSettings();
            });

            _library.SettingsSynced += (snapshot) => Dispatcher.Invoke(() => ApplySyncedSettings(snapshot));

            _library.LibraryChanged += () => Dispatcher.Invoke(() =>
            {
                UpdateSidebarBadges();
                UpdateAccountFooter();
                if (_activeSection == "home") RenderHome();
                else if (_activeSection == "watchlist") RenderWatchlist();
                else if (_activeSection == "history") RenderHistory();
                UpdatePlayerWatchlistButton();
            });

            _party.StateChanged += () => Dispatcher.Invoke(UpdatePartyUi);
            _party.OpenMediaRequested += (url) => Dispatcher.Invoke(() => OpenStreamingUrl(url));
            _party.ApplyPlaybackRequested += (playing, pos, rate, forceSeek) => Dispatcher.Invoke(() => ApplyPartyPlayback(playing, pos, rate, forceSeek));

            BuildSourcesSidebar();
            UpdateAccountFooter();
            UpdateSidebarBadges();
            ShowSection("home");

            Loaded += async (s, e) =>
            {
                _backend.StartPlayOn();
                if (_backend.IsSignedIn)
                {
                    // Sessions from before settings sync: adopt the signed-in account without resetting its settings.
                    if (_settingsAccountId == null && CurrentAccountId != null)
                    {
                        _settingsAccountId = CurrentAccountId;
                        SavePrefs();
                    }
                    _ = SyncAccountAsync();
                }
                else
                {
                    UpdateOnboardingGate();
                }
                HandleIncomingArgs(startupArgs);
                await LoadDiscoverAsync();
            };
        }

        private void ClampWindowToWorkArea()
        {
            var area = SystemParameters.WorkArea;
            MaxWidth = area.Width + 16;
            MaxHeight = area.Height + 16;
            Width = Math.Min(1100, Math.Max(MinWidth, area.Width - 32));
            Height = Math.Min(680, Math.Max(MinHeight, area.Height - 32));
        }

        private void ToggleSidebar()
        {
            if (_isFullscreen) return;
            _sidebarVisible = !_sidebarVisible;
            SidebarPanel.Visibility = _sidebarVisible ? Visibility.Visible : Visibility.Collapsed;
            SidebarColumn.Width = new GridLength(_sidebarVisible ? SidebarWidth : 0);
        }

        private string _pendingPartyCode;

        public void HandleIncomingArgs(string[] args)
        {
            if (args == null) return;
            bool handled = false;
            foreach (var raw in args)
            {
                var uri = Routes.TryParseUri(raw);
                if (uri == null) continue;
                var scheme = uri.Scheme.ToLowerInvariant();
                var host = uri.Host.ToLowerInvariant();
                if (scheme == "streamy" && host == "auth" && uri.AbsolutePath.TrimEnd('/') == "/callback")
                {
                    handled = true;
                    _ = _backend.HandleAuthCallbackAsync(uri);
                }
                else
                {
                    string code = null;
                    if (scheme == "streamy" && host == "party")
                    {
                        code = uri.AbsolutePath.Trim('/').Split('/')[0];
                    }
                    else if ((scheme == "https" || scheme == "http") && host == "streamy.adityakinjawadekar.com")
                    {
                        var segs = uri.AbsolutePath.Trim('/').Split('/');
                        if (segs.Length >= 2 && string.Equals(segs[0], "party", StringComparison.OrdinalIgnoreCase))
                            code = segs[1];
                    }
                    if (!string.IsNullOrWhiteSpace(code))
                    {
                        handled = true;
                        code = code.Trim().ToUpperInvariant();
                        OpenPartyDrawer();
                        JoinCodeBox.Text = code;
                        if (_backend.IsSignedIn && !OnboardingActive)
                        {
                            _pendingPartyCode = null;
                            _ = _party.JoinPartyAsync(code);
                        }
                        else
                        {
                            _pendingPartyCode = code;
                        }
                    }
                }
            }
            if (handled)
            {
                if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
                Topmost = true;
                Activate();
                Topmost = false;
            }
        }

        // ============================================================
        // UI helpers (visual only)
        // ============================================================

        private const double SidebarWidth = 232;
        private const double PartyDrawerWidth = 320;

        private static readonly Dictionary<string, Color> ServiceTints = new Dictionary<string, Color>(StringComparer.OrdinalIgnoreCase)
        {
            { "netflix", Color.FromRgb(0xB2, 0x07, 0x10) },
            { "primevideo", Color.FromRgb(0x00, 0x6E, 0x96) },
            { "jiohotstar", Color.FromRgb(0x3B, 0x2A, 0x9E) },
            { "sonyliv", Color.FromRgb(0x8A, 0x5A, 0x12) },
            { "zee5", Color.FromRgb(0x6A, 0x22, 0xA8) },
            { "fancode", Color.FromRgb(0xB8, 0x45, 0x10) },
            { "youtube", Color.FromRgb(0xB0, 0x0F, 0x0F) },
        };

        private static readonly Dictionary<string, string> RegionNames = new Dictionary<string, string>
        {
            { "IN", "India" }, { "US", "the US" }, { "GB", "the UK" }, { "CA", "Canada" },
        };

        private static readonly Regex NotificationPrefix = new Regex(@"^\(\d+\)\s*", RegexOptions.Compiled);

        private Brush Res(string key) => (Brush)FindResource(key);

        private static bool MotionEnabled => SystemParameters.ClientAreaAnimation;

        // Strip the "(267) " unread badge that sites put in document titles and "Prime Video: " prefixes.
        private static string DisplayTitle(string raw)
        {
            var t = NotificationPrefix.Replace((raw ?? string.Empty).Trim(), string.Empty);
            if (t.StartsWith("Prime Video: ", StringComparison.OrdinalIgnoreCase)) t = t.Substring("Prime Video: ".Length);
            return string.IsNullOrWhiteSpace(t) ? "Untitled" : t;
        }

        private static ImageSource LoadImage(string url, int decodeWidth)
        {
            if (string.IsNullOrEmpty(url)) return null;
            try
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.UriSource = new Uri(url);
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                if (decodeWidth > 0) bmp.DecodePixelWidth = decodeWidth;
                bmp.EndInit();
                // Local files decode synchronously (OnLoad), so they can be frozen right away. Remote images are
                // still downloading here and must stay unfrozen until their download completes.
                if (bmp.UriSource.IsFile && bmp.CanFreeze) bmp.Freeze();
                return bmp;
            }
            catch { return null; }
        }

        // Decoded, frozen service icons keyed by icon file, so re-renders don't re-read them from disk per card.
        private static readonly Dictionary<string, ImageSource> ServiceIconCache = new Dictionary<string, ImageSource>(StringComparer.OrdinalIgnoreCase);

        private static ImageSource LoadServiceIcon(SourceDefinition src)
        {
            if (src == null || string.IsNullOrEmpty(src.IconFile)) return null;
            if (ServiceIconCache.TryGetValue(src.IconFile, out var cached)) return cached;
            var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "assets", "services", src.IconFile);
            var icon = File.Exists(path) ? LoadImage(path, 96) : null;
            ServiceIconCache[src.IconFile] = icon;
            return icon;
        }

        private static Color TintFor(string serviceId)
        {
            return serviceId != null && ServiceTints.TryGetValue(serviceId, out var c) ? c : Color.FromRgb(0x2A, 0x2D, 0x3A);
        }

        private static Brush PlaceholderBrush(string serviceId)
        {
            var c = TintFor(serviceId);
            var brush = new LinearGradientBrush(
                Color.FromArgb(0xFF, (byte)(c.R * 0.55), (byte)(c.G * 0.55), (byte)(c.B * 0.55)),
                Color.FromRgb(0x14, 0x15, 0x1B),
                new Point(0, 0), new Point(1, 1));
            brush.Freeze();
            return brush;
        }

        private static Color AvatarColor(string seed)
        {
            Color[] palette =
            {
                Color.FromRgb(0x2B, 0x6C, 0xFF), Color.FromRgb(0x7C, 0x3A, 0xED), Color.FromRgb(0xDB, 0x27, 0x77),
                Color.FromRgb(0x05, 0x96, 0x69), Color.FromRgb(0xD9, 0x77, 0x06), Color.FromRgb(0x08, 0x91, 0xB2),
            };
            int h = 0;
            foreach (var ch in seed ?? string.Empty) h = (h * 31 + ch) & 0x7FFFFFFF;
            return palette[h % palette.Length];
        }

        private static string Initials(string name)
        {
            var parts = (name ?? string.Empty).Split(new[] { ' ', '.', '@', '_' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0) return "?";
            if (parts.Length == 1) return parts[0].Substring(0, 1).ToUpperInvariant();
            return (parts[0].Substring(0, 1) + parts[1].Substring(0, 1)).ToUpperInvariant();
        }

        private TextBlock Glyph(string code, double size, Brush fg = null) => new TextBlock
        {
            Text = code,
            FontFamily = (FontFamily)FindResource("IconFont"),
            FontSize = size,
            Foreground = fg ?? Res("TextSecondary"),
            VerticalAlignment = VerticalAlignment.Center,
        };

        private Border MakeAvatar(string name, double size)
        {
            return new Border
            {
                Width = size,
                Height = size,
                CornerRadius = new CornerRadius(size / 2),
                Background = new SolidColorBrush(AvatarColor(name)),
                Child = new TextBlock
                {
                    Text = Initials(name),
                    FontSize = Math.Round(size * 0.42),
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
        }

        // Gentle hover lift for cards; replaced by a brightness change when animations are off.
        private static void AttachHoverLift(FrameworkElement target, Border frame, Border shadowHost)
        {
            var shift = new TranslateTransform();
            target.RenderTransform = shift;
            var idleBorder = frame.BorderBrush;
            var hoverBorder = new SolidColorBrush(Color.FromArgb(0x59, 0xFF, 0xFF, 0xFF));
            void Raise()
            {
                frame.BorderBrush = hoverBorder;
                if (MotionEnabled)
                {
                    shift.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(-4, TimeSpan.FromMilliseconds(160)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
                    shadowHost.Effect = new DropShadowEffect { BlurRadius = 22, ShadowDepth = 6, Opacity = 0.5, Color = Colors.Black };
                }
            }
            void Settle()
            {
                if (target.IsMouseOver || target.IsKeyboardFocused) return;
                frame.BorderBrush = idleBorder;
                if (MotionEnabled)
                {
                    shift.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(0, TimeSpan.FromMilliseconds(200)) { EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut } });
                }
                shadowHost.Effect = null;
            }
            target.MouseEnter += (s, e) => Raise();
            target.MouseLeave += (s, e) => Settle();
            target.GotKeyboardFocus += (s, e) => Raise();
            target.LostKeyboardFocus += (s, e) => Settle();
        }

        private static TextBlock MakeSubheading(string text) => new TextBlock
        {
            Text = text,
            FontFamily = (FontFamily)Application.Current.FindResource("DisplayFont"),
            FontSize = 17,
            FontWeight = FontWeights.SemiBold,
            Foreground = (Brush)Application.Current.FindResource("TextPrimary"),
            Margin = new Thickness(0, 0, 0, 12),
            VerticalAlignment = VerticalAlignment.Center,
        };

        // A horizontal shelf of cards. Vertical wheel keeps scrolling the page; Shift+wheel or the arrows move the shelf.
        private FrameworkElement MakeShelf(string title, IEnumerable<FrameworkElement> cards, string caption = null)
        {
            var root = new StackPanel { Margin = new Thickness(0, 0, 0, 30) };

            var header = new DockPanel { LastChildFill = true, Margin = new Thickness(0, 0, 0, 12) };
            var arrows = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var prev = new Button { Content = "", Style = (Style)FindResource("IconButton"), Width = 32, Height = 32, FontSize = 11, ToolTip = "Scroll left" };
            var next = new Button { Content = "", Style = (Style)FindResource("IconButton"), Width = 32, Height = 32, FontSize = 11, ToolTip = "Scroll right" };
            AutomationProperties.SetName(prev, "Scroll " + title + " left");
            AutomationProperties.SetName(next, "Scroll " + title + " right");
            arrows.Children.Add(prev);
            arrows.Children.Add(next);
            DockPanel.SetDock(arrows, Dock.Right);
            header.Children.Add(arrows);

            var titleRow = new StackPanel { Orientation = Orientation.Horizontal };
            var heading = MakeSubheading(title);
            heading.Margin = new Thickness(0);
            titleRow.Children.Add(heading);
            if (!string.IsNullOrEmpty(caption))
            {
                titleRow.Children.Add(new TextBlock { Text = caption, FontSize = 12.5, Foreground = Res("TextTertiary"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 2, 0, 0) });
            }
            header.Children.Add(titleRow);
            root.Children.Add(header);

            var row = new StackPanel { Orientation = Orientation.Horizontal };
            foreach (var c in cards) row.Children.Add(c);

            var scroller = new ScrollViewer
            {
                HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden,
                VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
                Focusable = false,
                Content = row,
                Padding = new Thickness(0, 6, 0, 6),
                Margin = new Thickness(0, -6, 0, -6),
            };
            scroller.PreviewMouseWheel += (s, e) =>
            {
                e.Handled = true;
                if (Keyboard.Modifiers == ModifierKeys.Shift) scroller.ScrollToHorizontalOffset(scroller.HorizontalOffset - e.Delta);
                else LibraryScrollView.ScrollToVerticalOffset(LibraryScrollView.VerticalOffset - e.Delta);
            };
            void UpdateArrows()
            {
                prev.IsEnabled = scroller.HorizontalOffset > 1;
                next.IsEnabled = scroller.HorizontalOffset < scroller.ScrollableWidth - 1;
                arrows.Visibility = scroller.ScrollableWidth > 1 ? Visibility.Visible : Visibility.Hidden;
            }
            scroller.ScrollChanged += (s, e) => UpdateArrows();
            prev.Click += (s, e) => scroller.ScrollToHorizontalOffset(Math.Max(0, scroller.HorizontalOffset - scroller.ViewportWidth * 0.85));
            next.Click += (s, e) => scroller.ScrollToHorizontalOffset(scroller.HorizontalOffset + scroller.ViewportWidth * 0.85);
            root.Children.Add(scroller);
            return root;
        }

        private FrameworkElement MakeEmptyState(string glyph, string title, string body, string actionLabel = null, Action action = null)
        {
            var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 56, 0, 24), MaxWidth = 380 };
            stack.Children.Add(new Border
            {
                Width = 56,
                Height = 56,
                CornerRadius = new CornerRadius(28),
                Background = Res("BgCard"),
                BorderBrush = Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 16),
                Child = new TextBlock { Text = glyph, FontFamily = (FontFamily)FindResource("IconFont"), FontSize = 22, Foreground = Res("TextSecondary"), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
            });
            stack.Children.Add(new TextBlock { Text = title, FontSize = 15, FontWeight = FontWeights.SemiBold, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 0, 0, 6) });
            stack.Children.Add(new TextBlock { Text = body, FontSize = 13, Foreground = Res("TextSecondary"), TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Center, LineHeight = 19 });
            if (!string.IsNullOrEmpty(actionLabel) && action != null)
            {
                var btn = new Button { Content = actionLabel, Style = (Style)FindResource("SecondaryButton"), HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 18, 0, 0) };
                btn.Click += (s, e) => action();
                stack.Children.Add(btn);
            }
            return stack;
        }

        // ============================================================
        // Sidebar
        // ============================================================

        private void BuildSourcesSidebar()
        {
            SourcesNavList.Children.Clear();
            var sources = VisibleSources();
            for (int i = 0; i < sources.Count; i++)
            {
                var src = sources[i];
                var idx = i + 1;
                var btn = new Button
                {
                    Style = (Style)FindResource("SidebarNavButton"),
                    CommandParameter = src.Id,
                    ToolTip = idx <= 9 ? "Open " + src.Name + " (Ctrl+" + idx + ")" : "Open " + src.Name,
                };
                AutomationProperties.SetName(btn, src.Name);

                var dock = new DockPanel { LastChildFill = true };
                var hint = new TextBlock
                {
                    Text = idx <= 9 ? "Ctrl " + idx : string.Empty,
                    FontSize = 10.5,
                    Foreground = Res("TextTertiary"),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                DockPanel.SetDock(hint, Dock.Right);
                dock.Children.Add(hint);

                var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var icon = LoadServiceIcon(src);
                if (icon != null)
                {
                    var iconHost = new Border
                    {
                        Width = 20,
                        Height = 20,
                        CornerRadius = new CornerRadius(5),
                        Margin = new Thickness(-1, 0, 9, 0),
                        Background = new ImageBrush(icon) { Stretch = Stretch.UniformToFill },
                    };
                    RenderOptions.SetBitmapScalingMode(iconHost, BitmapScalingMode.HighQuality);
                    row.Children.Add(iconHost);
                }
                row.Children.Add(new TextBlock { Text = src.Name, VerticalAlignment = VerticalAlignment.Center });
                dock.Children.Add(row);

                btn.Content = dock;
                btn.Click += (s, e) => OpenSource(src);
                SourcesNavList.Children.Add(btn);
            }
        }

        private void UpdateAccountFooter()
        {
            if (_backend.IsSignedIn && _backend.CurrentUser != null)
            {
                var name = !string.IsNullOrWhiteSpace(_backend.CurrentUser.Name)
                    ? _backend.CurrentUser.Name
                    : _backend.CurrentUser.Email;
                AccountNameText.Text = name;
                SyncStatusText.Text = _library.SyncStatus;
                AccountAvatarText.FontFamily = (FontFamily)FindResource("TextFont");
                AccountAvatarText.Text = Initials(name);
                // Same identity colour as the Settings avatar (MakeAvatar).
                AccountAvatar.Background = new SolidColorBrush(AvatarColor(name));
                AccountAvatar.BorderThickness = new Thickness(0);
                AccountAvatarText.Foreground = Brushes.White;
                AccountActionButton.Style = (Style)FindResource("IconButton");
                AccountActionButton.Width = 30;
                AccountActionButton.Height = 30;
                AccountActionButton.FontSize = 13;
                AccountActionButton.Content = "";
                AccountActionButton.ToolTip = "Sync now";
                AutomationProperties.SetName(AccountActionButton, "Sync now");
            }
            else
            {
                AccountNameText.Text = "Not signed in";
                SyncStatusText.Text = "Library stays on this PC";
                AccountAvatar.Background = Res("BgControl");
                AccountAvatar.BorderThickness = new Thickness(1);
                AccountAvatarText.Foreground = Res("TextSecondary");
                AccountAvatarText.FontFamily = (FontFamily)FindResource("IconFont");
                AccountAvatarText.Text = "";
                AccountActionButton.Style = (Style)FindResource("SecondaryButton");
                AccountActionButton.ClearValue(WidthProperty);
                AccountActionButton.ClearValue(HeightProperty);
                AccountActionButton.FontSize = 12;
                AccountActionButton.Content = "Sign in";
                AccountActionButton.ToolTip = "Sign in with Google to sync across devices";
                AutomationProperties.SetName(AccountActionButton, "Sign in");
            }
        }

        private void UpdateSidebarBadges()
        {
            int unwatched = _library.Watchlist.Count(w => !w.IsWatched);
            WatchlistCountText.Text = unwatched.ToString();
            WatchlistCountPill.Visibility = unwatched > 0 ? Visibility.Visible : Visibility.Collapsed;
        }

        private void HighlightNav()
        {
            NavHome.Tag = _activeSection == "home" ? "active" : null;
            NavSearch.Tag = _activeSection == "search" ? "active" : null;
            NavWatchlist.Tag = _activeSection == "watchlist" ? "active" : null;
            NavHistory.Tag = _activeSection == "history" ? "active" : null;
            NavSettings.Tag = _activeSection == "settings" ? "active" : null;

            foreach (var child in SourcesNavList.Children)
            {
                if (child is Button b && b.CommandParameter is string id)
                {
                    b.Tag = (_activeSection == "player" && _activeSourceId == id) ? "active" : null;
                }
            }
        }

        private void ShowSection(string section)
        {
            _activeSection = section;
            CloseDetailOverlay(restoreFocus: false);
            if (section == "player")
            {
                LibraryHost.Visibility = Visibility.Collapsed;
                PlayerContainer.Visibility = Visibility.Visible;
            }
            else
            {
                PlayerContainer.Visibility = Visibility.Collapsed;
                LibraryHost.Visibility = Visibility.Visible;
                LibraryHeaderTitle.Text = section == "home" ? "Home"
                    : section == "search" ? "Search"
                    : section == "watchlist" ? "Watchlist"
                    : section == "history" ? "History"
                    : "Settings";
                if (section == "home") RenderHome();
                else if (section == "search") RenderSearch();
                else if (section == "watchlist") RenderWatchlist();
                else if (section == "history") RenderHistory();
                else if (section == "settings") RenderSettings();
                LibraryScrollView.ScrollToTop();
            }
            HighlightNav();
        }

        private async Task LoadDiscoverAsync()
        {
            var moviesTask = _backend.FetchTmdbListAsync("discover/movie?language=en-US&sort_by=popularity.desc&watch_region=" + _region + "&page=1");
            var showsTask = _backend.FetchTmdbListAsync("discover/tv?language=en-US&sort_by=popularity.desc&watch_region=" + _region + "&page=1");
            await Task.WhenAll(moviesTask, showsTask);
            _popularMovies = moviesTask.Result;
            _popularShows = showsTask.Result;
            _catalogLoaded = true;
            if (_activeSection == "home") RenderHome();
        }

        // ============================================================
        // Home
        // ============================================================

        private void RenderHome()
        {
            var offset = LibraryScrollView.VerticalOffset;
            LibraryContent.Children.Clear();

            // Live Sports: only for signed-in accounts with it turned on and favorite teams picked.
            AddLiveSportsTray();

            if (_catalogLoaded)
            {
                var spotlight = _popularMovies.Concat(_popularShows).FirstOrDefault(i => !string.IsNullOrEmpty(i.BackdropUrl));
                if (spotlight != null) LibraryContent.Children.Add(MakeSpotlight(spotlight));
            }
            else
            {
                LibraryContent.Children.Add(new Border { Height = 300, CornerRadius = new CornerRadius(14), Background = Res("BgCard"), Margin = new Thickness(0, 0, 0, 32) });
            }

            var continuing = _library.History.Where(h => h.IsInProgress).Take(12).ToList();
            if (continuing.Count > 0)
            {
                LibraryContent.Children.Add(MakeShelf("Continue watching", continuing.Select(h => (FrameworkElement)MakeHistoryCard(h))));
            }

            var toWatch = _library.Watchlist.Where(w => !w.IsWatched).Take(20).ToList();
            if (toWatch.Count > 0)
            {
                LibraryContent.Children.Add(MakeShelf("From your Watchlist", toWatch.Select(w => (FrameworkElement)MakeWatchlistCard(w))));
            }

            if (!_catalogLoaded)
            {
                LibraryContent.Children.Add(MakeShelf("Popular movies", Enumerable.Range(0, 8).Select(_ => (FrameworkElement)MakeSkeletonCard())));
                return;
            }

            if (_popularMovies.Count == 0 && _popularShows.Count == 0)
            {
                LibraryContent.Children.Add(MakeEmptyState("", "Couldn't load popular titles",
                    "Check your internet connection, then try again. Your services in the sidebar still work.",
                    "Try again", async () => { _catalogLoaded = false; RenderHome(); await LoadDiscoverAsync(); }));
                return;
            }

            var where = RegionNames.TryGetValue(_region, out var rn) ? "in " + rn : null;
            if (_popularMovies.Count > 0)
            {
                LibraryContent.Children.Add(MakeShelf("Popular movies", _popularMovies.Select(i => (FrameworkElement)MakeCatalogCard(i)), where));
            }

            if (_popularShows.Count > 0)
            {
                LibraryContent.Children.Add(MakeShelf("Popular TV shows", _popularShows.Select(i => (FrameworkElement)MakeCatalogCard(i)), where));
            }

            LibraryScrollView.ScrollToVerticalOffset(offset);
        }

        // The signature element: the top title's backdrop as a cinematic spotlight.
        private FrameworkElement MakeSpotlight(CatalogItem item)
        {
            var host = new Grid { Height = 320, Margin = new Thickness(0, 0, 0, 34) };

            var backdrop = LoadImage(item.BackdropUrl, 1280);
            host.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(14),
                Background = backdrop != null
                    ? (Brush)new ImageBrush(backdrop) { Stretch = Stretch.UniformToFill, AlignmentY = AlignmentY.Top }
                    : PlaceholderBrush(item.ServiceId),
            });

            var sideScrim = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(1, 0) };
            sideScrim.GradientStops.Add(new GradientStop(Color.FromArgb(0xF2, 0x0B, 0x0C, 0x10), 0));
            sideScrim.GradientStops.Add(new GradientStop(Color.FromArgb(0xD8, 0x0B, 0x0C, 0x10), 0.42));
            sideScrim.GradientStops.Add(new GradientStop(Color.FromArgb(0x00, 0x0B, 0x0C, 0x10), 0.8));
            host.Children.Add(new Border { CornerRadius = new CornerRadius(14), Background = sideScrim });

            var bottomScrim = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
            bottomScrim.GradientStops.Add(new GradientStop(Color.FromArgb(0x00, 0x0B, 0x0C, 0x10), 0.55));
            bottomScrim.GradientStops.Add(new GradientStop(Color.FromArgb(0xCC, 0x0B, 0x0C, 0x10), 1));
            host.Children.Add(new Border { CornerRadius = new CornerRadius(14), Background = bottomScrim });

            host.Children.Add(new Border { CornerRadius = new CornerRadius(14), BorderBrush = new SolidColorBrush(Color.FromArgb(0x1A, 0xFF, 0xFF, 0xFF)), BorderThickness = new Thickness(1) });

            var copy = new StackPanel { VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(32, 0, 32, 30), MaxWidth = 480 };
            var eyebrow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 10) };
            eyebrow.Children.Add(new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(0x33, 0x0A, 0x84, 0xFF)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(0x66, 0x0A, 0x84, 0xFF)),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(9, 2, 9, 3),
                Child = new TextBlock
                {
                    Text = "Popular " + (RegionNames.TryGetValue(_region, out var rn) ? "in " + rn : "right now"),
                    FontSize = 11.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Res("AccentText"),
                },
            });
            copy.Children.Add(eyebrow);
            copy.Children.Add(new TextBlock
            {
                Text = item.Title,
                FontFamily = (FontFamily)FindResource("DisplayFont"),
                FontSize = 34,
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                TextWrapping = TextWrapping.Wrap,
                LineHeight = 38,
                Margin = new Thickness(0, 0, 0, 6),
            });
            var meta = new List<string>();
            if (!string.IsNullOrEmpty(item.Year)) meta.Add(item.Year);
            meta.Add(item.MediaType == "tv" ? "Series" : "Film");
            if (item.Rating > 0) meta.Add("★ " + item.Rating.ToString("0.0"));
            copy.Children.Add(new TextBlock { Text = string.Join("  ·  ", meta), FontSize = 12.5, Foreground = new SolidColorBrush(Color.FromRgb(0xC9, 0xCC, 0xD6)), Margin = new Thickness(0, 0, 0, 8) });
            if (!string.IsNullOrEmpty(item.Overview))
            {
                copy.Children.Add(new TextBlock
                {
                    Text = item.Overview,
                    FontSize = 13,
                    Foreground = new SolidColorBrush(Color.FromRgb(0xC9, 0xCC, 0xD6)),
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.WordEllipsis,
                    MaxHeight = 38,
                    LineHeight = 19,
                    Margin = new Thickness(0, 0, 0, 16),
                });
            }
            var actions = new StackPanel { Orientation = Orientation.Horizontal };
            var watch = new Button { Style = (Style)FindResource("PrimaryButton"), MinHeight = 36, Padding = new Thickness(16, 0, 18, 0) };
            var watchContent = new StackPanel { Orientation = Orientation.Horizontal };
            watchContent.Children.Add(Glyph("", 12, Brushes.White));
            watchContent.Children.Add(new TextBlock { Text = "Where to watch", Margin = new Thickness(8, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center });
            watch.Content = watchContent;
            watch.Click += (s, e) => _ = ShowTitleDetailAsync(item);
            actions.Children.Add(watch);
            actions.Children.Add(MakePlayOnButton(device => ResolveAndPlayOnAsync(item, device)));
            copy.Children.Add(actions);
            host.Children.Add(copy);
            return host;
        }

        // ============================================================
        // Search
        // ============================================================

        private bool _searching;

        private void RenderSearch()
        {
            LibraryContent.Children.Clear();

            var field = new Border
            {
                Background = Res("BgInput"),
                BorderBrush = Res("BorderStrong"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Height = 46,
                MaxWidth = 620,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Padding = new Thickness(14, 0, 6, 0),
                Margin = new Thickness(0, 4, 0, 24),
            };
            var fieldGrid = new Grid();
            fieldGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            fieldGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            fieldGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var icon = Glyph("", 15, Res("TextTertiary"));
            icon.Margin = new Thickness(0, 0, 10, 0);
            fieldGrid.Children.Add(icon);
            var box = new TextBox { Text = _lastSearchQuery, Style = (Style)FindResource("BareInput"), FontSize = 15 };
            AutomationProperties.SetName(box, "Search movies and TV shows");
            Grid.SetColumn(box, 1);
            fieldGrid.Children.Add(box);
            var placeholder = new TextBlock { Text = "Movies and TV shows", FontSize = 15, Foreground = Res("TextTertiary"), IsHitTestVisible = false, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, Margin = new Thickness(2, 0, 10, 0), Visibility = string.IsNullOrEmpty(_lastSearchQuery) ? Visibility.Visible : Visibility.Collapsed };
            Grid.SetColumn(placeholder, 1);
            fieldGrid.Children.Add(placeholder);
            box.TextChanged += (s, e) => placeholder.Visibility = string.IsNullOrEmpty(box.Text) ? Visibility.Visible : Visibility.Collapsed;
            var goBtn = new Button { Content = "Search", Style = (Style)FindResource("PrimaryButton"), MinHeight = 34, Margin = new Thickness(8, 0, 0, 0) };
            Grid.SetColumn(goBtn, 2);
            fieldGrid.Children.Add(goBtn);
            field.Child = fieldGrid;
            box.GotKeyboardFocus += (s, e) => field.BorderBrush = Res("AccentBrush");
            box.LostKeyboardFocus += (s, e) => field.BorderBrush = Res("BorderStrong");
            goBtn.Click += async (s, e) => await RunSearchAsync(box.Text);
            box.KeyDown += async (s, e) => { if (e.Key == Key.Enter) await RunSearchAsync(box.Text); };
            LibraryContent.Children.Add(field);
            Dispatcher.BeginInvoke(new Action(() => { box.Focus(); box.CaretIndex = box.Text.Length; }), System.Windows.Threading.DispatcherPriority.Input);

            if (!string.IsNullOrWhiteSpace(_lastSearchQuery))
            {
                var libraryMatches = new WrapPanel();
                var seenUrls = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (var item in _library.Watchlist.Where(item => (item.Title ?? "").IndexOf(_lastSearchQuery, StringComparison.OrdinalIgnoreCase) >= 0))
                    if (seenUrls.Add(item.Url)) libraryMatches.Children.Add(MakeWatchlistCard(item));
                foreach (var item in _library.History.Where(item => (item.Title ?? "").IndexOf(_lastSearchQuery, StringComparison.OrdinalIgnoreCase) >= 0))
                    if (seenUrls.Add(item.Url)) libraryMatches.Children.Add(MakeHistoryCard(item));
                if (libraryMatches.Children.Count > 0) LibraryContent.Children.Add(libraryMatches);
            }

            if (_searching)
            {
                var wrap = new WrapPanel();
                for (int i = 0; i < 10; i++) wrap.Children.Add(MakeSkeletonCard());
                LibraryContent.Children.Add(wrap);
            }
            else if (_searchResults.Count == 0)
            {
                LibraryContent.Children.Add(string.IsNullOrWhiteSpace(_lastSearchQuery)
                    ? MakeEmptyState("", "Find something to watch", "Search any movie or TV show to see which of your services streams it.")
                    : MakeEmptyState("", "No results for “" + _lastSearchQuery + "”", "Check the spelling, or try the original title."));
            }
            else
            {
                LibraryContent.Children.Add(new TextBlock
                {
                    Text = _searchResults.Count + (_searchResults.Count == 1 ? " result" : " results") + " for “" + _lastSearchQuery + "”",
                    FontSize = 12.5,
                    Foreground = Res("TextTertiary"),
                    Margin = new Thickness(0, 0, 0, 14),
                });
                var wrap = new WrapPanel();
                foreach (var item in _searchResults) wrap.Children.Add(MakeCatalogCard(item));
                LibraryContent.Children.Add(wrap);
            }
        }

        private async Task RunSearchAsync(string query)
        {
            _lastSearchQuery = (query ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(_lastSearchQuery)) return;
            _searching = true;
            ShowSection("search");
            try
            {
                _searchResults = await _backend.FetchTmdbListAsync("search/multi?language=en-US&query=" + Uri.EscapeDataString(_lastSearchQuery));
            }
            finally
            {
                _searching = false;
            }
            if (_activeSection == "search") RenderSearch();
        }

        // ============================================================
        // Watchlist
        // ============================================================

        private void RenderWatchlist()
        {
            LibraryContent.Children.Clear();
            _ = _library.RepairBrokenYouTubeWatchlistAsync();

            // Unified Personal + Shared Watchlists switcher bar (zero extra sidebar tabs).
            if (_backend.IsSignedIn || _sharedWatchlists.Watchlists.Count > 0)
            {
                var switcher = new WrapPanel { Margin = new Thickness(0, 0, 0, 12) };
                var personalBtn = new Button
                {
                    Content = "Personal  " + _library.Watchlist.Count(w => !w.IsWatched),
                    Style = (Style)FindResource("ChipButton"),
                    Tag = string.IsNullOrEmpty(_sharedWatchlists.SelectedWatchlistId) ? "active" : null,
                    Margin = new Thickness(0, 0, 8, 6),
                };
                personalBtn.Click += async (s, e) => await _sharedWatchlists.SelectWatchlistAsync(null);
                switcher.Children.Add(personalBtn);

                foreach (var wl in _sharedWatchlists.Watchlists)
                {
                    var targetId = wl.Id;
                    var prefix = wl.IsLive ? "● " : string.Empty;
                    var wlBtn = new Button
                    {
                        Content = prefix + wl.Name + "  " + wl.ToWatchCount,
                        Style = (Style)FindResource("ChipButton"),
                        Tag = _sharedWatchlists.SelectedWatchlistId == wl.Id ? "active" : null,
                        Margin = new Thickness(0, 0, 8, 6),
                    };
                    wlBtn.Click += async (s, e) => await _sharedWatchlists.SelectWatchlistAsync(targetId);
                    switcher.Children.Add(wlBtn);
                }

                if (_backend.IsSignedIn)
                {
                    var newBtn = new Button
                    {
                        Content = "+ New Shared",
                        Style = (Style)FindResource("ChipButton"),
                        Margin = new Thickness(0, 0, 8, 6),
                    };
                    newBtn.Click += async (s, e) =>
                    {
                        var name = PromptSimpleInput("New Shared Watchlist", "List name (e.g. Me & Bro):");
                        if (!string.IsNullOrWhiteSpace(name)) await _sharedWatchlists.CreateAsync(name);
                    };
                    switcher.Children.Add(newBtn);

                    var joinBtn = new Button
                    {
                        Content = "Join Code",
                        Style = (Style)FindResource("ChipButton"),
                        Margin = new Thickness(0, 0, 8, 6),
                    };
                    joinBtn.Click += async (s, e) =>
                    {
                        var code = PromptSimpleInput("Join Shared Watchlist", "Paste 6-character code or invite link:");
                        if (!string.IsNullOrWhiteSpace(code)) await _sharedWatchlists.JoinByCodeAsync(code);
                    };
                    switcher.Children.Add(joinBtn);
                }
                LibraryContent.Children.Add(switcher);
            }

            if (!string.IsNullOrWhiteSpace(_sharedWatchlists.LastError))
            {
                var errBar = new Border
                {
                    Background = Res("BgCard"),
                    BorderBrush = Res("DangerBrush"),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(8),
                    Padding = new Thickness(12, 8, 12, 8),
                    Margin = new Thickness(0, 0, 0, 12),
                    Child = new TextBlock { Text = _sharedWatchlists.LastError, Foreground = Res("DangerBrush"), TextWrapping = TextWrapping.Wrap },
                };
                LibraryContent.Children.Add(errBar);
            }

            if (_sharedWatchlists.SelectedWatchlist != null)
            {
                RenderSharedWatchlist(_sharedWatchlists.SelectedWatchlist);
                return;
            }

            int all = _library.Watchlist.Count;
            int unwatched = _library.Watchlist.Count(w => !w.IsWatched);
            var filters = new WrapPanel { Margin = new Thickness(0, 4, 0, 14) };
            filters.Children.Add(MakeFilterButton("All  " + all, "all"));
            filters.Children.Add(MakeFilterButton("To watch  " + unwatched, "unwatched"));
            filters.Children.Add(MakeFilterButton("Watched  " + (all - unwatched), "watched"));
            LibraryContent.Children.Add(filters);

            var items = _library.Watchlist.Where(w =>
                _watchlistFilter == "all" ||
                (_watchlistFilter == "unwatched" && !w.IsWatched) ||
                (_watchlistFilter == "watched" && w.IsWatched)).ToList();

            if (items.Count == 0)
            {
                LibraryContent.Children.Add(all == 0
                    ? MakeEmptyState("", "Your Watchlist is empty",
                        "Right-click any poster and choose Add to Watchlist, or press the bookmark button while a title is playing.",
                        "Browse popular titles", () => ShowSection("home"))
                    : MakeEmptyState("", _watchlistFilter == "watched" ? "Nothing marked as watched" : "You're all caught up",
                        _watchlistFilter == "watched" ? "Titles you mark as watched show up here." : "Everything on your Watchlist is marked as watched."));
            }
            else
            {
                var wrap = new WrapPanel();
                foreach (var w in items) wrap.Children.Add(MakeWatchlistCard(w));
                LibraryContent.Children.Add(wrap);
            }
        }

        private void RenderSharedWatchlist(SharedWatchlistSummary list)
        {
            var bar = new WrapPanel { Margin = new Thickness(0, 0, 0, 10) };
            bar.Children.Add(MakeFilterButton("To watch  " + list.ToWatchCount, "unwatched"));
            bar.Children.Add(MakeFilterButton("Watched  " + list.WatchedCount, "watched"));
            bar.Children.Add(MakeFilterButton("All", "all"));

            var shareBtn = new Button
            {
                Content = "Share (" + list.Code + ")",
                Style = (Style)FindResource("ChipButton"),
                Margin = new Thickness(8, 0, 8, 8),
            };
            shareBtn.Click += (s, e) =>
            {
                try { Clipboard.SetText(_sharedWatchlists.InviteUrl(list.Code)); } catch { }
                shareBtn.Content = "Link Copied!";
            };
            bar.Children.Add(shareBtn);

            var liveBtn = new Button
            {
                Content = list.IsLive ? "Join Live (" + list.LiveMemberCount + ")" : "Watch Together",
                Style = (Style)FindResource("ChipButton"),
                Tag = "active",
                Margin = new Thickness(0, 0, 8, 8),
            };
            liveBtn.Click += async (s, e) =>
            {
                OpenPartyDrawer();
                await _party.StartLiveWatchlistAsync(list.Id);
            };
            bar.Children.Add(liveBtn);

            var leaveBtn = new Button
            {
                Content = list.IsOwner ? "Delete List" : "Leave List",
                Style = (Style)FindResource("ChipButton"),
                Margin = new Thickness(0, 0, 8, 8),
            };
            leaveBtn.Click += async (s, e) => await _sharedWatchlists.LeaveOrDeleteAsync(list);
            bar.Children.Add(leaveBtn);

            LibraryContent.Children.Add(bar);

            // Always-visible inline quick-add bar (paste URL + Enter, or 1-click Paste & Add).
            var addRow = new DockPanel { Margin = new Thickness(0, 0, 0, 14), MaxWidth = 720, HorizontalAlignment = HorizontalAlignment.Left };
            var pasteAddBtn = new Button
            {
                Content = "Paste & Add",
                Style = (Style)FindResource("ChipButton"),
                Margin = new Thickness(8, 0, 0, 0),
            };
            DockPanel.SetDock(pasteAddBtn, Dock.Right);
            var addSubmitBtn = new Button
            {
                Content = "+ Add",
                Style = (Style)FindResource("ChipButton"),
                Tag = "active",
                Margin = new Thickness(8, 0, 0, 0),
            };
            DockPanel.SetDock(addSubmitBtn, Dock.Right);
            var urlBox = new TextBox
            {
                Width = 420,
                Padding = new Thickness(10, 6, 10, 6),
                Background = Res("BgInput"),
                Foreground = Res("TextPrimary"),
                BorderBrush = Res("BorderStrong"),
                CaretBrush = Res("TextPrimary"),
                ToolTip = "Paste a YouTube, Netflix, Prime, or any video link and press Enter",
            };
            async Task SubmitQuickUrl(string raw)
            {
                var u = (raw ?? string.Empty).Trim();
                if (string.IsNullOrWhiteSpace(u)) return;
                if (!u.Contains("://")) u = "https://" + u;
                var src = Routes.FindSource(u);
                urlBox.Text = string.Empty;
                await _sharedWatchlists.AddItemAsync(list.Id, string.Empty, u, src?.Id, null);
            }
            addSubmitBtn.Click += async (s, e) => await SubmitQuickUrl(urlBox.Text);
            pasteAddBtn.Click += async (s, e) =>
            {
                try
                {
                    if (Clipboard.ContainsText()) await SubmitQuickUrl(Clipboard.GetText());
                }
                catch { }
            };
            urlBox.KeyDown += async (s, e) =>
            {
                if (e.Key == Key.Enter)
                {
                    e.Handled = true;
                    await SubmitQuickUrl(urlBox.Text);
                }
            };
            addRow.Children.Add(pasteAddBtn);
            addRow.Children.Add(addSubmitBtn);
            addRow.Children.Add(urlBox);
            LibraryContent.Children.Add(addRow);

            var items = _sharedWatchlists.GetItems(list.Id, _watchlistFilter);
            if (items.Count == 0)
            {
                LibraryContent.Children.Add(MakeEmptyState("",
                    _watchlistFilter == "watched" ? "Nothing watched yet" : "No videos queued yet",
                    _watchlistFilter == "watched"
                        ? "Videos you finish together automatically appear here."
                        : "Share code " + list.Code + " or click + Add Link to start queueing videos together."));
                return;
            }
            var wrap = new WrapPanel();
            foreach (var item in items)
            {
                var src = Routes.FindSourceById(item.Service) ?? Routes.FindSource(item.MediaUrl);
                var sub = (src?.Name ?? item.Service ?? "Video") + (item.IsWatched ? "  ·  Watched" : "  ·  " + item.AddedByName);
                var art = SharedWatchlistController.SanitizePosterUrl(item.PosterUrl, item.MediaUrl);
                var card = MakeWideCardBase(DisplayTitle(item.Title), sub, art, 0, src);
                card.Click += async (s, e) =>
                {
                    OpenPartyDrawer();
                    await _party.StartLiveWatchlistAsync(list.Id, item.Id);
                };
                if (item.IsWatched && card.Content is StackPanel st && st.Children.Count > 0) st.Children[0].Opacity = 0.6;

                var menu = new ContextMenu();
                var watchTogether = new MenuItem { Header = "Watch Together" };
                watchTogether.Click += async (s, e) => { OpenPartyDrawer(); await _party.StartLiveWatchlistAsync(list.Id, item.Id); };
                menu.Items.Add(watchTogether);

                var openSolo = new MenuItem { Header = "Open Solo" };
                openSolo.Click += (s, e) => OpenStreamingUrl(item.MediaUrl);
                menu.Items.Add(openSolo);

                if (!item.IsWatched)
                {
                    var top = new MenuItem { Header = "Move to Top" };
                    top.Click += async (s, e) => await _sharedWatchlists.MoveToTopAsync(list.Id, item.Id);
                    menu.Items.Add(top);
                }

                var toggle = new MenuItem { Header = item.IsWatched ? "Mark as To Watch" : "Mark as Watched" };
                toggle.Click += async (s, e) => await _sharedWatchlists.SetWatchedAsync(list.Id, item.Id, !item.IsWatched);
                menu.Items.Add(toggle);

                menu.Items.Add(new Separator());
                var rem = new MenuItem { Header = "Remove from List", Foreground = Res("DangerBrush") };
                rem.Click += async (s, e) => await _sharedWatchlists.RemoveItemAsync(list.Id, item.Id);
                menu.Items.Add(rem);

                card.ContextMenu = menu;
                AttachPlayOn(card, item.Title, item.MediaUrl);
                wrap.Children.Add(card);
            }
            LibraryContent.Children.Add(wrap);
        }

        private string PromptSimpleInput(string title, string prompt)
        {
            var dlg = new Window
            {
                Title = title,
                Width = 420,
                Height = 175,
                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                Owner = this,
                ResizeMode = ResizeMode.NoResize,
                Background = Res("BgCard"),
                Foreground = Res("TextPrimary"),
            };
            var root = new StackPanel { Margin = new Thickness(16) };
            root.Children.Add(new TextBlock { Text = prompt, Foreground = Res("TextPrimary"), Margin = new Thickness(0, 0, 0, 8) });
            var box = new TextBox
            {
                Margin = new Thickness(0, 0, 0, 14),
                Padding = new Thickness(8, 6, 8, 6),
                Background = Res("BgInput"),
                Foreground = Res("TextPrimary"),
                BorderBrush = Res("BorderStrong"),
                CaretBrush = Res("TextPrimary"),
            };
            root.Children.Add(box);
            var btns = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
            var ok = new Button { Content = "OK", IsDefault = true, Style = (Style)FindResource("ChipButton"), Tag = "active", Padding = new Thickness(16, 6, 16, 6), Margin = new Thickness(8, 0, 0, 0) };
            var cancel = new Button { Content = "Cancel", IsCancel = true, Style = (Style)FindResource("ChipButton"), Padding = new Thickness(14, 6, 14, 6) };
            ok.Click += (s, e) => { dlg.DialogResult = true; dlg.Close(); };
            btns.Children.Add(cancel);
            btns.Children.Add(ok);
            root.Children.Add(btns);
            dlg.Content = root;
            box.Focus();
            return dlg.ShowDialog() == true ? box.Text : null;
        }

        private Button MakeFilterButton(string label, string key)
        {
            var btn = new Button
            {
                Content = label,
                Style = (Style)FindResource("ChipButton"),
                Tag = _watchlistFilter == key ? "active" : null,
                Margin = new Thickness(0, 0, 8, 8),
            };
            btn.Click += (s, e) => { _watchlistFilter = key; RenderWatchlist(); };
            return btn;
        }

        // ============================================================
        // History
        // ============================================================

        private void RenderHistory()
        {
            LibraryContent.Children.Clear();

            if (_library.History.Count == 0)
            {
                LibraryContent.Children.Add(MakeEmptyState("", "Nothing watched yet",
                    "Play something from any service in the sidebar and your progress will appear here.",
                    "Go to Home", () => ShowSection("home")));
                return;
            }

            var inProgress = _library.History.Where(h => h.IsInProgress).ToList();
            if (inProgress.Count > 0)
            {
                LibraryContent.Children.Add(MakeSubheading("In progress"));
                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 18) };
                foreach (var h in inProgress) wrap.Children.Add(MakeHistoryCard(h));
                LibraryContent.Children.Add(wrap);
            }

            var rest = _library.History.Where(h => !h.IsInProgress)
                .GroupBy(h => h.UpdatedAt.ToLocalTime().Date)
                .OrderByDescending(g => g.Key);
            foreach (var day in rest)
            {
                var today = DateTime.Now.Date;
                var label = day.Key == today ? "Today"
                    : day.Key == today.AddDays(-1) ? "Yesterday"
                    : day.Key.Year == today.Year ? day.Key.ToString("dddd, d MMMM")
                    : day.Key.ToString("d MMMM yyyy");
                LibraryContent.Children.Add(MakeSubheading(label));
                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 18) };
                foreach (var h in day) wrap.Children.Add(MakeHistoryCard(h));
                LibraryContent.Children.Add(wrap);
            }
        }

        // ============================================================
        // Settings
        // ============================================================

        private FrameworkElement MakeSettingsGroup(string title, params FrameworkElement[] rows)
        {
            var stack = new StackPanel { Margin = new Thickness(0, 0, 0, 26) };
            stack.Children.Add(new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = Res("TextSecondary"), Margin = new Thickness(2, 0, 0, 8) });
            var card = new Border
            {
                Background = Res("BgCard"),
                BorderBrush = Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
            };
            var inner = new StackPanel();
            for (int i = 0; i < rows.Length; i++)
            {
                if (i > 0) inner.Children.Add(new Border { Height = 1, Background = Res("BorderSubtle"), Margin = new Thickness(16, 0, 0, 0) });
                inner.Children.Add(rows[i]);
            }
            card.Child = inner;
            stack.Children.Add(card);
            return stack;
        }

        private FrameworkElement MakeSettingsRow(string glyph, string title, string description, FrameworkElement trailing, FrameworkElement leading = null)
        {
            var grid = new Grid { Margin = new Thickness(16, 14, 16, 14), MinHeight = 36 };
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            FrameworkElement lead = leading;
            if (lead == null && glyph != null)
            {
                lead = Glyph(glyph, 17, Res("TextSecondary"));
                ((TextBlock)lead).Width = 22;
            }
            if (lead != null)
            {
                lead.Margin = new Thickness(0, 0, 14, 0);
                lead.VerticalAlignment = VerticalAlignment.Center;
                grid.Children.Add(lead);
            }

            var text = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            text.Children.Add(new TextBlock { Text = title, FontSize = 13.5, Foreground = Res("TextPrimary"), TextTrimming = TextTrimming.CharacterEllipsis });
            if (!string.IsNullOrEmpty(description))
            {
                text.Children.Add(new TextBlock { Text = description, FontSize = 12, Foreground = Res("TextSecondary"), TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 2, 0, 0), LineHeight = 17 });
            }
            Grid.SetColumn(text, 1);
            grid.Children.Add(text);

            if (trailing != null)
            {
                trailing.VerticalAlignment = VerticalAlignment.Center;
                trailing.HorizontalAlignment = HorizontalAlignment.Left;
                Grid.SetColumn(trailing, 2);
                grid.Children.Add(trailing);
                grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

                // When the row's real width can't fit the trailing control beside ~220 DIP of text, the control
                // drops below the text instead of squeezing it. Decided per row, so a small toggle stays inline
                // while wider button groups stack.
                void Arrange(double width)
                {
                    trailing.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                    double trailW = trailing.DesiredSize.Width - trailing.Margin.Left - trailing.Margin.Right;
                    double leadW = lead != null ? lead.DesiredSize.Width : 0;
                    bool stack = width - leadW - trailW - 16 < 220;
                    Grid.SetRow(trailing, stack ? 1 : 0);
                    Grid.SetColumn(trailing, stack ? 1 : 2);
                    trailing.Margin = stack ? new Thickness(0, 10, 0, 0) : new Thickness(16, 0, 0, 0);
                }
                Arrange(double.MaxValue);
                grid.SizeChanged += (s, e) => { if (e.WidthChanged) Arrange(e.NewSize.Width); };
            }
            return grid;
        }

        private FrameworkElement MakeShortcutRow(string action, params string[] keys)
        {
            var dock = new DockPanel { LastChildFill = true, Margin = new Thickness(16, 10, 16, 10) };
            var keysPanel = new StackPanel { Orientation = Orientation.Horizontal };
            for (int i = 0; i < keys.Length; i++)
            {
                if (i > 0) keysPanel.Children.Add(new TextBlock { Text = "or", FontSize = 11.5, Foreground = Res("TextTertiary"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 6, 0) });
                foreach (var part in keys[i].Split('+'))
                {
                    keysPanel.Children.Add(new Border
                    {
                        Background = Res("BgControl"),
                        BorderBrush = Res("BorderStrong"),
                        BorderThickness = new Thickness(1, 1, 1, 2),
                        CornerRadius = new CornerRadius(4),
                        Padding = new Thickness(6, 1, 6, 1),
                        Margin = new Thickness(0, 0, 3, 0),
                        MinWidth = 22,
                        Child = new TextBlock { Text = part, FontSize = 11.5, Foreground = Res("TextPrimary"), HorizontalAlignment = HorizontalAlignment.Center },
                    });
                }
            }
            DockPanel.SetDock(keysPanel, Dock.Right);
            dock.Children.Add(keysPanel);
            dock.Children.Add(new TextBlock { Text = action, FontSize = 13, Foreground = Res("TextPrimary"), VerticalAlignment = VerticalAlignment.Center });
            return dock;
        }

        private void RenderSettings()
        {
            LibraryContent.Children.Clear();
            // The page stretches to the real available width (capped at 760 by pageHost below, anchored left) so
            // settings rows measure the space they actually have rather than their own content width.
            var page = new StackPanel { HorizontalAlignment = HorizontalAlignment.Stretch, Margin = new Thickness(0, 4, 0, 0) };

            // Account
            FrameworkElement accountRow;
            if (_backend.IsSignedIn)
            {
                var name = _backend.CurrentUser?.Name;
                var email = _backend.CurrentUser?.Email;
                var btns = new WrapPanel();
                var syncBtn = new Button { Content = "Sync now", Style = (Style)FindResource("SecondaryButton"), Margin = new Thickness(0, 3, 8, 3) };
                syncBtn.Click += async (s, e) => await _library.SyncNowAsync(resetCursor: true);
                var outBtn = new Button { Content = "Sign out", Style = (Style)FindResource("GhostButton"), Margin = new Thickness(0, 3, 0, 3) };
                outBtn.Click += (s, e) => _backend.SignOut();
                btns.Children.Add(syncBtn);
                btns.Children.Add(outBtn);
                accountRow = MakeSettingsRow(null,
                    string.IsNullOrWhiteSpace(name) ? email : name,
                    (string.IsNullOrWhiteSpace(name) ? string.Empty : email + "  ·  ") + _library.SyncStatus,
                    btns,
                    MakeAvatar(string.IsNullOrWhiteSpace(name) ? email : name, 36));
            }
            else
            {
                var inBtn = new Button { Content = "Sign in with Google", Style = (Style)FindResource("PrimaryButton") };
                inBtn.Click += async (s, e) =>
                {
                    var err = await StartSignInAsync();
                    if (!string.IsNullOrEmpty(err)) MessageBox.Show(err, "Streamy Sign-In", MessageBoxButton.OK, MessageBoxImage.Warning);
                };
                accountRow = MakeSettingsRow("", "Not signed in",
                    "Sign in to sync your Watchlist, History, and Watch Parties with Mac, iPhone, and the web.", inBtn);
            }
            page.Children.Add(MakeSettingsGroup("Account", accountRow));

            // Playback
            var adToggle = new CheckBox { Style = (Style)FindResource("ToggleSwitch"), IsChecked = _adGuardEnabled };
            AutomationProperties.SetName(adToggle, "Block ads in the player");
            adToggle.Checked += async (s, e) => await SetAdGuardEnabledAsync(true);
            adToggle.Unchecked += async (s, e) => await SetAdGuardEnabledAsync(false);
            page.Children.Add(MakeSettingsGroup("Playback",
                MakeSettingsRow("\uEA18", "Block ads in the player", "Uses AdGuard filters on streaming pages. Turn off if a service won't load.", adToggle)));

            // Discovery
            var regionRow = new WrapPanel();
            var regionCodes = RegionNames.Keys.ToList();
            if (!regionCodes.Contains(_region)) regionCodes.Add(_region);
            foreach (var r in regionCodes)
            {
                var code = r;
                var rb = new Button
                {
                    Content = code,
                    Style = (Style)FindResource("ChipButton"),
                    Tag = _region == code ? "active" : null,
                    Margin = new Thickness(0, 3, 6, 3),
                    Padding = new Thickness(12, 0, 12, 0),
                    ToolTip = "Show what's streaming in " + (RegionNames.TryGetValue(code, out var full) ? full : RegionDisplayName(code)),
                };
                AutomationProperties.SetName(rb, RegionDisplayName(code));
                rb.Click += (s, e) => { SetRegion(code); RenderSettings(); };
                regionRow.Children.Add(rb);
            }

            // Streaming services: which ones appear in the sidebar and on Ctrl+1…N. At least one stays on.
            var visibleIds = new HashSet<string>(VisibleSources().Select(v => v.Id), StringComparer.OrdinalIgnoreCase);
            var servicesRow = new WrapPanel();
            foreach (var source in OrderedSources())
            {
                var src = source;
                var on = visibleIds.Contains(src.Id);
                var chipContent = new StackPanel { Orientation = Orientation.Horizontal };
                var chipIcon = LoadServiceIcon(src);
                if (chipIcon != null)
                {
                    var chipIconHost = new Border
                    {
                        Width = 16,
                        Height = 16,
                        CornerRadius = new CornerRadius(4),
                        Margin = new Thickness(0, 0, 7, 0),
                        Background = new ImageBrush(chipIcon) { Stretch = Stretch.UniformToFill },
                    };
                    RenderOptions.SetBitmapScalingMode(chipIconHost, BitmapScalingMode.HighQuality);
                    chipContent.Children.Add(chipIconHost);
                }
                chipContent.Children.Add(new TextBlock { Text = src.Name, VerticalAlignment = VerticalAlignment.Center });
                var chip = new Button
                {
                    Content = chipContent,
                    Style = (Style)FindResource("ChipButton"),
                    Tag = on ? "active" : null,
                    Margin = new Thickness(0, 3, 6, 3),
                    Padding = new Thickness(chipIcon != null ? 8 : 12, 0, 12, 0),
                    ToolTip = on ? (visibleIds.Count <= 1 ? "Keep at least one service" : "Hide " + src.Name + " from the sidebar") : "Show " + src.Name + " in the sidebar",
                };
                AutomationProperties.SetName(chip, src.Name);
                AutomationProperties.SetItemStatus(chip, on ? "Shown" : "Hidden");
                chip.Click += (s, e) => { ToggleVisibleService(src.Id); RenderSettings(); };
                servicesRow.Children.Add(chip);
            }

            var retakeBtn = new Button { Content = "Retake Onboarding…", Style = (Style)FindResource("SecondaryButton"), Padding = new Thickness(14, 7, 14, 7) };
            retakeBtn.Click += (s, e) => RetakeOnboarding();

            var discoveryRows = new List<FrameworkElement>
            {
                MakeSettingsRow("\uE909", "Streaming region", "Popular titles and where-to-watch links follow this region.", regionRow),
                MakeSettingsRow("\uE7F4", "Streaming services", "Choose the services shown in the sidebar. Streamy searches across the ones you pick.", servicesRow),
            };
            // Live sports scores are an account feature, like on the web.
            if (_backend.IsSignedIn) discoveryRows.Add(MakeLiveSportsSettingsRow());
            discoveryRows.Add(MakeSettingsRow("\uE72C", "Onboarding", "Choose your services and country again, step by step.", retakeBtn));
            page.Children.Add(MakeSettingsGroup("Discovery", discoveryRows.ToArray()));

            // Updates
            var currentVer = AppUpdater.CurrentVersionString;
            string updateSub;
            if (!string.IsNullOrEmpty(_updateStatusText))
            {
                updateSub = _updateStatusText;
            }
            else if (_latestUpdate != null && _latestUpdate.IsUpdateAvailable)
            {
                updateSub = "Streamy " + _latestUpdate.LatestVersion + " is available (installed: " + currentVer + ").";
            }
            else
            {
                updateSub = "Installed version: " + currentVer + ".";
            }

            var updateBtn = new Button
            {
                Content = _downloadingUpdate
                    ? "Downloading…"
                    : (_checkingUpdates
                        ? "Checking…"
                        : (_latestUpdate != null && _latestUpdate.IsUpdateAvailable
                            ? "Update to " + _latestUpdate.LatestVersion
                            : "Check for Updates")),
                Style = (Style)FindResource(_latestUpdate != null && _latestUpdate.IsUpdateAvailable ? "PrimaryButton" : "SecondaryButton"),
                Padding = new Thickness(14, 7, 14, 7),
                IsEnabled = !_checkingUpdates && !_downloadingUpdate,
            };
            updateBtn.Click += async (s, e) =>
            {
                if (_latestUpdate != null && _latestUpdate.IsUpdateAvailable)
                    await InstallUpdateAsync();
                else
                    await CheckForUpdatesAsync(userInitiated: true);
            };
            page.Children.Add(MakeSettingsGroup("Updates",
                MakeSettingsRow("\uE777", "App updates", updateSub, updateBtn)));

            // Shortcuts
            page.Children.Add(MakeSettingsGroup("Keyboard shortcuts",
                MakeShortcutRow("Search", "Ctrl+K"),
                MakeShortcutRow("Show or hide the sidebar", "Ctrl+S", "Ctrl+\\"),
                MakeShortcutRow("Open a service", VisibleSources().Count > 1 ? "Ctrl+1…" + Math.Min(9, VisibleSources().Count) : "Ctrl+1"),
                MakeShortcutRow("Play or pause", "Ctrl+Alt+P"),
                MakeShortcutRow("Skip back or forward 10 seconds", "Ctrl+Alt+←", "Ctrl+Alt+→"),
                MakeShortcutRow("Exit full screen or close a sheet", "Esc")));

            var version = typeof(MainWindow).Assembly.GetName().Version;
            page.Children.Add(new TextBlock
            {
                Text = "Streamy for Windows " + version.Major + "." + version.Minor + "." + version.Build + "  ·  Plays protected streams with Microsoft Edge WebView2",
                Foreground = Res("TextTertiary"),
                FontSize = 11.5,
                Margin = new Thickness(2, 0, 0, 0),
            });

            var pageHost = new Grid();
            pageHost.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MaxWidth = 760 });
            pageHost.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            pageHost.Children.Add(page);
            LibraryContent.Children.Add(pageHost);
        }

        // ============================================================
        // Cards
        // ============================================================

        private Button MakeCatalogCard(CatalogItem item)
        {
            var meta = item.Year;
            if (item.Rating > 0) meta = (string.IsNullOrEmpty(meta) ? string.Empty : meta + "  ·  ") + "★ " + item.Rating.ToString("0.0");
            var card = MakePosterCardBase(item.Title, meta, item.PosterUrl, 0, item.ServiceId);
            card.Click += (s, e) => _ = ShowTitleDetailAsync(item);

            var menu = new ContextMenu();
            var openItem = new MenuItem { Header = "Where to watch" };
            openItem.Click += (s, e) => _ = ShowTitleDetailAsync(item);
            menu.Items.Add(openItem);

            var tmdbUrl = "https://www.themoviedb.org/" + item.MediaType + "/" + item.TmdbId;
            var addWl = new MenuItem { Header = "Add to Watchlist" };
            addWl.Click += (s, e) => _library.AddToWatchlist(item.Title, item.ServiceId ?? "netflix", item.DirectUrl ?? tmdbUrl, item.PosterUrl);
            menu.Items.Add(addWl);

            card.ContextMenu = menu;
            AttachPlayOn(card, device => ResolveAndPlayOnAsync(item, device));
            return card;
        }

        private Button MakeWatchlistCard(WatchlistItem item)
        {
            var src = Routes.FindSourceById(item.Service) ?? Routes.FindSource(item.Url);
            var sub = (src?.Name ?? item.Service) + (item.IsWatched ? "  ·  Watched" : string.Empty);
            var art = SharedWatchlistController.SanitizePosterUrl(item.Artwork, item.Url);
            var card = (src?.Id == "youtube" || item.Service == "youtube")
                ? MakeWideCardBase(DisplayTitle(item.Title), sub, art, 0, src)
                : MakePosterCardBase(DisplayTitle(item.Title), sub, art, 0, src?.Id ?? item.Service);
            card.Click += (s, e) => OpenStreamingUrl(item.Url);
            // Dim only the artwork so the title and "Watched" text keep 4.5:1 contrast.
            if (item.IsWatched && card.Content is StackPanel watchedStack && watchedStack.Children.Count > 0) watchedStack.Children[0].Opacity = 0.6;

            var menu = new ContextMenu();
            var play = new MenuItem { Header = "Play in Streamy" };
            play.Click += (s, e) => OpenStreamingUrl(item.Url);
            menu.Items.Add(play);

            if (_party.IsInParty)
            {
                var addQueueItem = new MenuItem { Header = "Add to Party Queue" };
                addQueueItem.Click += async (s, e) =>
                {
                    OpenPartyDrawer();
                    await _party.AddToQueueAsync(_party.Code, item.Title, item.Url, item.Service, item.Artwork, playNow: false);
                };
                menu.Items.Add(addQueueItem);

                var playPartyItem = new MenuItem { Header = "Play Now in Party" };
                playPartyItem.Click += async (s, e) =>
                {
                    OpenPartyDrawer();
                    await _party.AddToQueueAsync(_party.Code, item.Title, item.Url, item.Service, item.Artwork, playNow: true);
                };
                menu.Items.Add(playPartyItem);
            }
            else
            {
                foreach (var room in _party.SavedRooms.Take(3))
                {
                    var targetCode = room.Code;
                    var addSaved = new MenuItem { Header = "Add to " + room.Name };
                    addSaved.Click += async (s, e) =>
                    {
                        OpenPartyDrawer();
                        await _party.AddToQueueAsync(targetCode, item.Title, item.Url, item.Service, item.Artwork, playNow: false);
                    };
                    menu.Items.Add(addSaved);
                }

                var partyItem = new MenuItem { Header = "Start a Watch Party" };
                partyItem.Click += async (s, e) =>
                {
                    OpenStreamingUrl(item.Url);
                    OpenPartyDrawer();
                    await _party.CreatePartyAsync(item.Title, item.Url, item.Service, 0, false, item.Title);
                };
                menu.Items.Add(partyItem);
            }

            if (_sharedWatchlists.Watchlists.Count > 0)
            {
                var copyShared = new MenuItem { Header = "Copy to Shared Watchlist" };
                foreach (var wl in _sharedWatchlists.Watchlists)
                {
                    var wlId = wl.Id;
                    var mi = new MenuItem { Header = wl.Name };
                    mi.Click += async (s, e) => await _sharedWatchlists.AddItemAsync(wlId, item.Title, item.Url, item.Service, item.Artwork);
                    copyShared.Items.Add(mi);
                }
                menu.Items.Add(copyShared);
            }

            var toggleWatched = new MenuItem { Header = item.IsWatched ? "Mark as unwatched" : "Mark as watched" };
            toggleWatched.Click += (s, e) => _library.ToggleWatched(item.Id);
            menu.Items.Add(toggleWatched);

            var copy = new MenuItem { Header = "Copy link" };
            copy.Click += (s, e) => { try { Clipboard.SetText(item.Url); } catch { } };
            menu.Items.Add(copy);

            menu.Items.Add(new Separator());
            var remove = new MenuItem { Header = "Remove from Watchlist", Foreground = Res("DangerBrush") };
            remove.Click += (s, e) => _library.RemoveFromWatchlist(item.Id);
            menu.Items.Add(remove);

            card.ContextMenu = menu;
            AttachPlayOn(card, item.Title, item.Url);
            return card;
        }

        // History items are mostly episodes and videos, so they get wide 16:9 tiles like the Mac app.
        private Button MakeHistoryCard(HistoryItem item)
        {
            var src = Routes.FindSourceById(item.Service) ?? Routes.FindSource(item.Url);
            var serviceName = src?.Name ?? item.Service;
            string sub = serviceName;
            if (item.IsInProgress && item.Duration > item.Position)
            {
                var left = TimeSpan.FromSeconds(item.Duration - item.Position);
                sub += "  ·  " + (left.TotalHours >= 1 ? (int)left.TotalHours + " h " + left.Minutes + " min left" : Math.Max(1, (int)Math.Round(left.TotalMinutes)) + " min left");
            }
            var card = MakeWideCardBase(DisplayTitle(Routes.CleanTitle(item.Title, src)), sub, item.Artwork, item.Progress, src);
            card.Click += (s, e) => OpenStreamingUrl(item.Url);

            var menu = new ContextMenu();
            var resume = new MenuItem { Header = item.IsInProgress ? "Resume in Streamy" : "Play in Streamy" };
            resume.Click += (s, e) => OpenStreamingUrl(item.Url);
            menu.Items.Add(resume);

            var addWl = new MenuItem { Header = "Add to Watchlist" };
            addWl.Click += (s, e) => _library.AddToWatchlist(item.Title, item.Service, item.Url, item.Artwork);
            menu.Items.Add(addWl);

            menu.Items.Add(new Separator());
            var remove = new MenuItem { Header = "Remove from History", Foreground = Res("DangerBrush") };
            remove.Click += (s, e) => _library.RemoveHistory(item.Id);
            menu.Items.Add(remove);

            card.ContextMenu = menu;
            AttachPlayOn(card, item.Title, item.Url);
            return card;
        }

        private Button MakePosterCardBase(string title, string subtitle, string imageUrl, double progress, string serviceId = null)
            => MakeMediaCard(title, subtitle, imageUrl, progress, serviceId, wide: false);

        private Button MakeWideCardBase(string title, string subtitle, string imageUrl, double progress, SourceDefinition src)
            => MakeMediaCard(title, subtitle, imageUrl, progress, src?.Id, wide: true);

        // Artwork is layered: a service-tinted placeholder with the service logo sits underneath, the image
        // (if any) paints over it once downloaded, and a hairline frame sits on top. Slow or failed images
        // therefore still look intentional.
        private Button MakeMediaCard(string title, string subtitle, string imageUrl, double progress, string serviceId, bool wide)
        {
            double w = wide ? 256 : 148, h = wide ? 144 : 222;
            var card = new Button
            {
                Width = w,
                Margin = new Thickness(0, 0, 16, 18),
                Style = (Style)FindResource("CardButton"),
                Cursor = Cursors.Hand,
                ToolTip = title,
            };
            ToolTipService.SetInitialShowDelay(card, 900);
            AutomationProperties.SetName(card, title);

            var src = Routes.FindSourceById(serviceId);
            var logo = LoadServiceIcon(src);
            var img = LoadImage(imageUrl, wide ? 520 : 300);

            var artGrid = new Grid { Height = h };
            var placeholder = new Border { CornerRadius = new CornerRadius(8), Background = PlaceholderBrush(serviceId) };
            artGrid.Children.Add(placeholder);

            double logoSize = wide ? 40 : 34;
            artGrid.Children.Add(logo != null
                ? (UIElement)new Border
                {
                    Width = logoSize,
                    Height = logoSize,
                    CornerRadius = new CornerRadius(logoSize * 0.22),
                    Background = new ImageBrush(logo),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                }
                : new TextBlock
                {
                    Text = "",
                    FontFamily = (FontFamily)FindResource("IconFont"),
                    FontSize = 26,
                    Foreground = new SolidColorBrush(Color.FromArgb(0x80, 0xFF, 0xFF, 0xFF)),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                });

            if (img != null)
            {
                artGrid.Children.Add(new Border { CornerRadius = new CornerRadius(8), Background = new ImageBrush(img) { Stretch = Stretch.UniformToFill } });
                if (wide && logo != null)
                {
                    artGrid.Children.Add(new Border
                    {
                        Width = 22,
                        Height = 22,
                        CornerRadius = new CornerRadius(5),
                        Background = new ImageBrush(logo),
                        HorizontalAlignment = HorizontalAlignment.Left,
                        VerticalAlignment = VerticalAlignment.Top,
                        Margin = new Thickness(10),
                    });
                }
            }

            var frame = new Border
            {
                CornerRadius = new CornerRadius(8),
                BorderBrush = new SolidColorBrush(Color.FromArgb(0x18, 0xFF, 0xFF, 0xFF)),
                BorderThickness = new Thickness(1),
            };
            artGrid.Children.Add(frame);

            if (progress > 0.02) artGrid.Children.Add(MakeProgressPill(progress, w - 20));

            var stack = new StackPanel();
            stack.Children.Add(artGrid);
            stack.Children.Add(new TextBlock
            {
                Text = title,
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = Res("TextPrimary"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(2, 9, 2, 0),
            });
            stack.Children.Add(new TextBlock
            {
                Text = subtitle ?? string.Empty,
                FontSize = 11.5,
                Foreground = Res("TextTertiary"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(2, 2, 2, 0),
            });
            card.Content = stack;
            AttachHoverLift(card, frame, placeholder);
            return card;
        }

        private static FrameworkElement MakeProgressPill(double progress, double width)
        {
            var track = new Border
            {
                Height = 4,
                Width = width,
                CornerRadius = new CornerRadius(2),
                VerticalAlignment = VerticalAlignment.Bottom,
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 10),
                Background = new SolidColorBrush(Color.FromArgb(0x8C, 0x00, 0x00, 0x00)),
            };
            track.Child = new Border
            {
                Height = 4,
                Width = Math.Max(4, width * Math.Min(1, progress)),
                CornerRadius = new CornerRadius(2),
                HorizontalAlignment = HorizontalAlignment.Left,
                Background = (Brush)Application.Current.FindResource("AccentBrush"),
            };
            return track;
        }

        private Border MakeSkeletonCard()
        {
            var stack = new StackPanel();
            stack.Children.Add(new Border { Height = 222, CornerRadius = new CornerRadius(8), Background = Res("BgCard") });
            stack.Children.Add(new Border { Height = 10, Width = 110, CornerRadius = new CornerRadius(3), Background = Res("BgCard"), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(2, 12, 0, 0) });
            stack.Children.Add(new Border { Height = 8, Width = 60, CornerRadius = new CornerRadius(3), Background = Res("BgCard"), HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(2, 7, 0, 0) });
            return new Border { Width = 148, Margin = new Thickness(0, 0, 16, 18), Child = stack, Opacity = 0.8 };
        }

        // ============================================================
        // Title detail sheet
        // ============================================================

        private void ShowDetailOverlay()
        {
            SizeDetailSheet();
            if (DetailOverlay.Visibility != Visibility.Visible) _detailReturnFocus = Keyboard.FocusedElement;
            DetailOverlay.Visibility = Visibility.Visible;
            if (!MotionEnabled) return;
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            DetailOverlay.BeginAnimation(OpacityProperty, new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(140)));
            var scale = new ScaleTransform(0.97, 0.97);
            DetailSheet.RenderTransformOrigin = new Point(0.5, 0.5);
            DetailSheet.RenderTransform = scale;
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, new DoubleAnimation(0.97, 1, TimeSpan.FromMilliseconds(200)) { EasingFunction = ease });
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, new DoubleAnimation(0.97, 1, TimeSpan.FromMilliseconds(200)) { EasingFunction = ease });
        }

        // Size the sheet to the window space we actually have (minus the scrim's 32 px padding) so text never
        // collapses into a sliver. Runs on open and whenever the window resizes while the sheet is up.
        private void SizeDetailSheet()
        {
            var root = (FrameworkElement)DetailOverlay.Parent;
            DetailSheet.Width = Math.Max(280, Math.Min(640, root.ActualWidth - 64));
            DetailSheet.MaxHeight = Math.Max(300, root.ActualHeight - 64);
        }

        private void DetailOverlay_SizeChanged(object sender, SizeChangedEventArgs e) => SizeDetailSheet();

        private IInputElement _detailReturnFocus;

        // Every dismissal goes through here so _detailReturnFocus never goes stale. Navigating away
        // (ShowSection, opening a stream) passes restoreFocus: false; focus follows the new view instead.
        private void CloseDetailOverlay(bool restoreFocus = true)
        {
            var back = _detailReturnFocus as UIElement;
            _detailReturnFocus = null;
            if (DetailOverlay.Visibility != Visibility.Visible) return;
            DetailOverlay.Visibility = Visibility.Collapsed;
            if (restoreFocus && back != null && back.IsVisible) back.Focus();
        }

        private void DetailOverlay_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
        {
            if (e.OriginalSource == DetailOverlay) CloseDetailOverlay();
        }

        private CatalogItem _detailItem;

        private async Task ShowTitleDetailAsync(CatalogItem item)
        {
            _detailItem = item;
            DetailOverlayContent.Children.Clear();
            ShowDetailOverlay();

            // Header: backdrop with the poster and title laid over it
            var header = new Grid { MinHeight = 250 };
            var backdrop = LoadImage(item.BackdropUrl, 1000);
            header.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(13, 13, 0, 0),
                Background = backdrop != null
                    ? (Brush)new ImageBrush(backdrop) { Stretch = Stretch.UniformToFill, AlignmentY = AlignmentY.Top, Opacity = 0.55 }
                    : PlaceholderBrush(item.ServiceId),
            });
            var fade = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
            fade.GradientStops.Add(new GradientStop(Color.FromArgb(0x30, 0x15, 0x16, 0x1C), 0));
            fade.GradientStops.Add(new GradientStop(Color.FromArgb(0xFF, 0x15, 0x16, 0x1C), 1));
            header.Children.Add(new Border { CornerRadius = new CornerRadius(13, 13, 0, 0), Background = fade });

            var closeBtn = new Button
            {
                Content = "",
                Style = (Style)FindResource("IconButton"),
                Width = 32,
                Height = 32,
                FontSize = 12,
                Foreground = Brushes.White,
                Background = new SolidColorBrush(Color.FromArgb(0x66, 0x00, 0x00, 0x00)),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(0, 14, 14, 0),
                ToolTip = "Close (Esc)",
            };
            AutomationProperties.SetName(closeBtn, "Close");
            closeBtn.Click += (s, e) => CloseDetailOverlay();

            var headRow = new DockPanel { LastChildFill = true, VerticalAlignment = VerticalAlignment.Bottom, Margin = new Thickness(24, 64, 24, 4) };
            var poster = LoadImage(item.PosterUrl, 300);
            if (poster != null && DetailSheet.Width >= 460)
            {
                var posterBorder = new Border
                {
                    Width = 120,
                    Height = 180,
                    CornerRadius = new CornerRadius(8),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(0x22, 0xFF, 0xFF, 0xFF)),
                    BorderThickness = new Thickness(1),
                    Background = new ImageBrush(poster) { Stretch = Stretch.UniformToFill },
                    Margin = new Thickness(0, 0, 20, 0),
                    Effect = new DropShadowEffect { BlurRadius = 24, ShadowDepth = 6, Opacity = 0.55, Color = Colors.Black },
                };
                DockPanel.SetDock(posterBorder, Dock.Left);
                headRow.Children.Add(posterBorder);
            }
            var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Bottom };
            titleStack.Children.Add(new TextBlock
            {
                Text = item.Title,
                FontFamily = (FontFamily)FindResource("DisplayFont"),
                FontSize = 26,
                FontWeight = FontWeights.Bold,
                TextWrapping = TextWrapping.Wrap,
                LineHeight = 31,
                Foreground = Brushes.White,
            });
            var meta = new List<string>();
            if (!string.IsNullOrEmpty(item.Year)) meta.Add(item.Year);
            meta.Add(item.MediaType == "tv" ? "Series" : "Film");
            if (item.Rating > 0) meta.Add("★ " + item.Rating.ToString("0.0"));
            titleStack.Children.Add(new TextBlock { Text = string.Join("  ·  ", meta), FontSize = 12.5, Foreground = Res("TextSecondary"), Margin = new Thickness(0, 6, 0, 2) });
            headRow.Children.Add(titleStack);
            header.Children.Add(headRow);
            header.Children.Add(closeBtn);
            Dispatcher.BeginInvoke(new Action(() => closeBtn.Focus()), System.Windows.Threading.DispatcherPriority.Input);
            DetailOverlayContent.Children.Add(header);

            var body = new StackPanel { Margin = new Thickness(24, 16, 24, 24) };
            if (!string.IsNullOrEmpty(item.Overview))
            {
                body.Children.Add(new TextBlock
                {
                    Text = item.Overview,
                    Foreground = Res("TextSecondary"),
                    FontSize = 13,
                    LineHeight = 20,
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 0, 0, 20),
                });
            }

            body.Children.Add(new TextBlock { Text = "Where to watch", FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = Res("TextPrimary"), Margin = new Thickness(0, 0, 0, 10) });
            var providersPanel = new WrapPanel();

            // Direct streaming links come from the signed-in backend, so signed out there is nothing to check.
            if (!_backend.IsSignedIn)
            {
                body.Children.Add(MakeSignInForLinks(item));
                DetailOverlayContent.Children.Add(body);
                return;
            }

            var checking = new StackPanel { Orientation = Orientation.Horizontal };
            checking.Children.Add(Glyph("", 13, Res("TextTertiary")));
            checking.Children.Add(new TextBlock { Text = "Checking your services in " + (RegionNames.TryGetValue(_region, out var rn) ? rn : _region) + "…", Foreground = Res("TextTertiary"), FontSize = 12.5, Margin = new Thickness(8, 0, 0, 0) });
            providersPanel.Children.Add(checking);
            body.Children.Add(providersPanel);
            DetailOverlayContent.Children.Add(body);

            body.Children.Add(MakePlayOnButton(device => ResolveAndPlayOnAsync(item, device)));
            var links = await _backend.FetchWatchLinksAsync(item.MediaType, item.TmdbId, _region);
            providersPanel.Children.Clear();

            if (links.Count == 0)
            {
                providersPanel.Children.Add(new TextBlock
                {
                    Text = "No direct streaming links found for " + (RegionNames.TryGetValue(_region, out var rn2) ? rn2 : _region) + ". Open a service from the sidebar to search it there.",
                    Foreground = Res("TextSecondary"),
                    FontSize = 12.5,
                    TextWrapping = TextWrapping.Wrap,
                });
            }
            else
            {
                bool firstLink = true;
                foreach (var link in links)
                {
                    var l = link;
                    var btnContent = new StackPanel { Orientation = Orientation.Horizontal };
                    var logo = LoadServiceIcon(Routes.FindSourceById(l.ServiceId));
                    if (logo != null) btnContent.Children.Add(new Border { Width = 18, Height = 18, CornerRadius = new CornerRadius(4), Background = new ImageBrush(logo), Margin = new Thickness(0, 0, 8, 0) });
                    btnContent.Children.Add(new TextBlock { Text = "Watch on " + l.Name, VerticalAlignment = VerticalAlignment.Center });
                    var playBtn = new Button
                    {
                        Content = btnContent,
                        Style = (Style)FindResource(firstLink ? "PrimaryButton" : "SecondaryButton"),
                        MinHeight = 36,
                        Padding = new Thickness(logo != null ? 10 : 14, 0, 14, 0),
                        Margin = new Thickness(0, 0, 8, 8),
                    };
                    playBtn.Click += (s, e) =>
                    {
                        CloseDetailOverlay(restoreFocus: false);
                        OpenStreamingUrl(l.Url);
                    };
                    providersPanel.Children.Add(playBtn);
                    providersPanel.Children.Add(MakePlayOnButton(device => SendPlayOnAsync(item.Title, l.Url, device)));
                    firstLink = false;
                }

                var first = links[0];
                var wlContent = new StackPanel { Orientation = Orientation.Horizontal };
                var wlGlyph = Glyph("", 12, Res("TextPrimary"));
                var wlText = new TextBlock { Text = "Add to Watchlist", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 0, 0) };
                wlContent.Children.Add(wlGlyph);
                wlContent.Children.Add(wlText);
                var wlBtn = new Button
                {
                    Content = wlContent,
                    Style = (Style)FindResource("SecondaryButton"),
                    MinHeight = 36,
                    Margin = new Thickness(0, 0, 8, 8),
                };
                wlBtn.Click += (s, e) =>
                {
                    _library.AddToWatchlist(item.Title, first.ServiceId, first.Url, item.PosterUrl);
                    wlGlyph.Text = "";
                    wlGlyph.Foreground = Res("SuccessBrush");
                    wlText.Text = "Added to Watchlist";
                };
                providersPanel.Children.Add(wlBtn);
            }
        }

        private FrameworkElement MakeSignInForLinks(CatalogItem item)
        {
            var card = new Border
            {
                Background = Res("BgControl"),
                BorderBrush = Res("BorderSubtle"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(14, 12, 12, 12),
            };
            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            grid.Children.Add(new TextBlock
            {
                Text = "Sign in to get direct streaming links for this title.",
                Foreground = Res("TextSecondary"),
                FontSize = 12.5,
                TextWrapping = TextWrapping.Wrap,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 12, 0),
            });

            var error = new TextBlock { Foreground = Res("DangerBrush"), FontSize = 12, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 0), Visibility = Visibility.Collapsed };
            Grid.SetRow(error, 1);
            Grid.SetColumnSpan(error, 2);
            grid.Children.Add(error);

            var signIn = new Button { Content = "Sign in", Style = (Style)FindResource("PrimaryButton"), MinHeight = 34, VerticalAlignment = VerticalAlignment.Center };
            Grid.SetColumn(signIn, 1);
            signIn.Click += async (s, e) =>
            {
                signIn.IsEnabled = false;
                signIn.Content = "Waiting for Sign-In…";
                error.Visibility = Visibility.Collapsed;
                var err = await StartSignInAsync();
                if (_backend.IsSignedIn)
                {
                    // Reload the sheet with links if it is still showing this title.
                    if (DetailOverlay.Visibility == Visibility.Visible && ReferenceEquals(_detailItem, item)) await ShowTitleDetailAsync(item);
                    return;
                }
                signIn.IsEnabled = true;
                signIn.Content = "Sign in";
                if (!string.IsNullOrEmpty(err))
                {
                    error.Text = err;
                    error.Visibility = Visibility.Visible;
                }
            };
            grid.Children.Add(signIn);
            card.Child = grid;
            return card;
        }

        // ============================================================
        // Adaptive layout
        // ============================================================

        private double _playbackBarHeight = 56;

        // The player keeps every command reachable at any width. One breakpoint (560 DIP) drives both bars, so
        // a control never leaves a bar without the "More" overflow that holds it being visible:
        //   < 560: browser navigation and zoom move into "More"; the seek track gets its own full-width row.
        //   < 240: (760 px window with sidebar + Watch Party drawer, ~208 DIP) mute and the Watchlist toggle
        //          also move into "More" and the ±10 buttons tighten, so both bars fit down to ~200 DIP.
        private void MainArea_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            var w = MainArea.ActualWidth;
            bool compact = w < 560;
            bool tight = w < 240;
            PlayerNavGroup.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
            PlayerMoreButton.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
            PlayerWatchlistButton.Visibility = tight ? Visibility.Collapsed : Visibility.Visible;
            MoreWatchlistItem.Visibility = tight ? Visibility.Visible : Visibility.Collapsed;
            BtnMute.Visibility = tight ? Visibility.Collapsed : Visibility.Visible;
            MoreMuteItem.Visibility = tight ? Visibility.Visible : Visibility.Collapsed;
            BtnBack10.Width = BtnFwd10.Width = compact ? 42 : 48;
            BtnPlayPause.Margin = compact ? new Thickness(4, 0, 4, 0) : new Thickness(6, 0, 6, 0);

            bool stacked = compact;
            int controlsRow = stacked ? 1 : 0;
            Grid.SetRow(PlaybackLeftGroup, controlsRow);
            Grid.SetRow(PlaybackRightGroup, controlsRow);
            // Stacked: [seek track ........ time] on top, [−10 ▶ +10 ....... mute ⤢] below. The top row spans every
            // column (time overlaid on the right, the track reserving room for it) so it never shares column
            // widths with the controls row and the time readout can't clip.
            _playbackStacked = stacked;
            Grid.SetColumn(PlaybackScrubber, stacked ? 0 : 1);
            Grid.SetColumnSpan(PlaybackScrubber, stacked ? 4 : 1);
            Grid.SetRow(PlaybackTimeText, 0);
            Grid.SetColumn(PlaybackTimeText, stacked ? 0 : 2);
            Grid.SetColumnSpan(PlaybackTimeText, stacked ? 4 : 1);
            PlaybackTimeText.HorizontalAlignment = HorizontalAlignment.Right;
            PlaybackTimeText.Margin = stacked ? new Thickness(0, 6, 2, 2) : new Thickness(0, 0, 10, 0);
            UpdateScrubberMargin();
            BtnZoom.Visibility = stacked ? Visibility.Collapsed : Visibility.Visible;
            _playbackBarHeight = stacked ? 84 : 56;
            if (!_isFullscreen) PlaybackBarRow.Height = new GridLength(_playbackBarHeight);

            LibraryContent.Margin = w < 640 ? new Thickness(18, 10, 14, 28) : new Thickness(28, 14, 24, 36);
        }

        private bool _playbackStacked;

        private void UpdateScrubberMargin()
        {
            PlaybackScrubber.Margin = _playbackStacked
                ? new Thickness(4, 6, PlaybackTimeText.ActualWidth + 14, 2)
                : new Thickness(14, 0, 12, 0);
        }

        private void PlaybackTimeText_SizeChanged(object sender, SizeChangedEventArgs e)
        {
            if (_playbackStacked && e.WidthChanged) UpdateScrubberMargin();
        }

        private void PlayerMore_Click(object sender, RoutedEventArgs e)
        {
            var menu = PlayerMoreButton.ContextMenu;
            if (menu == null) return;
            menu.PlacementTarget = PlayerMoreButton;
            menu.Placement = System.Windows.Controls.Primitives.PlacementMode.Bottom;
            menu.IsOpen = true;
        }

        // Embedded WebView2 Player

        private void OpenSource(SourceDefinition source)
        {
            _activeSourceId = source.Id;
            OpenStreamingUrl(source.HomeUrl);
        }

        private async void OpenStreamingUrl(string rawUrl)
        {
            try { await OpenStreamingUrlAsync(rawUrl); }
            catch (Exception error) { MessageBox.Show(this, error.Message, "Streamy"); }
        }

        private async Task OpenStreamingUrlAsync(string rawUrl)
        {
            var uri = Routes.TryParseUri(rawUrl);
            if (uri == null || !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("Streamy requires an HTTPS link.");

            var src = Routes.FindSource(rawUrl);
            if (src != null) _activeSourceId = src.Id;
            _currentPlayerUrl = uri.AbsoluteUri;
            ShowSection("player");

            if (!_playerInitialized)
            {
                await InitializePlayerAsync();
            }

            if (PlayerWebView.CoreWebView2 == null) throw new InvalidOperationException("Streamy's browser is unavailable.");
            PlayerWebView.CoreWebView2.Navigate(uri.AbsoluteUri);
        }

        // prefs.json holds per-PC preferences plus this PC's copy of the onboarding choices (services, order, region,
        // live sports and favorite teams), which also travel with the account's synced settings when signed in.
        private void LoadPrefs()
        {
            try
            {
                if (!File.Exists(_prefsPath)) return;
                using var doc = JsonDocument.Parse(File.ReadAllText(_prefsPath));
                var root = doc.RootElement;
                if (root.ValueKind != JsonValueKind.Object) return;
                if (root.TryGetProperty("adGuardEnabled", out var prop)
                    && (prop.ValueKind == JsonValueKind.True || prop.ValueKind == JsonValueKind.False))
                {
                    _adGuardEnabled = prop.GetBoolean();
                }
                if (root.TryGetProperty("region", out var region) && region.ValueKind == JsonValueKind.String)
                {
                    var code = NormalizeRegion(region.GetString());
                    if (code != null)
                    {
                        _region = code;
                        _regionConfigured = true;
                    }
                }
                _visibleServices = ReadIdList(root, "visibleServices");
                _serviceOrder = ReadIdList(root, "serviceOrder");
                _onboardedAccounts = ReadIdList(root, "onboardedAccounts");
                if (root.TryGetProperty("onboardingCompleted", out var completed) && completed.ValueKind == JsonValueKind.True)
                    _onboardingCompleted = true;
                if (root.TryGetProperty("syncedSettingsAccount", out var account) && account.ValueKind == JsonValueKind.String)
                    _settingsAccountId = account.GetString();
                if (root.TryGetProperty("homeShowsLiveSports", out var liveSports)
                    && (liveSports.ValueKind == JsonValueKind.True || liveSports.ValueKind == JsonValueKind.False))
                    _homeShowsLiveSports = liveSports.GetBoolean();
                if (root.TryGetProperty("favoriteSportsTeams", out _))
                    _favoriteSportsTeams = ReadIdList(root, "favoriteSportsTeams");
                if (root.TryGetProperty("localOnboardingPending", out var pending) && pending.ValueKind == JsonValueKind.True)
                    _localOnboardingPending = true;
            }
            catch { }
        }

        // Accepts both a JSON array and the Mac's comma-joined string.
        private static List<string> ReadIdList(JsonElement root, string key)
        {
            if (!root.TryGetProperty(key, out var el)) return new List<string>();
            if (el.ValueKind == JsonValueKind.String) return SplitIds(el.GetString());
            if (el.ValueKind != JsonValueKind.Array) return new List<string>();
            return SplitIds(string.Join(",", el.EnumerateArray()
                .Where(x => x.ValueKind == JsonValueKind.String)
                .Select(x => x.GetString())));
        }

        private void SavePrefs()
        {
            try
            {
                var dir = Path.GetDirectoryName(_prefsPath);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                var prefs = new Dictionary<string, object>
                {
                    { "adGuardEnabled", _adGuardEnabled },
                    { "visibleServices", _visibleServices.ToArray() },
                    { "serviceOrder", _serviceOrder.ToArray() },
                    { "onboardingCompleted", _onboardingCompleted },
                    { "onboardedAccounts", _onboardedAccounts.ToArray() },
                };
                if (_regionConfigured) prefs["region"] = _region;
                if (!string.IsNullOrEmpty(_settingsAccountId)) prefs["syncedSettingsAccount"] = _settingsAccountId;
                if (_homeShowsLiveSports.HasValue) prefs["homeShowsLiveSports"] = _homeShowsLiveSports.Value;
                if (_favoriteSportsTeams != null) prefs["favoriteSportsTeams"] = _favoriteSportsTeams.ToArray();
                if (_localOnboardingPending) prefs["localOnboardingPending"] = true;
                File.WriteAllText(_prefsPath, JsonSerializer.Serialize(prefs));
            }
            catch { }
        }

        private async Task CheckForUpdatesAsync(bool userInitiated)
        {
            if (_checkingUpdates || _downloadingUpdate) return;
            _checkingUpdates = true;
            if (userInitiated)
            {
                _updateStatusText = "Checking for updates…";
                if (_activeSection == "settings") RenderSettings();
            }

            var result = await AppUpdater.CheckForUpdatesAsync();

            await Dispatcher.InvokeAsync(() =>
            {
                _checkingUpdates = false;
                if (!string.IsNullOrEmpty(result.Error))
                {
                    if (userInitiated) _updateStatusText = "Couldn't check for updates: " + result.Error;
                }
                else
                {
                    _latestUpdate = result;
                    _updateStatusText = result.IsUpdateAvailable
                        ? "Streamy " + result.LatestVersion + " is available" + (!string.IsNullOrEmpty(result.Notes) ? " — " + result.Notes : ".")
                        : (userInitiated ? "You're up to date (Streamy " + result.CurrentVersion + ")." : null);
                }
                if (_activeSection == "settings") RenderSettings();
            });
        }

        private async Task InstallUpdateAsync()
        {
            if (_latestUpdate == null || !_latestUpdate.IsUpdateAvailable || _downloadingUpdate) return;
            _downloadingUpdate = true;
            _updateStatusText = "Downloading Streamy " + _latestUpdate.LatestVersion + "…";
            if (_activeSection == "settings") RenderSettings();

            try
            {
                var progress = new Progress<int>(pct =>
                {
                    _updateStatusText = "Downloading Streamy " + _latestUpdate.LatestVersion + " (" + pct + "%)…";
                    if (_activeSection == "settings") RenderSettings();
                });
                var installerPath = await AppUpdater.DownloadAndVerifyInstallerAsync(_latestUpdate, progress);
                _updateStatusText = "Launching installer…";
                if (_activeSection == "settings") RenderSettings();
                AppUpdater.LaunchInstaller(installerPath);
                Application.Current.Shutdown();
            }
            catch (Exception ex)
            {
                _downloadingUpdate = false;
                _updateStatusText = "Update failed: " + ex.Message;
                if (_activeSection == "settings") RenderSettings();
            }
        }

        private async Task RefreshAdGuardBundleAsync()
        {
            var updated = await _adGuard.RefreshFromBackendAsync();
            if (!updated || !_adGuardEnabled) return;
            await Dispatcher.InvokeAsync(async () =>
            {
                var core = PlayerWebView?.CoreWebView2;
                if (core == null || !_adGuardEnabled) return;
                try
                {
                    if (!string.IsNullOrEmpty(_adGuardScriptId))
                    {
                        core.RemoveScriptToExecuteOnDocumentCreated(_adGuardScriptId);
                        _adGuardScriptId = null;
                    }
                    _adGuardScriptId = await core.AddScriptToExecuteOnDocumentCreatedAsync(_adGuard.BuildDocumentStartScript());
                }
                catch { }
            });
        }

        private async Task SetAdGuardEnabledAsync(bool enabled)
        {
            if (_adGuardEnabled == enabled) return;
            _adGuardEnabled = enabled;
            SavePrefs();

            var core = PlayerWebView?.CoreWebView2;
            if (core == null) return;
            try
            {
                if (enabled)
                {
                    if (string.IsNullOrEmpty(_adGuardScriptId))
                    {
                        _adGuardScriptId = await core.AddScriptToExecuteOnDocumentCreatedAsync(_adGuard.BuildDocumentStartScript());
                    }
                }
                else if (!string.IsNullOrEmpty(_adGuardScriptId))
                {
                    core.RemoveScriptToExecuteOnDocumentCreated(_adGuardScriptId);
                    _adGuardScriptId = null;
                }
                if (Routes.StreamingUrl(core.Source) != null)
                {
                    core.Reload();
                }
            }
            catch { }
        }

        private async Task InitializePlayerAsync()
        {
            try
            {
                if (_playerEnv == null)
                {
                    var profileDir = Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                        "Streamy",
                        "player-profile");
                    var options = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required");
                    _playerEnv = await CoreWebView2Environment.CreateAsync(null, profileDir, options);
                }

                await PlayerWebView.EnsureCoreWebView2Async(_playerEnv);
                var core = PlayerWebView.CoreWebView2;
                core.Settings.IsStatusBarEnabled = false;
                core.Settings.AreDevToolsEnabled = true;

                await core.AddScriptToExecuteOnDocumentCreatedAsync(Scripts.PlayerBridgeScript);
                var netflixSeekScript = _adGuard.BuildNetflixSeekScript();
                if (!string.IsNullOrEmpty(netflixSeekScript))
                {
                    await core.AddScriptToExecuteOnDocumentCreatedAsync(netflixSeekScript);
                }
                if (_adGuardEnabled)
                {
                    _adGuardScriptId = await core.AddScriptToExecuteOnDocumentCreatedAsync(_adGuard.BuildDocumentStartScript());
                }
                core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);

                core.NavigationStarting += (s, e) =>
                {
                    if (!string.IsNullOrEmpty(e.Uri)) _navigatingPlayerUrl = e.Uri;
                };

                core.WebResourceRequested += (s, e) =>
                {
                    if (!_adGuardEnabled) return;
                    var page = !string.IsNullOrEmpty(_navigatingPlayerUrl) ? _navigatingPlayerUrl : core.Source;
                    if (Routes.StreamingUrl(page) == null) return;

                    var redirect = _adGuard.MatchRedirect(e.Request.Uri, page, e.ResourceContext);
                    if (redirect != null)
                    {
                        var stream = new MemoryStream(System.Text.Encoding.UTF8.GetBytes(redirect.Body));
                        var headers = "Content-Type: " + redirect.ContentType + "\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-store";
                        e.Response = core.Environment.CreateWebResourceResponse(stream, 200, "OK", headers);
                        return;
                    }

                    if (_adGuard.ShouldBlock(e.Request.Uri, page, e.ResourceContext))
                    {
                        e.Response = core.Environment.CreateWebResourceResponse(
                            null,
                            204,
                            "No Content",
                            "Access-Control-Allow-Origin: *\r\nCache-Control: no-store");
                    }
                };

                // Custom right-click menu inside Netflix / Prime Video / Hotstar / YouTube (poster & page Save to Watchlist + Watch Party)
                core.ContextMenuRequested += (s, e) =>
                {
                    var targetUrl = !string.IsNullOrEmpty(e.ContextMenuTarget.LinkUri) ? e.ContextMenuTarget.LinkUri : core.Source;
                    var src = Routes.FindSource(targetUrl);
                    if (src == null) return;

                    var rawLinkText = !string.IsNullOrEmpty(e.ContextMenuTarget.LinkText)
                        ? e.ContextMenuTarget.LinkText.Trim()
                        : string.Empty;
                    var isYouTube = src.Id == "youtube" || SharedWatchlistController.ExtractYouTubeId(targetUrl) != null;
                    var saveTitle = (!isYouTube && !string.IsNullOrEmpty(rawLinkText))
                        ? rawLinkText
                        : (isYouTube && !SharedWatchlistController.IsSuspiciousTitle(rawLinkText) ? rawLinkText : Routes.CleanTitle(core.DocumentTitle, src));
                    var artwork = isYouTube
                        ? SharedWatchlistController.YouTubeThumbnailUrl(targetUrl) ?? SharedWatchlistController.SanitizePosterUrl(e.ContextMenuTarget.SourceUri, targetUrl)
                        : SharedWatchlistController.SanitizePosterUrl(e.ContextMenuTarget.SourceUri, targetUrl);

                    var saveItem = core.Environment.CreateContextMenuItem(
                        _library.IsInWatchlist(targetUrl) ? "In Streamy Watchlist ✓" : "Save to Streamy Watchlist",
                        null,
                        CoreWebView2ContextMenuItemKind.Command);
                    saveItem.CustomItemSelected += (sender2, args2) =>
                    {
                        Dispatcher.Invoke(async () =>
                        {
                            var finalTitle = saveTitle;
                            var finalArt = artwork;
                            if (isYouTube)
                            {
                                var meta = await SharedWatchlistController.FetchYouTubeOEmbedAsync(targetUrl);
                                if (meta != null)
                                {
                                    finalTitle = meta.Value.Title;
                                    finalArt = meta.Value.ThumbnailUrl;
                                }
                            }
                            _library.AddToWatchlist(finalTitle, src.Id, targetUrl, finalArt);
                            UpdatePlayerWatchlistButton();
                        });
                    };

                    var partyItem = core.Environment.CreateContextMenuItem(
                        _party.IsInParty ? "Add to Watch Party Queue" : "Start Watch Party Here",
                        null,
                        CoreWebView2ContextMenuItemKind.Command);
                    partyItem.CustomItemSelected += (sender2, args2) =>
                    {
                        Dispatcher.Invoke(async () =>
                        {
                            OpenPartyDrawer();
                            if (_party.IsInParty)
                            {
                                await _party.AddToQueueAsync(_party.Code, saveTitle, targetUrl, src.Id, artwork, playNow: false);
                            }
                            else
                            {
                                await _party.CreatePartyAsync(saveTitle, targetUrl, src.Id, _lastVideoPos, _lastVideoPlaying, saveTitle);
                            }
                        });
                    };

                    var sep = core.Environment.CreateContextMenuItem(string.Empty, null, CoreWebView2ContextMenuItemKind.Separator);
                    int insertIdx = 0;
                    e.MenuItems.Insert(insertIdx++, saveItem);
                    foreach (var wl in _sharedWatchlists.Watchlists.Take(4))
                    {
                        var targetWlId = wl.Id;
                        var sharedItem = core.Environment.CreateContextMenuItem(
                            "Add to " + wl.Name,
                            null,
                            CoreWebView2ContextMenuItemKind.Command);
                        sharedItem.CustomItemSelected += (sender2, args2) =>
                        {
                            Dispatcher.Invoke(async () =>
                            {
                                var finalTitle = saveTitle;
                                var finalArt = artwork;
                                if (isYouTube)
                                {
                                    var meta = await SharedWatchlistController.FetchYouTubeOEmbedAsync(targetUrl);
                                    if (meta != null)
                                    {
                                        finalTitle = meta.Value.Title;
                                        finalArt = meta.Value.ThumbnailUrl;
                                    }
                                }
                                await _sharedWatchlists.AddItemAsync(targetWlId, finalTitle, targetUrl, src.Id, finalArt);
                            });
                        };
                        e.MenuItems.Insert(insertIdx++, sharedItem);
                    }
                    if (_backend.OtherDevices.Count > 0)
                    {
                        var playOn = core.Environment.CreateContextMenuItem("Play On", null, CoreWebView2ContextMenuItemKind.Submenu);
                        foreach (var device in _backend.OtherDevices)
                        {
                            var target = device;
                            var choice = core.Environment.CreateContextMenuItem(target.Name, null, CoreWebView2ContextMenuItemKind.Command);
                            choice.CustomItemSelected += (sender2, args2) => Dispatcher.Invoke(async () =>
                            {
                                try { await SendPlayOnAsync(saveTitle, targetUrl, target); }
                                catch (Exception error) { MessageBox.Show(this, error.Message, "Play On"); }
                            });
                            playOn.Children.Add(choice);
                        }
                        e.MenuItems.Insert(insertIdx++, playOn);
                    }
                    e.MenuItems.Insert(insertIdx++, partyItem);
                    e.MenuItems.Insert(insertIdx++, sep);
                };

                core.PermissionRequested += (s, e) =>
                {
                    if (e.PermissionKind == CoreWebView2PermissionKind.Autoplay
                        || e.PermissionKind == CoreWebView2PermissionKind.ClipboardRead)
                    {
                        e.State = CoreWebView2PermissionState.Allow;
                    }
                };

                core.NewWindowRequested += (s, e) =>
                {
                    e.Handled = true;
                    if (Routes.StreamingUrl(e.Uri) != null || Routes.IsAuthUrl(e.Uri))
                        core.Navigate(e.Uri);
                    else
                        OpenExternal(e.Uri);
                };

                core.NavigationCompleted += (s, e) =>
                {
                    _navigatingPlayerUrl = core.Source;
                    SyncCurrentPlayerMeta(core);
                };

                core.HistoryChanged += (s, e) =>
                {
                    SyncCurrentPlayerMeta(core);
                };

                core.SourceChanged += (s, e) =>
                {
                    SyncCurrentPlayerMeta(core);
                };

                core.DocumentTitleChanged += (s, e) =>
                {
                    SyncCurrentPlayerMeta(core);
                };

                core.ContainsFullScreenElementChanged += (s, e) => ToggleFullscreen(core.ContainsFullScreenElement);

                core.WebMessageReceived += (s, e) => HandlePlayerMessage(core, e.WebMessageAsJson);

                _playerInitialized = true;
            }
            catch (WebView2RuntimeNotFoundException)
            {
                MessageBox.Show("Microsoft Edge WebView2 Runtime is required for playback.", "Streamy", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
            catch (Exception ex)
            {
                MessageBox.Show("Could not initialize player: " + ex.Message, "Streamy", MessageBoxButton.OK, MessageBoxImage.Error);
            }
        }

        private void HandlePlayerMessage(CoreWebView2 core, string json)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                var channel = root.TryGetProperty("channel", out var c) ? c.GetString() : null;
                var pageUrl = root.TryGetProperty("url", out var u) && u.ValueKind == JsonValueKind.String ? u.GetString() : core.Source;
                if (Routes.StreamingUrl(pageUrl) != null && !string.Equals(_currentPlayerUrl, pageUrl, StringComparison.Ordinal))
                {
                    _currentPlayerUrl = pageUrl;
                    UpdatePlayerWatchlistButton();
                }

                if (channel == "state" && root.TryGetProperty("payload", out var st) && st.ValueKind == JsonValueKind.Object)
                {
                    var frameId = root.TryGetProperty("frameId", out var fid) && fid.ValueKind == JsonValueKind.String ? fid.GetString() : null;
                    var pageTitle = root.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() : core.DocumentTitle;
                    var type = st.TryGetProperty("type", out var tp) ? tp.GetString() : null;
                    if (type == "SYNC_RESULT") return;
                    var hasVideo = st.TryGetProperty("hasVideo", out var hv) && hv.ValueKind == JsonValueKind.True;
                    var ready = st.TryGetProperty("ready", out var rdy) && rdy.ValueKind == JsonValueKind.True;
                    var pos = st.TryGetProperty("currentTime", out var ct) && ct.TryGetDouble(out var ctv) ? ctv : 0;
                    var dur = st.TryGetProperty("duration", out var d) && d.TryGetDouble(out var dv) ? dv : 0;
                    var isLive = st.TryGetProperty("isLive", out var lv) && lv.ValueKind == JsonValueKind.True;
                    var buffering = st.TryGetProperty("buffering", out var bf) && bf.ValueKind == JsonValueKind.True;
                    var paused = !st.TryGetProperty("paused", out var p) || p.ValueKind != JsonValueKind.False;
                    var muted = st.TryGetProperty("muted", out var mt) && mt.ValueKind == JsonValueKind.True;
                    var zoom = st.TryGetProperty("zoomToFill", out var zm) && zm.ValueKind == JsonValueKind.True;
                    var rate = st.TryGetProperty("playbackRate", out var r) && r.TryGetDouble(out var rv) ? rv : 1.0;
                    var ad = st.TryGetProperty("ad", out var a) && a.ValueKind == JsonValueKind.True;

                    if (hasVideo && !string.IsNullOrEmpty(frameId)) _activeVideoFrameId = frameId;
                    _lastVideoPos = pos;
                    _lastVideoDuration = dur;
                    _lastVideoPlaying = !paused;
                    _lastVideoMuted = muted;
                    _lastVideoZoom = zoom;
                    UpdatePlaybackBar(hasVideo, pos, dur, !paused, muted, zoom);

                    var src = Routes.FindSource(pageUrl);
                    if (!ad && src != null && dur > 30)
                    {
                        var seeked = type == "MEDIA_EVENT" && st.TryGetProperty("event", out var ev) &&
                            ev.ValueKind == JsonValueKind.String && ev.GetString() == "seek";
                        _library.RecordHistory(src.Id, pageUrl, Routes.CleanTitle(pageTitle, src), pos, dur, !paused, seeked: seeked);
                    }

                    if (!ad && _party.IsInParty)
                    {
                        if (type == "MEDIA_EVENT" && ready && _party.MatchesCurrentMedia(pageUrl))
                        {
                            _ = _party.BroadcastLocalPlaybackAsync(!paused, isLive ? 0 : pos, rate);
                        }
                        else if (ready && !buffering)
                        {
                            _party.OnPlayerReady(pageUrl, pos, !paused, dur, Routes.CleanTitle(pageTitle, src), isLive);
                        }
                    }
                    WriteDiagnosticsIfDue();
                }
            }
            catch { }
        }

        private void SendPlayerCommand(string action, double? value = null, bool local = true)
        {
            var core = PlayerWebView?.CoreWebView2;
            if (core == null) return;
            var commandId = local ? null : Guid.NewGuid().ToString("N");
            core.PostWebMessageAsJson(JsonSerializer.Serialize(new
            {
                channel = "control",
                action,
                value,
                commandId,
                local,
                targetFrameId = _activeVideoFrameId,
            }));
        }

        private void ApplyPartyPlayback(bool playing, double pos, double rate, bool forceSeek)
        {
            if (forceSeek && Math.Abs(_lastVideoPos - pos) > 0.6)
            {
                SendPlayerCommand("seek", pos, local: false);
            }
            SendPlayerCommand(playing ? "play" : "pause", null, local: false);
            if (rate >= 0.25 && rate <= 4.0)
            {
                SendPlayerCommand("rate", rate, local: false);
            }
        }

        private void UpdatePlaybackBar(bool hasVideo, double pos, double dur, bool playing, bool muted, bool zoom)
        {
            BtnPlayPause.Content = playing ? "" : "";
            BtnPlayPause.ToolTip = (playing ? "Pause" : "Play") + " (Ctrl+Alt+P)";
            BtnMute.Content = muted ? "" : "";
            BtnMute.ToolTip = muted ? "Unmute" : "Mute";
            BtnZoom.Content = zoom ? "" : "";
            BtnZoom.ToolTip = zoom ? "Fit video to window" : "Zoom to fill";
            MoreMuteItem.Header = muted ? "Unmute" : "Mute";
            MoreZoomItem.Header = zoom ? "Fit video to window" : "Zoom to fill";
            PlaybackTimeText.Text = FormatTime(pos) + " / " + FormatTime(dur);
            if (!_scrubberDragging)
            {
                PlaybackScrubber.Maximum = dur > 0 ? dur : 1;
                PlaybackScrubber.Value = dur > 0 ? Math.Min(Math.Max(0, pos), dur) : 0;
            }
            PlaybackScrubber.IsEnabled = hasVideo && dur > 0;
        }

        private static string FormatTime(double sec)
        {
            if (double.IsNaN(sec) || double.IsInfinity(sec) || sec < 0) sec = 0;
            var ts = TimeSpan.FromSeconds(sec);
            return ts.TotalHours >= 1
                ? string.Format("{0}:{1:D2}:{2:D2}", (int)ts.TotalHours, ts.Minutes, ts.Seconds)
                : string.Format("{0}:{1:D2}", ts.Minutes, ts.Seconds);
        }

        private void ToggleFullscreen(bool fullscreen)
        {
            if (_isFullscreen == fullscreen) return;
            _isFullscreen = fullscreen;
            if (fullscreen)
            {
                _savedWindowState = WindowState;
                _savedWindowStyle = WindowStyle;
                _savedResizeMode = ResizeMode;
                SidebarPanel.Visibility = Visibility.Collapsed;
                SidebarColumn.Width = new GridLength(0);
                PlayerToolbar.Visibility = Visibility.Collapsed;
                PlayerToolbarRow.Height = new GridLength(0);
                PlaybackBar.Visibility = Visibility.Collapsed;
                PlaybackBarRow.Height = new GridLength(0);
                WindowStyle = WindowStyle.None;
                ResizeMode = ResizeMode.NoResize;
                WindowState = WindowState.Maximized;
            }
            else
            {
                WindowStyle = _savedWindowStyle;
                ResizeMode = _savedResizeMode;
                WindowState = _savedWindowState;
                SidebarPanel.Visibility = _sidebarVisible ? Visibility.Visible : Visibility.Collapsed;
                SidebarColumn.Width = new GridLength(_sidebarVisible ? SidebarWidth : 0);
                PlayerToolbar.Visibility = Visibility.Visible;
                PlayerToolbarRow.Height = new GridLength(48);
                PlaybackBar.Visibility = Visibility.Visible;
                PlaybackBarRow.Height = new GridLength(_playbackBarHeight);
            }
        }

        private void UpdatePlayerWatchlistButton()
        {
            bool saved = _library.IsInWatchlist(_currentPlayerUrl);
            PlayerWatchlistButton.Content = saved ? "" : "";
            PlayerWatchlistButton.Foreground = saved ? Res("SuccessBrush") : Res("TextSecondary");
            PlayerWatchlistButton.ToolTip = saved ? "In your Watchlist (click to remove)" : "Add to Watchlist";
            AutomationProperties.SetName(PlayerWatchlistButton, saved ? "Remove from Watchlist" : "Add to Watchlist");
            MoreWatchlistItem.Header = saved ? "Remove from Watchlist" : "Add to Watchlist";
        }

        // Watch Party + Voice UI

        private bool _partyQueueTabSelected = true;

        private void OpenPartyDrawer()
        {
            PartyDrawer.Visibility = Visibility.Visible;
            PartyColumn.Width = new GridLength(PartyDrawerWidth);
            _ = _party.RefreshSavedRoomsAsync();
            UpdatePartyUi();
        }

        private void UpdatePartyUi()
        {
            if (_party.IsInParty)
            {
                PartyCodePill.Visibility = Visibility.Visible;
                PartyCodePillText.Text = _party.Code;
                PartyLobbyPanel.Visibility = Visibility.Collapsed;
                PartyRoomPanel.Visibility = Visibility.Visible;
                RoomNameText.Text = string.IsNullOrWhiteSpace(_party.RoomName) ? "Watch Party" : _party.RoomName;
                RoomCodeText.Text = _party.Code;
                RoomTitleText.Text = string.IsNullOrWhiteSpace(_party.MediaUrl)
                    ? "Queue empty — add a video below"
                    : DisplayTitle(_party.Title ?? "Watch Party");
                RoomControlHintText.Text = "Persistent room · anyone can queue & control playback";
                NextQueueButton.Visibility = _party.HasNextInQueue ? Visibility.Visible : Visibility.Collapsed;
                DeleteRoomButton.Visibility = _party.IsRoomCreator ? Visibility.Visible : Visibility.Collapsed;

                // Tab buttons
                PartyTabQueueButton.Content = $"Queue ({_party.Queue.Count})";
                PartyTabQueueButton.Style = (Style)FindResource(_partyQueueTabSelected ? "PrimaryButton" : "SecondaryButton");
                PartyTabChatButton.Style = (Style)FindResource(!_partyQueueTabSelected ? "PrimaryButton" : "SecondaryButton");
                PartyQueuePanel.Visibility = _partyQueueTabSelected ? Visibility.Visible : Visibility.Collapsed;
                PartyChatPanel.Visibility = !_partyQueueTabSelected ? Visibility.Visible : Visibility.Collapsed;

                var liveUrl = PlayerWebView?.CoreWebView2?.Source;
                var activeUrl = Routes.StreamingUrl(liveUrl) != null ? liveUrl : _currentPlayerUrl;
                var hasAddablePage = !string.IsNullOrEmpty(activeUrl) && Routes.StreamingUrl(activeUrl) != null &&
                    !string.Equals(activeUrl, _party.MediaUrl, StringComparison.OrdinalIgnoreCase);
                AddCurrentPageToQueueButton.Visibility = hasAddablePage ? Visibility.Visible : Visibility.Collapsed;

                if (!string.IsNullOrEmpty(_party.Error))
                {
                    RoomErrorText.Text = _party.Error;
                    RoomErrorText.Visibility = Visibility.Visible;
                }
                else
                {
                    RoomErrorText.Visibility = Visibility.Collapsed;
                }

                // Voice bar
                if (_voice.IsJoined)
                {
                    VoiceStatusText.Text = "Voice connected";
                    VoiceStatusText.Foreground = Res("SuccessBrush");
                    VoiceJoinButton.Visibility = Visibility.Collapsed;
                    VoiceMuteButton.Visibility = Visibility.Visible;
                    VoiceLeaveButton.Visibility = Visibility.Visible;
                    VoiceMuteButton.Content = _voice.IsMuted ? "Unmute" : "Mute";
                }
                else if (_voice.IsJoining)
                {
                    VoiceStatusText.Text = "Connecting voice…";
                    VoiceStatusText.Foreground = (Brush)FindResource("TextSecondary");
                    VoiceJoinButton.Visibility = Visibility.Collapsed;
                    VoiceMuteButton.Visibility = Visibility.Collapsed;
                    VoiceLeaveButton.Visibility = Visibility.Visible;
                }
                else
                {
                    VoiceStatusText.Text = "Voice";
                    VoiceStatusText.Foreground = (Brush)FindResource("TextPrimary");
                    VoiceJoinButton.Visibility = Visibility.Visible;
                    VoiceMuteButton.Visibility = Visibility.Collapsed;
                    VoiceLeaveButton.Visibility = Visibility.Collapsed;
                }

                if (!string.IsNullOrEmpty(_voice.Error))
                {
                    VoiceErrorText.Text = _voice.Error;
                    VoiceErrorText.Visibility = Visibility.Visible;
                }
                else
                {
                    VoiceErrorText.Visibility = Visibility.Collapsed;
                }

                RoomMembersPanel.Children.Clear();
                foreach (var m in _party.Members)
                {
                    bool speaking = _voice.SpeakingPeers.Contains(m.PeerId);
                    var chipRow = new StackPanel { Orientation = Orientation.Horizontal };
                    var avatar = MakeAvatar(m.DisplayName, 20);
                    avatar.Margin = new Thickness(0, 0, 7, 0);
                    chipRow.Children.Add(avatar);
                    chipRow.Children.Add(new TextBlock { Text = m.DisplayName, FontSize = 12, Foreground = Res("TextPrimary"), VerticalAlignment = VerticalAlignment.Center, MaxWidth = 140, TextTrimming = TextTrimming.CharacterEllipsis });
                    if (m.VoiceJoined)
                    {
                        var mic = Glyph(m.VoiceMuted ? "" : "", 11.5, m.VoiceMuted ? Res("DangerBrush") : speaking ? Res("SuccessBrush") : Res("TextTertiary"));
                        mic.Margin = new Thickness(7, 0, 0, 0);
                        chipRow.Children.Add(mic);
                    }
                    var chip = new Border
                    {
                        Background = speaking ? Res("SuccessSoft") : Res("BgCard"),
                        BorderBrush = speaking ? Res("SuccessBrush") : Res("BorderSubtle"),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(14),
                        Padding = new Thickness(4, 4, 10, 4),
                        Margin = new Thickness(0, 0, 6, 6),
                        Child = chipRow,
                        ToolTip = m.DisplayName + (m.VoiceJoined ? (m.VoiceMuted ? " · muted" : speaking ? " · speaking" : " · in voice") : string.Empty),
                    };
                    RoomMembersPanel.Children.Add(chip);
                }

                // Queue list
                QueueItemsPanel.Children.Clear();
                if (_party.Queue.Count == 0)
                {
                    QueueItemsPanel.Children.Add(new TextBlock
                    {
                        Text = "No videos queued yet. Paste any URL above or right-click a title in Streamy to add it.",
                        FontSize = 11.5,
                        Foreground = Res("TextTertiary"),
                        TextWrapping = TextWrapping.Wrap,
                        TextAlignment = TextAlignment.Center,
                        Margin = new Thickness(10, 18, 10, 0),
                    });
                }
                for (int qi = 0; qi < _party.Queue.Count; qi++)
                {
                    var item = _party.Queue[qi];
                    var itemId = item.Id;
                    bool isCurrent = !string.IsNullOrEmpty(_party.CurrentQueueItemId) && _party.CurrentQueueItemId == item.Id;
                    var svcName = Routes.FindSourceById(item.Service)?.Name ?? (!string.IsNullOrEmpty(item.Service) ? item.Service : "Web");

                    var row = new DockPanel { LastChildFill = true };
                    var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                    DockPanel.SetDock(actions, Dock.Right);

                    if (!isCurrent)
                    {
                        var playBtn = new Button
                        {
                            Content = "▶",
                            Style = (Style)FindResource("IconButton"),
                            Width = 24,
                            Height = 24,
                            FontSize = 10,
                            ToolTip = "Play now",
                        };
                        playBtn.Click += async (s, e) => await _party.PlayQueueItemAsync(itemId);
                        actions.Children.Add(playBtn);
                    }
                    if (qi > 0)
                    {
                        var upBtn = new Button
                        {
                            Content = "↑",
                            Style = (Style)FindResource("IconButton"),
                            Width = 22,
                            Height = 24,
                            FontSize = 11,
                            ToolTip = "Move up",
                        };
                        upBtn.Click += async (s, e) => await _party.MoveQueueItemAsync(itemId, -1);
                        actions.Children.Add(upBtn);
                    }
                    if (qi < _party.Queue.Count - 1)
                    {
                        var downBtn = new Button
                        {
                            Content = "↓",
                            Style = (Style)FindResource("IconButton"),
                            Width = 22,
                            Height = 24,
                            FontSize = 11,
                            ToolTip = "Move down",
                        };
                        downBtn.Click += async (s, e) => await _party.MoveQueueItemAsync(itemId, 1);
                        actions.Children.Add(downBtn);
                    }
                    var delBtn = new Button
                    {
                        Content = "✕",
                        Style = (Style)FindResource("IconButton"),
                        Width = 22,
                        Height = 24,
                        FontSize = 10,
                        Foreground = Res("DangerBrush"),
                        ToolTip = "Remove from queue",
                    };
                    delBtn.Click += async (s, e) => await _party.RemoveFromQueueAsync(itemId);
                    actions.Children.Add(delBtn);
                    row.Children.Add(actions);

                    var meta = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 0) };
                    meta.Children.Add(new TextBlock
                    {
                        Text = item.Title,
                        FontSize = 12,
                        FontWeight = isCurrent ? FontWeights.SemiBold : FontWeights.Normal,
                        Foreground = isCurrent ? Res("AccentText") : Res("TextPrimary"),
                        TextTrimming = TextTrimming.CharacterEllipsis,
                    });
                    var subtitle = (isCurrent ? "Now playing · " : string.Empty) + svcName +
                        (!string.IsNullOrEmpty(item.AddedByName) ? " · " + item.AddedByName : string.Empty);
                    meta.Children.Add(new TextBlock
                    {
                        Text = subtitle,
                        FontSize = 10.5,
                        Foreground = Res("TextTertiary"),
                        TextTrimming = TextTrimming.CharacterEllipsis,
                    });
                    row.Children.Add(meta);

                    QueueItemsPanel.Children.Add(new Border
                    {
                        Background = isCurrent ? Res("AccentSoft") : Res("BgCard"),
                        BorderBrush = isCurrent ? Res("AccentText") : Res("BorderSubtle"),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(8),
                        Padding = new Thickness(9, 7, 6, 7),
                        Margin = new Thickness(0, 0, 0, 6),
                        Child = row,
                    });
                }

                ChatMessagesPanel.Children.Clear();
                if (_party.Messages.Count == 0)
                {
                    ChatMessagesPanel.Children.Add(new TextBlock
                    {
                        Text = "No messages yet. Chat is shared with everyone in the room.",
                        FontSize = 12,
                        Foreground = Res("TextTertiary"),
                        TextWrapping = TextWrapping.Wrap,
                        TextAlignment = TextAlignment.Center,
                        Margin = new Thickness(12, 20, 12, 0),
                    });
                }
                foreach (var msg in _party.Messages)
                {
                    var line = new StackPanel { Margin = new Thickness(0, 0, 0, 10) };
                    if (!string.IsNullOrEmpty(msg.SenderName))
                    {
                        line.Children.Add(new TextBlock { Text = msg.SenderName, FontSize = 11, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(AvatarColor(msg.SenderName)), Margin = new Thickness(2, 0, 0, 3) });
                    }
                    line.Children.Add(new Border
                    {
                        Background = Res("BgCard"),
                        CornerRadius = new CornerRadius(2, 10, 10, 10),
                        Padding = new Thickness(10, 7, 10, 7),
                        HorizontalAlignment = HorizontalAlignment.Left,
                        Child = new TextBlock { Text = msg.Body, FontSize = 12.5, Foreground = Res("TextPrimary"), TextWrapping = TextWrapping.Wrap, LineHeight = 18 },
                    });
                    ChatMessagesPanel.Children.Add(line);
                }
                ChatScrollView.ScrollToEnd();
            }
            else
            {
                PartyCodePill.Visibility = Visibility.Collapsed;
                PartyLobbyPanel.Visibility = Visibility.Visible;
                PartyRoomPanel.Visibility = Visibility.Collapsed;
                PartyErrorText.Text = _party.Error ?? string.Empty;

                var liveUrl = PlayerWebView?.CoreWebView2?.Source;
                var hasVideoUrl = Routes.StreamingUrl(liveUrl) != null || Routes.StreamingUrl(_currentPlayerUrl) != null;
                CreatePartyButtonText.Text = hasVideoUrl ? "Create room with current video" : "Create empty room";

                PartySavedRoomsPanel.Children.Clear();
                PartySavedRoomsSection.Visibility = _party.SavedRooms.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
                foreach (var room in _party.SavedRooms)
                {
                    var roomCode = room.Code;
                    var isCreator = room.IsCreator;
                    var cardStack = new StackPanel();
                    var topRow = new DockPanel { LastChildFill = true };
                    var enterBtn = new Button
                    {
                        Content = "Enter",
                        Style = (Style)FindResource("PrimaryButton"),
                        MinHeight = 26,
                        Padding = new Thickness(10, 0, 10, 0),
                        FontSize = 11.5,
                        VerticalAlignment = VerticalAlignment.Center,
                    };
                    enterBtn.Click += async (s, e) => await _party.JoinPartyAsync(roomCode);
                    DockPanel.SetDock(enterBtn, Dock.Right);
                    topRow.Children.Add(enterBtn);

                    var info = new StackPanel { Margin = new Thickness(0, 0, 8, 0) };
                    var titleRow = new StackPanel { Orientation = Orientation.Horizontal };
                    titleRow.Children.Add(new TextBlock
                    {
                        Text = room.Name,
                        FontSize = 13,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = Res("TextPrimary"),
                        TextTrimming = TextTrimming.CharacterEllipsis,
                        MaxWidth = 135,
                    });
                    titleRow.Children.Add(new TextBlock
                    {
                        Text = room.Code,
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = 10.5,
                        Foreground = Res("TextTertiary"),
                        Margin = new Thickness(6, 2, 0, 0),
                    });
                    info.Children.Add(titleRow);
                    info.Children.Add(new TextBlock
                    {
                        Text = string.IsNullOrWhiteSpace(room.MediaUrl) ? "Empty queue" : DisplayTitle(room.Title),
                        FontSize = 11.5,
                        Foreground = Res("TextSecondary"),
                        TextTrimming = TextTrimming.CharacterEllipsis,
                        Margin = new Thickness(0, 2, 0, 0),
                    });
                    topRow.Children.Add(info);
                    cardStack.Children.Add(topRow);

                    var foot = new DockPanel { Margin = new Thickness(0, 6, 0, 0) };
                    var rightActions = new StackPanel { Orientation = Orientation.Horizontal };
                    DockPanel.SetDock(rightActions, Dock.Right);
                    var forgetBtn = new Button
                    {
                        Content = "Hide",
                        Style = (Style)FindResource("GhostButton"),
                        MinHeight = 22,
                        Padding = new Thickness(6, 0, 6, 0),
                        FontSize = 10.5,
                        Foreground = Res("TextTertiary"),
                        ToolTip = "Remove from Your Rooms",
                    };
                    forgetBtn.Click += async (s, e) => await _party.ForgetRoomAsync(roomCode);
                    rightActions.Children.Add(forgetBtn);
                    if (isCreator)
                    {
                        var delBtn = new Button
                        {
                            Content = "Delete",
                            Style = (Style)FindResource("GhostButton"),
                            MinHeight = 22,
                            Padding = new Thickness(6, 0, 6, 0),
                            FontSize = 10.5,
                            Foreground = Res("DangerBrush"),
                            ToolTip = "Permanently delete this room",
                        };
                        delBtn.Click += async (s, e) => await _party.DeleteRoomAsync(roomCode);
                        rightActions.Children.Add(delBtn);
                    }
                    foot.Children.Add(rightActions);

                    var statusText = $"{room.MemberCount} online · {room.QueueCount} in queue";
                    foot.Children.Add(new TextBlock
                    {
                        Text = statusText,
                        FontSize = 10.5,
                        Foreground = room.MemberCount > 0 ? Res("SuccessBrush") : Res("TextTertiary"),
                        VerticalAlignment = VerticalAlignment.Center,
                    });
                    cardStack.Children.Add(foot);

                    PartySavedRoomsPanel.Children.Add(new Border
                    {
                        Background = Res("BgCard"),
                        BorderBrush = Res("BorderSubtle"),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(10),
                        Padding = new Thickness(11, 9, 11, 8),
                        Margin = new Thickness(0, 0, 0, 8),
                        Child = cardStack,
                    });
                }
            }
            WriteDiagnosticsIfDue(force: true);
        }

        private void WriteDiagnosticsIfDue(bool force = false)
        {
            var now = DateTime.UtcNow;
            if (!force && (now - _lastDiagWriteUtc).TotalMilliseconds < 1000) return;
            _lastDiagWriteUtc = now;
            try
            {
                var dir = Path.GetDirectoryName(_diagnosticsPath);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                var expected = _party.IsInParty ? _party.ExpectedPositionSec() : 0;
                var obj = new
                {
                    updatedAt = now.ToString("o"),
                    version = "0.9.0",
                    peerId = _backend.DeviceId,
                    signedIn = _backend.IsSignedIn,
                    player = new
                    {
                        url = _currentPlayerUrl ?? string.Empty,
                        title = _currentPlayerTitle ?? string.Empty,
                        frameId = _activeVideoFrameId ?? string.Empty,
                        positionSec = Math.Round(_lastVideoPos, 2),
                        durationSec = Math.Round(_lastVideoDuration, 2),
                        playing = _lastVideoPlaying,
                        muted = _lastVideoMuted,
                    },
                    party = new
                    {
                        inParty = _party.IsInParty,
                        code = _party.Code ?? string.Empty,
                        wsConnected = _party.WsConnected,
                        clockOffsetMs = Math.Round(_party.ClockOffsetMs, 1),
                        activeRate = Math.Round(_party.ActiveRate, 3),
                        isHost = _party.IsHost,
                        stateVersion = _party.StateVersion,
                        isPlaying = _party.IsPlaying,
                        expectedPositionSec = Math.Round(expected, 2),
                        driftSec = _party.IsInParty ? Math.Round(_lastVideoPos - expected, 2) : 0,
                        memberCount = _party.Members.Count,
                        error = _party.Error ?? string.Empty,
                    },
                    voice = new
                    {
                        joined = _voice.IsJoined,
                        joining = _voice.IsJoining,
                        muted = _voice.IsMuted,
                        error = _voice.Error ?? string.Empty,
                        peersJson = _voice.PeersRawJson,
                    },
                };
                var json = JsonSerializer.Serialize(obj, new JsonSerializerOptions { WriteIndented = true });
                var tmp = _diagnosticsPath + ".tmp";
                File.WriteAllText(tmp, json);
                File.Copy(tmp, _diagnosticsPath, true);
                File.Delete(tmp);
            }
            catch { }
        }

        // Event handlers

        private void Window_PreviewKeyDown(object sender, KeyEventArgs e)
        {
            // Onboarding owns the window: app shortcuts would act on views hidden behind it.
            if (OnboardingActive) return;
            if (Keyboard.Modifiers == ModifierKeys.Control)
            {
                if (e.Key == Key.K)
                {
                    if (DetailOverlay.Visibility == Visibility.Visible) CloseDetailOverlay(restoreFocus: false);
                    if (!_sidebarVisible) ToggleSidebar();
                    SidebarSearchBox.Focus();
                    e.Handled = true;
                }
                else if (e.Key == Key.S || e.Key == Key.Oem5) // Ctrl+S or Ctrl+\
                {
                    ToggleSidebar();
                    e.Handled = true;
                }
                else if (e.Key >= Key.D1 && e.Key <= Key.D9)
                {
                    int idx = e.Key - Key.D1;
                    var sources = VisibleSources();
                    if (idx >= 0 && idx < sources.Count)
                    {
                        OpenSource(sources[idx]);
                        e.Handled = true;
                    }
                }
            }
            else if (Keyboard.Modifiers == (ModifierKeys.Control | ModifierKeys.Alt) && PlayerWebView?.CoreWebView2 != null)
            {
                if (e.Key == Key.P)
                {
                    SendPlayerCommand(_lastVideoPlaying ? "pause" : "play", null, local: true);
                    e.Handled = true;
                }
                else if (e.Key == Key.Left)
                {
                    SendPlayerCommand("seek", Math.Max(0, _lastVideoPos - 10), local: true);
                    e.Handled = true;
                }
                else if (e.Key == Key.Right)
                {
                    SendPlayerCommand("seek", _lastVideoPos + 10, local: true);
                    e.Handled = true;
                }
            }
            else if (e.Key == Key.Escape)
            {
                if (DetailOverlay.Visibility == Visibility.Visible) { CloseDetailOverlay(); e.Handled = true; }
                else if (_isFullscreen) ToggleFullscreen(false);
            }
        }

        private void ToggleSidebar_Click(object sender, RoutedEventArgs e) => ToggleSidebar();

        private async void SidebarSearchBox_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter) await RunSearchAsync(SidebarSearchBox.Text);
        }

        private void NavHome_Click(object sender, RoutedEventArgs e) => ShowSection("home");
        private void NavSearch_Click(object sender, RoutedEventArgs e) => ShowSection("search");
        private void NavWatchlist_Click(object sender, RoutedEventArgs e) => ShowSection("watchlist");
        private void NavHistory_Click(object sender, RoutedEventArgs e) => ShowSection("history");
        private void NavSettings_Click(object sender, RoutedEventArgs e) => ShowSection("settings");

        private void NavWatchParty_Click(object sender, RoutedEventArgs e)
        {
            if (PartyDrawer.Visibility == Visibility.Visible)
            {
                PartyDrawer.Visibility = Visibility.Collapsed;
                PartyColumn.Width = new GridLength(0);
            }
            else
            {
                OpenPartyDrawer();
            }
        }

        private void ClosePartyDrawer_Click(object sender, RoutedEventArgs e)
        {
            PartyDrawer.Visibility = Visibility.Collapsed;
            PartyColumn.Width = new GridLength(0);
        }

        private async void AccountActionButton_Click(object sender, RoutedEventArgs e)
        {
            if (_backend.IsSignedIn)
            {
                await _library.SyncNowAsync(resetCursor: true);
            }
            else
            {
                var err = await StartSignInAsync();
                if (!string.IsNullOrEmpty(err)) MessageBox.Show(err, "Streamy Sign-In", MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }

        private void PlayerBack_Click(object sender, RoutedEventArgs e)
        {
            if (PlayerWebView?.CoreWebView2?.CanGoBack == true) PlayerWebView.CoreWebView2.GoBack();
        }

        private void PlayerForward_Click(object sender, RoutedEventArgs e)
        {
            if (PlayerWebView?.CoreWebView2?.CanGoForward == true) PlayerWebView.CoreWebView2.GoForward();
        }

        private void PlayerReload_Click(object sender, RoutedEventArgs e) => PlayerWebView?.CoreWebView2?.Reload();

        private void PlaybackPlayPause_Click(object sender, RoutedEventArgs e) => SendPlayerCommand(_lastVideoPlaying ? "pause" : "play", null, local: true);
        private void PlaybackBack10_Click(object sender, RoutedEventArgs e) => SendPlayerCommand("seek", Math.Max(0, _lastVideoPos - 10), local: true);
        private void PlaybackFwd10_Click(object sender, RoutedEventArgs e) => SendPlayerCommand("seek", _lastVideoPos + 10, local: true);
        private void PlaybackMute_Click(object sender, RoutedEventArgs e) => SendPlayerCommand("mute", null, local: true);
        private void PlaybackZoom_Click(object sender, RoutedEventArgs e) => SendPlayerCommand("zoom", null, local: true);
        private void PlaybackFullscreen_Click(object sender, RoutedEventArgs e) => ToggleFullscreen(!_isFullscreen);
        private void PlaybackScrubber_DragStart(object sender, MouseButtonEventArgs e) => _scrubberDragging = true;
        private void PlaybackScrubber_DragEnd(object sender, MouseButtonEventArgs e)
        {
            _scrubberDragging = false;
            if (_lastVideoDuration > 0) SendPlayerCommand("seek", PlaybackScrubber.Value, local: true);
        }

        private void PlayerWatchlist_Click(object sender, RoutedEventArgs e)
        {
            if (string.IsNullOrEmpty(_currentPlayerUrl)) return;
            var existing = _library.Watchlist.FirstOrDefault(w => string.Equals(w.Url, _currentPlayerUrl, StringComparison.OrdinalIgnoreCase));
            if (existing != null) _library.RemoveFromWatchlist(existing.Id);
            else
            {
                var src = Routes.FindSource(_currentPlayerUrl);
                _library.AddToWatchlist(Routes.CleanTitle(_currentPlayerTitle, src), src?.Id ?? "netflix", _currentPlayerUrl);
            }
            UpdatePlayerWatchlistButton();
        }

        private void SyncCurrentPlayerMeta(CoreWebView2 core)
        {
            if (core == null) return;
            var sourceUrl = core.Source;
            if (!string.IsNullOrEmpty(sourceUrl)) _currentPlayerUrl = sourceUrl;
            _currentPlayerTitle = core.DocumentTitle;
            var src = Routes.FindSource(_currentPlayerUrl);
            if (src != null) _activeSourceId = src.Id;
            PlayerTitleText.Text = DisplayTitle(Routes.CleanTitle(_currentPlayerTitle, src));
            var srcIcon = LoadServiceIcon(src);
            PlayerSourceIcon.Source = srcIcon;
            PlayerSourceIcon.Visibility = srcIcon != null ? Visibility.Visible : Visibility.Collapsed;
            UpdatePlayerWatchlistButton();
            HighlightNav();
        }

        private async void CreateParty_Click(object sender, RoutedEventArgs e)
        {
            var liveUrl = PlayerWebView?.CoreWebView2?.Source;
            if (Routes.StreamingUrl(liveUrl) != null) _currentPlayerUrl = liveUrl;
            var hasVideo = !string.IsNullOrEmpty(_currentPlayerUrl) && Routes.StreamingUrl(_currentPlayerUrl) != null;
            var src = hasVideo ? Routes.FindSource(_currentPlayerUrl) : null;
            var roomName = CreateRoomNameBox.Text?.Trim();
            var mediaTitle = hasVideo ? Routes.CleanTitle(_currentPlayerTitle, src) : string.Empty;
            var ok = await _party.CreatePartyAsync(
                mediaTitle,
                hasVideo ? _currentPlayerUrl : string.Empty,
                src?.Id,
                hasVideo ? _lastVideoPos : 0,
                hasVideo && _lastVideoPlaying,
                string.IsNullOrEmpty(roomName) ? (string.IsNullOrEmpty(mediaTitle) ? "Watch Party" : mediaTitle) : roomName);
            if (ok) CreateRoomNameBox.Text = string.Empty;
        }

        private async void JoinParty_Click(object sender, RoutedEventArgs e) => await _party.JoinPartyAsync(JoinCodeBox.Text);

        private void PartyTabQueue_Click(object sender, RoutedEventArgs e)
        {
            _partyQueueTabSelected = true;
            UpdatePartyUi();
        }

        private void PartyTabChat_Click(object sender, RoutedEventArgs e)
        {
            _partyQueueTabSelected = false;
            UpdatePartyUi();
        }

        private async void AddToQueue_Click(object sender, RoutedEventArgs e)
        {
            var url = QueueUrlBox.Text?.Trim();
            if (string.IsNullOrEmpty(url)) return;
            var ok = await _party.AddToQueueAsync(_party.Code, null, url);
            if (ok) QueueUrlBox.Text = string.Empty;
        }

        private async void QueueUrlBox_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                var url = QueueUrlBox.Text?.Trim();
                if (string.IsNullOrEmpty(url)) return;
                var ok = await _party.AddToQueueAsync(_party.Code, null, url);
                if (ok) QueueUrlBox.Text = string.Empty;
            }
        }

        private async void AddCurrentPageToQueue_Click(object sender, RoutedEventArgs e)
        {
            var liveUrl = PlayerWebView?.CoreWebView2?.Source;
            var activeUrl = Routes.StreamingUrl(liveUrl) != null ? liveUrl : _currentPlayerUrl;
            if (string.IsNullOrEmpty(activeUrl)) return;
            var src = Routes.FindSource(activeUrl);
            var title = Routes.CleanTitle(_currentPlayerTitle, src);
            await _party.AddToQueueAsync(_party.Code, title, activeUrl, src?.Id);
        }

        private async void NextQueue_Click(object sender, RoutedEventArgs e) => await _party.AdvanceQueueAsync(_party.CurrentQueueItemId);

        private async void DeleteActiveRoom_Click(object sender, RoutedEventArgs e)
        {
            if (string.IsNullOrEmpty(_party.Code)) return;
            var res = MessageBox.Show(
                $"Delete \"{_party.RoomName}\"? This removes the room and its queue for everyone.",
                "Delete Watch Party Room",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning);
            if (res == MessageBoxResult.Yes)
            {
                await _party.DeleteRoomAsync(_party.Code);
            }
        }

        private async void CopyPartyCode_Click(object sender, RoutedEventArgs e)
        {
            if (string.IsNullOrEmpty(_party.Code)) return;
            try
            {
                Clipboard.SetText(Routes.StreamyOrigin + "/party/" + _party.Code);
                CopyPartyLinkButton.Content = "Copied";
                await Task.Delay(1800);
                CopyPartyLinkButton.Content = "Copy link";
            }
            catch { }
        }

        private async void LeaveParty_Click(object sender, RoutedEventArgs e) => await _party.LeavePartyAsync();
        private async void VoiceJoin_Click(object sender, RoutedEventArgs e) => await _party.JoinVoiceAsync();
        private async void VoiceMute_Click(object sender, RoutedEventArgs e) => await _party.ToggleMuteAsync();
        private async void VoiceLeave_Click(object sender, RoutedEventArgs e) => await _party.LeaveVoiceAsync();

        private async void SendChat_Click(object sender, RoutedEventArgs e)
        {
            var text = ChatInputBox.Text;
            ChatInputBox.Text = string.Empty;
            await _party.SendChatAsync(text);
        }

        private async void ChatInputBox_KeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                var text = ChatInputBox.Text;
                ChatInputBox.Text = string.Empty;
                await _party.SendChatAsync(text);
            }
        }

        private static void OpenExternal(string url)
        {
            var uri = Routes.TryParseUri(url);
            if (uri != null && string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
            {
                try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); } catch { }
            }
        }
    }
}

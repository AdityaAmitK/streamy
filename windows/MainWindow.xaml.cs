using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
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
        private readonly AdGuardEngine _adGuard = new AdGuardEngine();

        private CoreWebView2Environment _playerEnv;
        private bool _playerInitialized;
        private bool _adGuardEnabled = true;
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

        public MainWindow(string[] startupArgs)
        {
            InitializeComponent();
            App.EnableDarkTitleBar(this);
            ClampWindowToWorkArea();

            _library = new LibraryStore(_backend);
            _voice = new VoiceBridgeController(VoiceWebView);
            _party = new WatchPartyController(_backend, _voice);

            _backend.SessionChanged += () => Dispatcher.Invoke(() =>
            {
                UpdateAccountFooter();
                if (_backend.IsSignedIn)
                {
                    _ = _library.SyncNowAsync();
                    if (!string.IsNullOrEmpty(_pendingPartyCode))
                    {
                        var pending = _pendingPartyCode;
                        _pendingPartyCode = null;
                        OpenPartyDrawer();
                        JoinCodeBox.Text = pending;
                        _ = _party.JoinPartyAsync(pending);
                    }
                }
                if (_activeSection == "settings") RenderSettings();
            });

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
                if (_backend.IsSignedIn) _ = _library.SyncNowAsync();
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
            SidebarColumn.Width = new GridLength(_sidebarVisible ? 228 : 0);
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
                        if (_backend.IsSignedIn)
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

        private void BuildSourcesSidebar()
        {
            SourcesNavList.Children.Clear();
            var baseDir = AppDomain.CurrentDomain.BaseDirectory;
            for (int i = 0; i < Routes.BuiltInSources.Length; i++)
            {
                var src = Routes.BuiltInSources[i];
                var idx = i + 1;
                var btn = new Button
                {
                    Style = (Style)FindResource("SidebarNavButton"),
                    Tag = "source:" + src.Id,
                };

                var dock = new DockPanel { LastChildFill = true, Width = 180 };
                var hint = new TextBlock
                {
                    Text = "Ctrl+" + idx,
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(0x6E, 0x6E, 0x7C)),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                DockPanel.SetDock(hint, Dock.Right);
                dock.Children.Add(hint);

                var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var iconPath = Path.Combine(baseDir, "assets", "services", src.IconFile);
                if (File.Exists(iconPath))
                {
                    try
                    {
                        row.Children.Add(new Image
                        {
                            Source = new BitmapImage(new Uri(iconPath)),
                            Width = 18,
                            Height = 18,
                            Margin = new Thickness(0, 0, 9, 0),
                        });
                    }
                    catch { }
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
                AccountNameText.Text = !string.IsNullOrWhiteSpace(_backend.CurrentUser.Name)
                    ? _backend.CurrentUser.Name
                    : _backend.CurrentUser.Email;
                SyncStatusText.Text = _library.SyncStatus;
                AccountActionButton.Content = "Sync";
            }
            else
            {
                AccountNameText.Text = "Not signed in";
                SyncStatusText.Text = "Local library";
                AccountActionButton.Content = "Sign In";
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
                if (child is Button b && b.Tag is string t && t.StartsWith("source:", StringComparison.Ordinal))
                {
                    var id = t.Substring("source:".Length);
                    b.Background = (_activeSection == "player" && _activeSourceId == id)
                        ? new SolidColorBrush(Color.FromRgb(0x2A, 0x2A, 0x36))
                        : Brushes.Transparent;
                }
            }
        }

        private void ShowSection(string section)
        {
            _activeSection = section;
            DetailOverlay.Visibility = Visibility.Collapsed;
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

        private void RenderHome()
        {
            LibraryContent.Children.Clear();

            var continuing = _library.History.Where(h => h.IsInProgress).Take(8).ToList();
            if (continuing.Count > 0)
            {
                LibraryContent.Children.Add(MakeSubheading("Continue Watching"));
                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 20) };
                foreach (var h in continuing) wrap.Children.Add(MakeHistoryCard(h));
                LibraryContent.Children.Add(wrap);
            }

            var toWatch = _library.Watchlist.Where(w => !w.IsWatched).Take(8).ToList();
            if (toWatch.Count > 0)
            {
                LibraryContent.Children.Add(MakeSubheading("From Your Watchlist"));
                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 20) };
                foreach (var w in toWatch) wrap.Children.Add(MakeWatchlistCard(w));
                LibraryContent.Children.Add(wrap);
            }

            if (!_catalogLoaded)
            {
                LibraryContent.Children.Add(MakeSubheading("Popular Movies"));
                LibraryContent.Children.Add(new TextBlock { Text = "Loading catalog…", Foreground = (Brush)FindResource("TextSecondary"), FontSize = 13 });
                return;
            }

            if (_popularMovies.Count == 0 && _popularShows.Count == 0)
            {
                LibraryContent.Children.Add(MakeSubheading("Discover"));
                var errRow = new StackPanel { Orientation = Orientation.Horizontal };
                errRow.Children.Add(new TextBlock { Text = "Couldn't load catalog right now. ", Foreground = (Brush)FindResource("TextSecondary"), VerticalAlignment = VerticalAlignment.Center, FontSize = 13 });
                var retry = new Button { Content = "Retry", Style = (Style)FindResource("SecondaryButton"), Margin = new Thickness(6, 0, 0, 0) };
                retry.Click += async (s, e) => { _catalogLoaded = false; RenderHome(); await LoadDiscoverAsync(); };
                errRow.Children.Add(retry);
                LibraryContent.Children.Add(errRow);
                return;
            }

            if (_popularMovies.Count > 0)
            {
                LibraryContent.Children.Add(MakeSubheading("Popular Movies"));
                var wrap = new WrapPanel { Margin = new Thickness(0, 0, 0, 20) };
                foreach (var item in _popularMovies.Take(12)) wrap.Children.Add(MakeCatalogCard(item));
                LibraryContent.Children.Add(wrap);
            }

            if (_popularShows.Count > 0)
            {
                LibraryContent.Children.Add(MakeSubheading("Popular TV Shows"));
                var wrap = new WrapPanel();
                foreach (var item in _popularShows.Take(12)) wrap.Children.Add(MakeCatalogCard(item));
                LibraryContent.Children.Add(wrap);
            }
        }

        private void RenderSearch()
        {
            LibraryContent.Children.Clear();

            var bar = new DockPanel { LastChildFill = true, MaxWidth = 540, HorizontalAlignment = HorizontalAlignment.Left, Margin = new Thickness(0, 0, 0, 20) };
            var goBtn = new Button { Content = "Search", Style = (Style)FindResource("PrimaryButton"), Margin = new Thickness(8, 0, 0, 0) };
            DockPanel.SetDock(goBtn, Dock.Right);
            var box = new TextBox
            {
                Text = _lastSearchQuery,
                Width = 400,
                Background = new SolidColorBrush(Color.FromRgb(0x1C, 0x1C, 0x22)),
                Foreground = (Brush)FindResource("TextPrimary"),
                CaretBrush = (Brush)FindResource("AccentBrush"),
                BorderBrush = (Brush)FindResource("BorderSubtle"),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 8, 10, 8),
                FontSize = 13.5,
            };
            goBtn.Click += async (s, e) => await RunSearchAsync(box.Text);
            box.KeyDown += async (s, e) => { if (e.Key == Key.Enter) await RunSearchAsync(box.Text); };
            bar.Children.Add(goBtn);
            bar.Children.Add(box);
            LibraryContent.Children.Add(bar);

            if (_searchResults.Count == 0)
            {
                var hint = string.IsNullOrWhiteSpace(_lastSearchQuery)
                    ? "Search movies and TV shows to see where they stream."
                    : "No results found for \"" + _lastSearchQuery + "\".";
                LibraryContent.Children.Add(new TextBlock { Text = hint, Foreground = (Brush)FindResource("TextSecondary"), FontSize = 13 });
            }
            else
            {
                var wrap = new WrapPanel();
                foreach (var item in _searchResults) wrap.Children.Add(MakeCatalogCard(item));
                LibraryContent.Children.Add(wrap);
            }
        }

        private async Task RunSearchAsync(string query)
        {
            _lastSearchQuery = (query ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(_lastSearchQuery)) return;
            ShowSection("search");
            _searchResults = await _backend.FetchTmdbListAsync("search/multi?language=en-US&query=" + Uri.EscapeDataString(_lastSearchQuery));
            if (_activeSection == "search") RenderSearch();
        }

        private void RenderWatchlist()
        {
            LibraryContent.Children.Clear();

            var filters = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 18) };
            filters.Children.Add(MakeFilterButton("All", "all"));
            filters.Children.Add(MakeFilterButton("To Watch", "unwatched"));
            filters.Children.Add(MakeFilterButton("Watched", "watched"));
            LibraryContent.Children.Add(filters);

            var items = _library.Watchlist.Where(w =>
                _watchlistFilter == "all" ||
                (_watchlistFilter == "unwatched" && !w.IsWatched) ||
                (_watchlistFilter == "watched" && w.IsWatched)).ToList();

            if (items.Count == 0)
            {
                LibraryContent.Children.Add(new TextBlock
                {
                    Text = "Your watchlist is empty. Right-click any poster (in Library or inside Netflix/Prime/Hotstar) or click '+ Watchlist' in the player.",
                    Foreground = (Brush)FindResource("TextSecondary"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                });
            }
            else
            {
                var wrap = new WrapPanel();
                foreach (var w in items) wrap.Children.Add(MakeWatchlistCard(w));
                LibraryContent.Children.Add(wrap);
            }
        }

        private Button MakeFilterButton(string label, string key)
        {
            var btn = new Button
            {
                Content = label,
                Style = (Style)FindResource(_watchlistFilter == key ? "PrimaryButton" : "SecondaryButton"),
                Margin = new Thickness(0, 0, 8, 0),
            };
            btn.Click += (s, e) => { _watchlistFilter = key; RenderWatchlist(); };
            return btn;
        }

        private void RenderHistory()
        {
            LibraryContent.Children.Clear();

            if (_library.History.Count == 0)
            {
                LibraryContent.Children.Add(new TextBlock
                {
                    Text = "No playback history yet. Watch something in any source and your progress will sync here.",
                    Foreground = (Brush)FindResource("TextSecondary"),
                    FontSize = 13,
                });
                return;
            }

            var wrap = new WrapPanel();
            foreach (var h in _library.History) wrap.Children.Add(MakeHistoryCard(h));
            LibraryContent.Children.Add(wrap);
        }

        private void RenderSettings()
        {
            LibraryContent.Children.Clear();

            var card = new Border
            {
                Background = (Brush)FindResource("BgCard"),
                BorderBrush = (Brush)FindResource("BorderSubtle"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(12),
                Padding = new Thickness(20),
                MaxWidth = 560,
                HorizontalAlignment = HorizontalAlignment.Left,
            };
            var stack = new StackPanel();

            stack.Children.Add(new TextBlock { Text = "Account & Sync", FontSize = 15, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 6) });
            var status = _backend.IsSignedIn
                ? "Signed in as " + (_backend.CurrentUser?.Email ?? _backend.CurrentUser?.Name) + " · " + _library.SyncStatus
                : "Sign in with Google to sync your Watchlist, History, and Watch Parties with Mac, iOS, and Web.";
            stack.Children.Add(new TextBlock { Text = status, Foreground = (Brush)FindResource("TextSecondary"), FontSize = 12.5, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 0, 0, 12) });

            var acctBtns = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 20) };
            if (_backend.IsSignedIn)
            {
                var syncBtn = new Button { Content = "Sync Now", Style = (Style)FindResource("PrimaryButton"), Margin = new Thickness(0, 0, 8, 0) };
                syncBtn.Click += async (s, e) => await _library.SyncNowAsync(resetCursor: true);
                var outBtn = new Button { Content = "Sign Out", Style = (Style)FindResource("SecondaryButton") };
                outBtn.Click += (s, e) => _backend.SignOut();
                acctBtns.Children.Add(syncBtn);
                acctBtns.Children.Add(outBtn);
            }
            else
            {
                var inBtn = new Button { Content = "Sign In with Google", Style = (Style)FindResource("PrimaryButton") };
                inBtn.Click += async (s, e) =>
                {
                    var err = await _backend.SignInAsync();
                    if (!string.IsNullOrEmpty(err)) MessageBox.Show(err, "Streamy Sign-In", MessageBoxButton.OK, MessageBoxImage.Warning);
                };
                acctBtns.Children.Add(inBtn);
            }
            stack.Children.Add(acctBtns);

            stack.Children.Add(new TextBlock { Text = "Player & Privacy", FontSize = 15, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 8) });
            var adCheck = new CheckBox
            {
                Content = "Enable AdGuard ad-blocking in streaming player",
                IsChecked = _adGuardEnabled,
                Foreground = (Brush)FindResource("TextPrimary"),
                FontSize = 13,
                Margin = new Thickness(0, 0, 0, 14),
            };
            adCheck.Checked += (s, e) => _adGuardEnabled = true;
            adCheck.Unchecked += (s, e) => _adGuardEnabled = false;
            stack.Children.Add(adCheck);

            stack.Children.Add(new TextBlock { Text = "Streaming Region", FontSize = 13, Foreground = (Brush)FindResource("TextSecondary"), Margin = new Thickness(0, 0, 0, 6) });
            var regionRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 0, 0, 18) };
            foreach (var r in new[] { "IN", "US", "GB", "CA" })
            {
                var code = r;
                var rb = new Button
                {
                    Content = code,
                    Style = (Style)FindResource(_region == code ? "PrimaryButton" : "SecondaryButton"),
                    Margin = new Thickness(0, 0, 8, 0),
                };
                rb.Click += async (s, e) => { _region = code; RenderSettings(); await LoadDiscoverAsync(); };
                regionRow.Children.Add(rb);
            }
            stack.Children.Add(regionRow);

            stack.Children.Add(new TextBlock { Text = "Keyboard Shortcuts", FontSize = 14, FontWeight = FontWeights.SemiBold, Margin = new Thickness(0, 0, 0, 6) });
            stack.Children.Add(new TextBlock
            {
                Text = "Ctrl+S / Ctrl+\\ — Toggle sidebar   ·   Ctrl+K — Search   ·   Ctrl+1..7 — Open source\nAlt+Ctrl+P — Play/Pause   ·   Alt+Ctrl+← / → — Seek ±10s",
                Foreground = (Brush)FindResource("TextSecondary"),
                FontSize = 12,
                Margin = new Thickness(0, 0, 0, 16),
            });

            stack.Children.Add(new TextBlock
            {
                Text = "Streamy for Windows 0.9.0 · Native WPF + Microsoft Edge WebView2 (PlayReady + Widevine DRM)",
                Foreground = (Brush)FindResource("TextSecondary"),
                FontSize = 11.5,
            });

            card.Child = stack;
            LibraryContent.Children.Add(card);
        }

        private Border MakeCatalogCard(CatalogItem item)
        {
            var card = MakePosterCardBase(item.Title, item.Year + (item.Rating > 0 ? " · ★ " + item.Rating.ToString("0.0") : string.Empty), item.PosterUrl, 0);
            card.MouseLeftButtonUp += (s, e) => _ = ShowTitleDetailAsync(item);

            var menu = new ContextMenu();
            var openItem = new MenuItem { Header = "View Streaming Options" };
            openItem.Click += (s, e) => _ = ShowTitleDetailAsync(item);
            menu.Items.Add(openItem);

            var tmdbUrl = "https://www.themoviedb.org/" + item.MediaType + "/" + item.TmdbId;
            var addWl = new MenuItem { Header = "Add to Watchlist" };
            addWl.Click += (s, e) => _library.AddToWatchlist(item.Title, item.ServiceId ?? "netflix", item.DirectUrl ?? tmdbUrl, item.PosterUrl);
            menu.Items.Add(addWl);

            card.ContextMenu = menu;
            return card;
        }

        private Border MakeWatchlistCard(WatchlistItem item)
        {
            var src = Routes.FindSourceById(item.Service) ?? Routes.FindSource(item.Url);
            var sub = (src?.Name ?? item.Service) + (item.IsWatched ? " · Watched" : string.Empty);
            var card = MakePosterCardBase(item.Title, sub, item.Artwork, 0);
            card.MouseLeftButtonUp += (s, e) => OpenStreamingUrl(item.Url);

            var menu = new ContextMenu();
            var play = new MenuItem { Header = "Play in Streamy" };
            play.Click += (s, e) => OpenStreamingUrl(item.Url);
            menu.Items.Add(play);

            var partyItem = new MenuItem { Header = "Start Watch Party" };
            partyItem.Click += async (s, e) =>
            {
                OpenStreamingUrl(item.Url);
                OpenPartyDrawer();
                await _party.CreatePartyAsync(item.Title, item.Url, item.Service, 0, false);
            };
            menu.Items.Add(partyItem);

            var toggleWatched = new MenuItem { Header = item.IsWatched ? "Mark as Unwatched" : "Mark as Watched" };
            toggleWatched.Click += (s, e) => _library.ToggleWatched(item.Id);
            menu.Items.Add(toggleWatched);

            var copy = new MenuItem { Header = "Copy Link" };
            copy.Click += (s, e) => { try { Clipboard.SetText(item.Url); } catch { } };
            menu.Items.Add(copy);

            menu.Items.Add(new Separator());
            var remove = new MenuItem { Header = "Remove from Watchlist" };
            remove.Click += (s, e) => _library.RemoveFromWatchlist(item.Id);
            menu.Items.Add(remove);

            card.ContextMenu = menu;
            return card;
        }

        private Border MakeHistoryCard(HistoryItem item)
        {
            var src = Routes.FindSourceById(item.Service) ?? Routes.FindSource(item.Url);
            var sub = src?.Name ?? item.Service;
            var card = MakePosterCardBase(item.Title, sub, item.Artwork, item.Progress);
            card.MouseLeftButtonUp += (s, e) => OpenStreamingUrl(item.Url);

            var menu = new ContextMenu();
            var resume = new MenuItem { Header = "Resume in Streamy" };
            resume.Click += (s, e) => OpenStreamingUrl(item.Url);
            menu.Items.Add(resume);

            var addWl = new MenuItem { Header = "Add to Watchlist" };
            addWl.Click += (s, e) => _library.AddToWatchlist(item.Title, item.Service, item.Url, item.Artwork);
            menu.Items.Add(addWl);

            menu.Items.Add(new Separator());
            var remove = new MenuItem { Header = "Remove from History" };
            remove.Click += (s, e) => _library.RemoveHistory(item.Id);
            menu.Items.Add(remove);

            card.ContextMenu = menu;
            return card;
        }

        private Border MakePosterCardBase(string title, string subtitle, string imageUrl, double progress)
        {
            var card = new Border
            {
                Width = 148,
                Margin = new Thickness(0, 0, 12, 14),
                Background = (Brush)FindResource("BgCard"),
                BorderBrush = (Brush)FindResource("BorderSubtle"),
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Cursor = Cursors.Hand,
            };
            card.MouseEnter += (s, e) => card.Background = (Brush)FindResource("BgCardHover");
            card.MouseLeave += (s, e) => card.Background = (Brush)FindResource("BgCard");

            var stack = new StackPanel();
            var imgHost = new Grid { Height = 204, Background = new SolidColorBrush(Color.FromRgb(0x18, 0x18, 0x20)), ClipToBounds = true };
            if (!string.IsNullOrEmpty(imageUrl))
            {
                try
                {
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.UriSource = new Uri(imageUrl);
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.EndInit();
                    imgHost.Children.Add(new Image { Source = bmp, Stretch = Stretch.UniformToFill });
                }
                catch { }
            }
            else
            {
                imgHost.Children.Add(new TextBlock
                {
                    Text = title,
                    Foreground = (Brush)FindResource("TextSecondary"),
                    TextWrapping = TextWrapping.Wrap,
                    TextAlignment = TextAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(10),
                    FontSize = 12,
                });
            }

            if (progress > 0.02)
            {
                var track = new Border { Height = 4, VerticalAlignment = VerticalAlignment.Bottom, Background = new SolidColorBrush(Color.FromArgb(0xAA, 0x00, 0x00, 0x00)) };
                var fill = new Border { Height = 4, Width = 146 * progress, HorizontalAlignment = HorizontalAlignment.Left, Background = (Brush)FindResource("AccentBrush") };
                track.Child = fill;
                imgHost.Children.Add(track);
            }

            stack.Children.Add(imgHost);

            var meta = new StackPanel { Margin = new Thickness(9, 8, 9, 9) };
            meta.Children.Add(new TextBlock
            {
                Text = title,
                FontSize = 12.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = (Brush)FindResource("TextPrimary"),
                TextTrimming = TextTrimming.CharacterEllipsis,
            });
            meta.Children.Add(new TextBlock
            {
                Text = subtitle ?? string.Empty,
                FontSize = 11,
                Foreground = (Brush)FindResource("TextSecondary"),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0),
            });
            stack.Children.Add(meta);
            card.Child = stack;
            return card;
        }

        private async Task ShowTitleDetailAsync(CatalogItem item)
        {
            DetailOverlayContent.Children.Clear();
            DetailOverlay.Visibility = Visibility.Visible;

            var top = new DockPanel { LastChildFill = true, Margin = new Thickness(0, 0, 0, 12) };
            var closeBtn = new Button { Content = "✕", Style = (Style)FindResource("SecondaryButton"), Padding = new Thickness(8, 3, 8, 3) };
            closeBtn.Click += (s, e) => DetailOverlay.Visibility = Visibility.Collapsed;
            DockPanel.SetDock(closeBtn, Dock.Right);
            top.Children.Add(closeBtn);
            top.Children.Add(new TextBlock { Text = item.Title + (string.IsNullOrEmpty(item.Year) ? string.Empty : " (" + item.Year + ")"), FontSize = 18, FontWeight = FontWeights.Bold, TextWrapping = TextWrapping.Wrap });
            DetailOverlayContent.Children.Add(top);

            if (!string.IsNullOrEmpty(item.Overview))
            {
                DetailOverlayContent.Children.Add(new TextBlock
                {
                    Text = item.Overview,
                    Foreground = (Brush)FindResource("TextSecondary"),
                    FontSize = 13,
                    TextWrapping = TextWrapping.Wrap,
                    Margin = new Thickness(0, 0, 0, 16),
                });
            }

            var providersPanel = new WrapPanel { Margin = new Thickness(0, 0, 0, 14) };
            providersPanel.Children.Add(new TextBlock { Text = "Checking streaming availability…", Foreground = (Brush)FindResource("TextSecondary"), FontSize = 12.5 });
            DetailOverlayContent.Children.Add(providersPanel);

            var links = await _backend.FetchWatchLinksAsync(item.MediaType, item.TmdbId, _region);
            providersPanel.Children.Clear();

            if (links.Count == 0)
            {
                providersPanel.Children.Add(new TextBlock
                {
                    Text = "No direct stream link found for region " + _region + ". Open a source from the sidebar to search directly.",
                    Foreground = (Brush)FindResource("TextSecondary"),
                    FontSize = 12.5,
                    TextWrapping = TextWrapping.Wrap,
                });
            }
            else
            {
                foreach (var link in links)
                {
                    var l = link;
                    var playBtn = new Button
                    {
                        Content = "Watch on " + l.Name,
                        Style = (Style)FindResource("PrimaryButton"),
                        Margin = new Thickness(0, 0, 8, 8),
                    };
                    playBtn.Click += (s, e) =>
                    {
                        DetailOverlay.Visibility = Visibility.Collapsed;
                        OpenStreamingUrl(l.Url);
                    };
                    providersPanel.Children.Add(playBtn);
                }

                var first = links[0];
                var wlBtn = new Button
                {
                    Content = "+ Add to Watchlist",
                    Style = (Style)FindResource("SecondaryButton"),
                    Margin = new Thickness(0, 0, 8, 8),
                };
                wlBtn.Click += (s, e) =>
                {
                    _library.AddToWatchlist(item.Title, first.ServiceId, first.Url, item.PosterUrl);
                    wlBtn.Content = "Saved in Watchlist";
                };
                providersPanel.Children.Add(wlBtn);
            }
        }

        // Embedded WebView2 Player

        private void OpenSource(SourceDefinition source)
        {
            _activeSourceId = source.Id;
            OpenStreamingUrl(source.HomeUrl);
        }

        private async void OpenStreamingUrl(string rawUrl)
        {
            var uri = Routes.TryParseUri(rawUrl);
            if (uri == null || !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return;

            var src = Routes.FindSource(rawUrl);
            if (src != null) _activeSourceId = src.Id;
            _currentPlayerUrl = uri.AbsoluteUri;
            ShowSection("player");

            if (!_playerInitialized)
            {
                await InitializePlayerAsync();
            }

            if (PlayerWebView.CoreWebView2 != null)
            {
                PlayerWebView.CoreWebView2.Navigate(uri.AbsoluteUri);
            }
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
                core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);

                core.WebResourceRequested += (s, e) =>
                {
                    if (!_adGuardEnabled) return;
                    var page = core.Source;
                    if (Routes.StreamingUrl(page) != null && _adGuard.ShouldBlock(e.Request.Uri, page, e.ResourceContext))
                    {
                        e.Response = core.Environment.CreateWebResourceResponse(null, 403, "Blocked", string.Empty);
                    }
                };

                // Custom right-click menu inside Netflix / Prime Video / Hotstar / YouTube (poster & page Save to Watchlist + Watch Party)
                core.ContextMenuRequested += (s, e) =>
                {
                    var targetUrl = !string.IsNullOrEmpty(e.ContextMenuTarget.LinkUri) ? e.ContextMenuTarget.LinkUri : core.Source;
                    var src = Routes.FindSource(targetUrl);
                    if (src == null) return;

                    var saveTitle = !string.IsNullOrEmpty(e.ContextMenuTarget.LinkText)
                        ? e.ContextMenuTarget.LinkText.Trim()
                        : Routes.CleanTitle(core.DocumentTitle, src);
                    var artwork = e.ContextMenuTarget.SourceUri;

                    var saveItem = core.Environment.CreateContextMenuItem(
                        _library.IsInWatchlist(targetUrl) ? "In Streamy Watchlist ✓" : "Save to Streamy Watchlist",
                        null,
                        CoreWebView2ContextMenuItemKind.Command);
                    saveItem.CustomItemSelected += (sender2, args2) =>
                    {
                        Dispatcher.Invoke(() =>
                        {
                            _library.AddToWatchlist(saveTitle, src.Id, targetUrl, artwork);
                            UpdatePlayerWatchlistButton();
                        });
                    };

                    var partyItem = core.Environment.CreateContextMenuItem(
                        "Start Watch Party Here",
                        null,
                        CoreWebView2ContextMenuItemKind.Command);
                    partyItem.CustomItemSelected += (sender2, args2) =>
                    {
                        Dispatcher.Invoke(async () =>
                        {
                            OpenPartyDrawer();
                            await _party.CreatePartyAsync(saveTitle, targetUrl, src.Id, _lastVideoPos, _lastVideoPlaying);
                        });
                    };

                    var sep = core.Environment.CreateContextMenuItem(string.Empty, null, CoreWebView2ContextMenuItemKind.Separator);
                    e.MenuItems.Insert(0, saveItem);
                    e.MenuItems.Insert(1, partyItem);
                    e.MenuItems.Insert(2, sep);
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

                if (channel == "ready")
                {
                    var uri = Routes.StreamingUrl(pageUrl);
                    if (uri != null && _adGuardEnabled)
                    {
                        var payload = _adGuard.PayloadForHost(uri.Host);
                        var msg = JsonSerializer.Serialize(new
                        {
                            channel = "payload",
                            payload = new
                            {
                                css = payload.Css,
                                scriptlets = payload.Scriptlets,
                                imaStub = payload.ImaStub,
                                netflixSeek = payload.NetflixSeek,
                            }
                        });
                        core.PostWebMessageAsJson(msg);
                    }
                }
                else if (channel == "state" && root.TryGetProperty("payload", out var st) && st.ValueKind == JsonValueKind.Object)
                {
                    var frameId = root.TryGetProperty("frameId", out var fid) && fid.ValueKind == JsonValueKind.String ? fid.GetString() : null;
                    var pageTitle = root.TryGetProperty("title", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() : core.DocumentTitle;
                    var type = st.TryGetProperty("type", out var tp) ? tp.GetString() : null;
                    var hasVideo = st.TryGetProperty("hasVideo", out var hv) && hv.ValueKind == JsonValueKind.True;
                    var ready = st.TryGetProperty("ready", out var rdy) && rdy.ValueKind == JsonValueKind.True;
                    var pos = st.TryGetProperty("currentTime", out var ct) && ct.TryGetDouble(out var ctv) ? ctv : 0;
                    var dur = st.TryGetProperty("duration", out var d) && d.TryGetDouble(out var dv) ? dv : 0;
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
                        _library.RecordHistory(src.Id, pageUrl, Routes.CleanTitle(pageTitle, src), pos, dur, !paused);
                    }

                    if (!ad && _party.IsInParty)
                    {
                        if (type == "MEDIA_EVENT")
                        {
                            _ = _party.BroadcastLocalPlaybackAsync(!paused, pos, rate);
                        }
                        else if (ready)
                        {
                            _party.OnPlayerReady(pageUrl, pos, !paused);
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
            BtnPlayPause.Content = playing ? "⏸ Pause" : "▶ Play";
            BtnMute.Content = muted ? "🔇" : "🔊";
            BtnZoom.Content = zoom ? "Fit" : "Fill";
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
                SidebarColumn.Width = new GridLength(_sidebarVisible ? 228 : 0);
                PlayerToolbar.Visibility = Visibility.Visible;
                PlayerToolbarRow.Height = new GridLength(44);
                PlaybackBar.Visibility = Visibility.Visible;
                PlaybackBarRow.Height = new GridLength(48);
            }
        }

        private void UpdatePlayerWatchlistButton()
        {
            bool saved = _library.IsInWatchlist(_currentPlayerUrl);
            PlayerWatchlistButton.Content = saved ? "✓ In Watchlist" : "+ Watchlist";
        }

        // Watch Party + Voice UI

        private void OpenPartyDrawer()
        {
            PartyDrawer.Visibility = Visibility.Visible;
            PartyColumn.Width = new GridLength(320);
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
                RoomCodeText.Text = _party.Code;
                RoomTitleText.Text = _party.Title ?? "Watch Party";
                RoomControlHintText.Text = "Anyone in the room can control playback";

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
                    VoiceStatusText.Text = "Voice Connected";
                    VoiceStatusText.Foreground = new SolidColorBrush(Color.FromRgb(0x4A, 0xDE, 0x80));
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
                    VoiceStatusText.Text = "Voice Call";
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
                    var label = m.DisplayName + (m.VoiceJoined ? (m.VoiceMuted ? " 🔇" : " 🎙") : string.Empty);
                    var chip = new Border
                    {
                        Background = new SolidColorBrush(speaking ? Color.FromRgb(0x1D, 0x3A, 0x2A) : Color.FromRgb(0x24, 0x24, 0x30)),
                        BorderBrush = new SolidColorBrush(speaking ? Color.FromRgb(0x4A, 0xDE, 0x80) : Colors.Transparent),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(10),
                        Padding = new Thickness(8, 3, 8, 3),
                        Margin = new Thickness(0, 0, 6, 6),
                        Child = new TextBlock { Text = label, FontSize = 11.5, Foreground = (Brush)FindResource("TextPrimary") },
                    };
                    RoomMembersPanel.Children.Add(chip);
                }

                ChatMessagesPanel.Children.Clear();
                foreach (var msg in _party.Messages)
                {
                    var line = new StackPanel { Margin = new Thickness(0, 0, 0, 6) };
                    if (!string.IsNullOrEmpty(msg.SenderName))
                    {
                        line.Children.Add(new TextBlock { Text = msg.SenderName, FontSize = 10.5, FontWeight = FontWeights.SemiBold, Foreground = (Brush)FindResource("AccentBrush") });
                    }
                    line.Children.Add(new TextBlock { Text = msg.Body, FontSize = 12.5, Foreground = (Brush)FindResource("TextPrimary"), TextWrapping = TextWrapping.Wrap });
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
            if (Keyboard.Modifiers == ModifierKeys.Control)
            {
                if (e.Key == Key.K)
                {
                    if (!_sidebarVisible) ToggleSidebar();
                    SidebarSearchBox.Focus();
                    e.Handled = true;
                }
                else if (e.Key == Key.S || e.Key == Key.Oem5) // Ctrl+S or Ctrl+\
                {
                    ToggleSidebar();
                    e.Handled = true;
                }
                else if (e.Key >= Key.D1 && e.Key <= Key.D7)
                {
                    int idx = e.Key - Key.D1;
                    if (idx >= 0 && idx < Routes.BuiltInSources.Length)
                    {
                        OpenSource(Routes.BuiltInSources[idx]);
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
                if (DetailOverlay.Visibility == Visibility.Visible) DetailOverlay.Visibility = Visibility.Collapsed;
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
                var err = await _backend.SignInAsync();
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
            PlayerTitleText.Text = Routes.CleanTitle(_currentPlayerTitle, src);
            UpdatePlayerWatchlistButton();
            HighlightNav();
        }

        private async void CreateParty_Click(object sender, RoutedEventArgs e)
        {
            var liveUrl = PlayerWebView?.CoreWebView2?.Source;
            if (Routes.StreamingUrl(liveUrl) != null) _currentPlayerUrl = liveUrl;
            if (string.IsNullOrEmpty(_currentPlayerUrl) || Routes.StreamingUrl(_currentPlayerUrl) == null)
            {
                PartyErrorText.Text = "Open a video in Netflix, Prime Video, Hotstar, or YouTube first.";
                return;
            }
            var src = Routes.FindSource(_currentPlayerUrl);
            await _party.CreatePartyAsync(Routes.CleanTitle(_currentPlayerTitle, src), _currentPlayerUrl, src?.Id ?? "netflix", _lastVideoPos, _lastVideoPlaying);
        }

        private async void JoinParty_Click(object sender, RoutedEventArgs e) => await _party.JoinPartyAsync(JoinCodeBox.Text);

        private async void CopyPartyCode_Click(object sender, RoutedEventArgs e)
        {
            if (string.IsNullOrEmpty(_party.Code)) return;
            try
            {
                Clipboard.SetText(Routes.StreamyOrigin + "/party/" + _party.Code);
                CopyPartyLinkButton.Content = "Copied";
                await Task.Delay(1800);
                CopyPartyLinkButton.Content = "Copy Link";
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

        private static TextBlock MakeSubheading(string text) => new TextBlock
        {
            Text = text,
            FontSize = 15.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromRgb(0xD8, 0xD8, 0xE2)),
            Margin = new Thickness(0, 0, 0, 12),
        };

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

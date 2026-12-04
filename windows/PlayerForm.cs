using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace Streamy
{
    internal sealed class PlayerController
    {
        private sealed class PartyState
        {
            public string Code;
            public string Media;
            public string MediaUrl;
            public string NetflixWatch;
            public string PreviousMedia;
        }

        private sealed class PlaybackProgress
        {
            public double CurrentTime;
            public double Duration;
            public bool Paused;
            public long AtMs;
        }

        private sealed class MismatchState
        {
            public string Media;
            public string Url;
            public bool Advanced;
            public bool Reported;
            public bool ReportedProgress;
            public long LastReportedAt;
        }

        private readonly Action<object> _notifyMain;
        private readonly AdGuardEngine _adGuard = new AdGuardEngine();
        private Form _window;
        private WebView2 _webView;
        private CoreWebView2Environment _environment;
        private bool _isLoadingMainFrame;
        private bool _isFullscreen;
        private FormWindowState _savedWindowState;
        private FormBorderStyle _savedBorderStyle;
        private Rectangle _savedBounds;
        private Uri _openedUrl;
        private Uri _pendingUrl;
        private PartyState _party;
        private bool _attached;
        private PlaybackProgress _lastPlayback;
        private MismatchState _mismatch;

        public PlayerController(Action<object> notifyMain)
        {
            _notifyMain = notifyMain;
        }

        private void Notify(object message)
        {
            _notifyMain(message);
        }

        private void SetAttached(bool attached)
        {
            if (_attached == attached) return;
            _attached = attached;
            Notify(new { type = attached ? "TAB_ATTACHED" : "TAB_DETACHED" });
        }

        private bool MatchesPartyMedia(string media)
        {
            return media != null && _party != null && media == _party.Media;
        }

        private bool CanStartNetflixWatch(string media)
        {
            if (_party == null || !_party.Media.StartsWith("netflix:title/", StringComparison.Ordinal)) return false;
            if (!string.IsNullOrEmpty(_party.NetflixWatch)) return false;
            if (media == null || !media.StartsWith("netflix:watch/", StringComparison.Ordinal)) return false;
            if (media == _party.PreviousMedia) return false;
            return _attached || (_openedUrl != null && Routes.MediaKey(_openedUrl.AbsoluteUri) == _party.Media);
        }

        private string CurrentPlayerUrl()
        {
            if (_webView?.CoreWebView2 == null) return string.Empty;
            return _webView.CoreWebView2.Source ?? string.Empty;
        }

        private void RefreshAttachment()
        {
            var url = CurrentPlayerUrl();
            SetAttached(_webView?.CoreWebView2 != null && !_isLoadingMainFrame && MatchesPartyMedia(Routes.MediaKey(url)));
        }

        private void ClearMismatch()
        {
            if (_mismatch != null && _mismatch.Reported && !_attached)
            {
                Notify(new { type = "TAB_DETACHED" });
            }
            _mismatch = null;
        }

        private void UpdatePartyMedia(string code, string media, string mediaUrl)
        {
            var previous = _party != null && _party.Code == code ? _party : null;
            if (previous != null && previous.Media == media)
            {
                previous.MediaUrl = mediaUrl;
                RefreshAttachment();
                return;
            }

            var currentUrl = _openedUrl != null ? _openedUrl.AbsoluteUri : CurrentPlayerUrl();
            var playerMedia = Routes.MediaKey(currentUrl);
            bool shouldFollow = previous != null && playerMedia != media
                && (MatchesPartyMedia(playerMedia) || (playerMedia != null && playerMedia == previous.NetflixWatch));

            LeaveParty();
            _party = new PartyState
            {
                Code = code,
                Media = media,
                MediaUrl = mediaUrl,
                PreviousMedia = previous != null ? (previous.NetflixWatch ?? previous.Media) : null,
            };

            if (shouldFollow) Open(mediaUrl);
            else RefreshAttachment();
        }

        public void LeaveParty()
        {
            _party = null;
            _lastPlayback = null;
            ClearMismatch();
            SetAttached(false);
        }

        public void Close()
        {
            if (_window != null && !_window.IsDisposed)
            {
                _window.Close();
            }
        }

        public void ReceivePartyMessage(JsonElement root)
        {
            var type = GetString(root, "type");
            var code = GetString(root, "code");
            var mediaUrl = GetString(root, "mediaUrl");
            var url = GetString(root, "url");
            var action = GetString(root, "action");
            var commandId = GetString(root, "commandId");
            var requestId = GetString(root, "requestId");
            var cmdMediaKey = GetString(root, "mediaKey");
            var value = GetDouble(root, "value");

            if ((type == "PARTY_REGISTER" || type == "PARTY_UPDATE_MEDIA") && code != null && Routes.PartyCodeRegex.IsMatch(code))
            {
                var media = mediaUrl != null ? Routes.MediaKey(mediaUrl) : null;
                bool allowed = type == "PARTY_REGISTER" || (_party != null && code == _party.Code);
                bool ok = allowed && media != null;
                if (ok) UpdatePartyMedia(code, media, mediaUrl);
                else if (type == "PARTY_REGISTER") LeaveParty();

                if (requestId != null)
                {
                    Notify(new { type = "RESPONSE", requestId, response = new { ok, mediaKey = ok ? media : null } });
                }
            }
            else if (type == "LEAVE_PARTY" && _party != null && code == _party.Code)
            {
                LeaveParty();
            }
            else if (type == "OPEN_MEDIA" && _party != null && code == _party.Code && url != null)
            {
                bool ok = Routes.MediaKey(url) == _party.Media;
                if (ok) Open(url);
                if (requestId != null)
                {
                    Notify(new { type = "RESPONSE", requestId, response = new { ok, mediaKey = ok ? _party.Media : null } });
                }
            }
            else if (type == "SYNC_COMMAND" && _attached && _party != null)
            {
                if (cmdMediaKey != null && cmdMediaKey != _party.Media)
                {
                    if (commandId != null && action != null)
                    {
                        Notify(new { type = "SYNC_RESULT", action, commandId, ok = false, reason = "media_mismatch" });
                    }
                    return;
                }

                if (_webView?.CoreWebView2 == null || _isLoadingMainFrame || !MatchesPartyMedia(Routes.MediaKey(CurrentPlayerUrl())))
                {
                    return;
                }

                bool valid = action == "play" || action == "pause"
                    || (value.HasValue && !double.IsNaN(value.Value) && !double.IsInfinity(value.Value)
                        && ((action == "seek" && value.Value >= 0) || (action == "rate" && value.Value >= 0.25 && value.Value <= 4)));

                if (valid)
                {
                    var payload = JsonSerializer.Serialize(new { channel = "control", action, value, commandId });
                    _webView.CoreWebView2.PostWebMessageAsJson(payload);
                }
            }
        }

        public void Open(string raw)
        {
            var url = Routes.StreamingUrl(raw);
            if (url == null) return;

            EnsureWindow();
            if (_window.WindowState == FormWindowState.Minimized)
            {
                _window.WindowState = FormWindowState.Normal;
            }
            _window.Show();
            _window.Activate();

            var media = Routes.MediaKey(url.AbsoluteUri);
            if (Routes.MediaKey(CurrentPlayerUrl()) == media && !_isLoadingMainFrame)
            {
                _openedUrl = null;
                RefreshAttachment();
                return;
            }
            if (_openedUrl != null && Routes.MediaKey(_openedUrl.AbsoluteUri) == media) return;

            _openedUrl = url;
            SetAttached(false);

            if (_webView?.CoreWebView2 != null)
            {
                _webView.CoreWebView2.Navigate(url.AbsoluteUri);
            }
            else
            {
                _pendingUrl = url;
            }
        }

        private void EnsureWindow()
        {
            if (_window != null && !_window.IsDisposed) return;

            _window = new Form
            {
                Text = "Streamy Player",
                Width = 1200,
                Height = 780,
                MinimumSize = new Size(640, 420),
                BackColor = Color.FromArgb(0x11, 0x11, 0x14),
                StartPosition = FormStartPosition.CenterScreen,
                Icon = Program.AppIcon,
            };
            Program.EnableDarkTitleBar(_window);

            _webView = new WebView2
            {
                Dock = DockStyle.Fill,
                DefaultBackgroundColor = Color.FromArgb(0x11, 0x11, 0x14),
            };
            _window.Controls.Add(_webView);

            _window.FormClosed += (s, e) =>
            {
                _webView = null;
                _window = null;
                _openedUrl = null;
                _pendingUrl = null;
                _lastPlayback = null;
                _isLoadingMainFrame = false;
                _isFullscreen = false;
                ClearMismatch();
                SetAttached(false);
            };

            _ = InitializeWebViewAsync();
        }

        private async Task InitializeWebViewAsync()
        {
            try
            {
                if (_environment == null)
                {
                    var profileDir = Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                        "Streamy",
                        "player-profile");
                    var options = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required");
                    _environment = await CoreWebView2Environment.CreateAsync(null, profileDir, options);
                }

                if (_webView == null || _webView.IsDisposed) return;
                await _webView.EnsureCoreWebView2Async(_environment);
                if (_webView == null || _webView.IsDisposed) return;

                var core = _webView.CoreWebView2;
                core.Settings.AreDefaultContextMenusEnabled = true;
                core.Settings.AreDevToolsEnabled = true;
                core.Settings.IsStatusBarEnabled = false;

                await core.AddScriptToExecuteOnDocumentCreatedAsync(Scripts.PlayerBridgeScript);
                core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);

                core.WebResourceRequested += (s, e) =>
                {
                    var page = core.Source;
                    if (Routes.StreamingUrl(page) != null && _adGuard.ShouldBlock(e.Request.Uri, page, e.ResourceContext))
                    {
                        e.Response = core.Environment.CreateWebResourceResponse(null, 403, "Blocked", string.Empty);
                    }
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
                    if (AllowNavigation(e.Uri)) core.Navigate(e.Uri);
                    else OpenExternal(e.Uri);
                };

                core.NavigationStarting += (s, e) =>
                {
                    if (!AllowNavigation(e.Uri))
                    {
                        e.Cancel = true;
                        OpenExternal(e.Uri);
                        return;
                    }
                    _isLoadingMainFrame = true;
                    var media = Routes.MediaKey(e.Uri);
                    bool matches = MatchesPartyMedia(media);
                    bool netflixTransition = CanStartNetflixWatch(media)
                        || (matches && _party != null && _party.Media.StartsWith("netflix:title/", StringComparison.Ordinal));
                    if (!netflixTransition && !matches)
                    {
                        SetAttached(false);
                    }
                };

                core.NavigationCompleted += (s, e) =>
                {
                    _isLoadingMainFrame = false;
                    var current = core.Source ?? string.Empty;
                    if (_openedUrl != null && Routes.MediaKey(_openedUrl.AbsoluteUri) == Routes.MediaKey(current))
                    {
                        _openedUrl = null;
                    }
                    PlayerNavigated(current);
                    RefreshAttachment();
                };

                core.HistoryChanged += (s, e) =>
                {
                    var current = core.Source ?? string.Empty;
                    PlayerNavigated(current);
                    RefreshAttachment();
                };

                core.ContainsFullScreenElementChanged += (s, e) =>
                {
                    ToggleFullscreen(core.ContainsFullScreenElement);
                };

                core.WebMessageReceived += (s, e) =>
                {
                    HandlePlayerWebMessage(core, e.WebMessageAsJson);
                };

                if (_pendingUrl != null)
                {
                    var target = _pendingUrl;
                    _pendingUrl = null;
                    core.Navigate(target.AbsoluteUri);
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show("Could not start Streamy Player: " + ex.Message, "Streamy", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        private void HandlePlayerWebMessage(CoreWebView2 core, string json)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                var channel = GetString(root, "channel");
                if (channel == "ready")
                {
                    var uri = Routes.StreamingUrl(core.Source);
                    if (uri != null)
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
                else if (channel == "state" && root.TryGetProperty("payload", out var payloadProp) && payloadProp.ValueKind == JsonValueKind.Object)
                {
                    HandlePlayerState(core, core.Source ?? string.Empty, payloadProp);
                }
            }
            catch
            {
                // Ignore malformed messages from third-party pages.
            }
        }

        private void PlayerNavigated(string url)
        {
            if (_party == null) return;
            var media = Routes.MediaKey(url);
            if (media != null && _mismatch != null && _mismatch.Media == media) return;
            ClearMismatch();

            if (CanStartNetflixWatch(media)) _party.NetflixWatch = media;
            var kind = Routes.WatchKind(url, media);
            if (MatchesPartyMedia(media))
            {
                if (kind == null) _lastPlayback = null;
                return;
            }

            var before = _lastPlayback;
            _lastPlayback = null;
            SetAttached(false);
            if (media == null || kind == null || kind != Routes.WatchKind(_party.MediaUrl, _party.NetflixWatch ?? _party.Media))
            {
                return;
            }

            bool startsNetflixWatch = media == _party.NetflixWatch;
            long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            bool advanced = startsNetflixWatch || (media != _party.PreviousMedia && before != null && !before.Paused
                && now - before.AtMs <= 30_000 && before.Duration > 60 && before.CurrentTime / before.Duration >= 0.85
                && before.Duration - before.CurrentTime <= Math.Max(180, 0.1 * before.Duration));

            string actualUrl = startsNetflixWatch ? "https://www.netflix.com/" + media.Substring("netflix:".Length) : url;
            _mismatch = new MismatchState
            {
                Media = media,
                Url = actualUrl,
                Advanced = advanced,
            };
        }

        private void HandlePlayerState(CoreWebView2 core, string url, JsonElement state)
        {
            if (_party == null) return;
            var media = Routes.MediaKey(url);
            var stateType = GetString(state, "type");
            bool isPlaybackReport = stateType == "PLAYER_STATE" || stateType == "MEDIA_EVENT";

            var progress = new PlaybackProgress
            {
                CurrentTime = GetDouble(state, "currentTime") ?? 0,
                Duration = GetDouble(state, "duration") ?? 0,
                Paused = GetBool(state, "paused") ?? true,
                AtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            };
            bool ad = (GetBool(state, "ad") ?? false) || (GetBool(state, "adPlaying") ?? false);
            bool ready = isPlaybackReport && (GetBool(state, "ready") ?? false);

            if (MatchesPartyMedia(media))
            {
                if (_isLoadingMainFrame) return;
                if (isPlaybackReport && ad) _lastPlayback = null;
                else if (ready && Routes.WatchKind(url, media) != null) _lastPlayback = progress;

                if (_attached)
                {
                    var dict = JsonSerializer.Deserialize<Dictionary<string, object>>(state.GetRawText());
                    if (isPlaybackReport) dict["mediaKey"] = _party.Media;
                    Notify(dict);
                }
                return;
            }

            if (_mismatch == null || _mismatch.Media != media || !isPlaybackReport) return;
            bool readyContent = ready && !ad;
            long now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

            if (!readyContent)
            {
                if (_mismatch.Reported && !_mismatch.ReportedProgress) return;
                _mismatch.Reported = true;
                _mismatch.ReportedProgress = false;
                _mismatch.LastReportedAt = now;
                Notify(new
                {
                    type = "MEDIA_MISMATCH",
                    expectedUrl = _party.MediaUrl,
                    actualUrl = _mismatch.Url,
                    actualTitle = core.DocumentTitle,
                    advanced = _mismatch.Advanced,
                });
                return;
            }

            if (_mismatch.ReportedProgress && now - _mismatch.LastReportedAt < 1500) return;
            _mismatch.Reported = true;
            _mismatch.ReportedProgress = true;
            _mismatch.LastReportedAt = now;
            Notify(new
            {
                type = "MEDIA_MISMATCH",
                expectedUrl = _party.MediaUrl,
                actualUrl = _mismatch.Url,
                actualTitle = core.DocumentTitle,
                advanced = _mismatch.Advanced,
                currentTime = progress.CurrentTime,
                paused = progress.Paused,
            });
        }

        private void ToggleFullscreen(bool fullscreen)
        {
            if (_window == null || _window.IsDisposed || _isFullscreen == fullscreen) return;
            _isFullscreen = fullscreen;
            if (fullscreen)
            {
                _savedWindowState = _window.WindowState;
                _savedBorderStyle = _window.FormBorderStyle;
                _savedBounds = _window.Bounds;
                _window.FormBorderStyle = FormBorderStyle.None;
                _window.WindowState = FormWindowState.Normal;
                _window.Bounds = Screen.FromControl(_window).Bounds;
            }
            else
            {
                _window.FormBorderStyle = _savedBorderStyle;
                _window.Bounds = _savedBounds;
                _window.WindowState = _savedWindowState;
            }
        }

        private static bool AllowNavigation(string url)
        {
            return Routes.StreamingUrl(url) != null || Routes.IsAuthUrl(url) || url == "about:blank";
        }

        private static void OpenExternal(string url)
        {
            var uri = Routes.TryParseUri(url);
            if (uri != null && string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
            {
                try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); } catch { }
            }
        }

        private static string GetString(JsonElement el, string prop)
        {
            return el.TryGetProperty(prop, out var val) && val.ValueKind == JsonValueKind.String ? val.GetString() : null;
        }

        private static double? GetDouble(JsonElement el, string prop)
        {
            if (el.TryGetProperty(prop, out var val) && val.ValueKind == JsonValueKind.Number && val.TryGetDouble(out var d))
                return d;
            return null;
        }

        private static bool? GetBool(JsonElement el, string prop)
        {
            if (el.TryGetProperty(prop, out var val))
            {
                if (val.ValueKind == JsonValueKind.True) return true;
                if (val.ValueKind == JsonValueKind.False) return false;
            }
            return null;
        }
    }
}

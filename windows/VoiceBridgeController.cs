using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace Streamy
{
    internal sealed class VoiceBridgeController
    {
        private const string BridgeUrl = "https://streamy.adityakinjawadekar.com/voice-bridge.html?v=1";
        private const string WebKitShim = @"
(() => {
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.webkit.messageHandlers.streamyVoice = {
    postMessage: (msg) => {
      try { window.chrome.webview.postMessage(msg); } catch {}
    }
  };
})();
";

        private readonly WebView2 _webView;
        private CoreWebView2Environment _env;
        private bool _initialized;
        private bool _isReady;
        private bool _wantsJoin;
        private bool _dispatchedJoin;
        private string _peerId;
        private List<Dictionary<string, object>> _iceServers;

        public bool IsJoining { get; private set; }
        public bool IsJoined { get; private set; }
        public bool IsMuted { get; private set; }
        public bool IsDeafened { get; private set; }
        public string Error { get; private set; }
        public HashSet<string> SpeakingPeers { get; } = new HashSet<string>(StringComparer.Ordinal);

        public event Action StateChanged;
        public event Action<bool> JoinedChanged;
        public event Action<string, string, string> SignalProduced;

        public VoiceBridgeController(WebView2 webView)
        {
            _webView = webView;
        }

        public async Task JoinAsync(string peerId, List<Dictionary<string, object>> iceServers)
        {
            _peerId = peerId;
            _iceServers = iceServers;
            Error = null;
            _wantsJoin = true;
            IsJoining = true;
            _dispatchedJoin = false;
            StateChanged?.Invoke();

            await EnsureReadyAsync();
            if (_isReady && _wantsJoin)
            {
                DispatchJoinOnce();
            }
        }

        public void Leave(bool notify = true)
        {
            bool wasJoined = IsJoined;
            _wantsJoin = false;
            IsJoining = false;
            IsJoined = false;
            IsMuted = false;
            IsDeafened = false;
            _dispatchedJoin = false;
            SpeakingPeers.Clear();
            EvalCall("leave", null);
            StateChanged?.Invoke();
            if (wasJoined && notify) JoinedChanged?.Invoke(false);
        }

        public void SetMuted(bool muted)
        {
            IsMuted = muted;
            EvalCall("setMuted", muted);
            StateChanged?.Invoke();
        }

        public void SetDeafened(bool deafened)
        {
            IsDeafened = deafened;
            EvalCall("setDeafened", deafened);
            StateChanged?.Invoke();
        }

        public void SetPeers(List<string> peerIds)
        {
            if (!_isReady || !IsJoined) return;
            EvalCall("setPeers", peerIds);
        }

        public async Task<bool> HandleIncomingSignalAsync(string id, string fromPeerId, string kind, string payload)
        {
            if (!_isReady || !IsJoined || _webView?.CoreWebView2 == null) return false;
            try
            {
                var sigJson = JsonSerializer.Serialize(new { id, fromPeerId, kind, payload });
                var script = "window.__streamyVoice ? window.__streamyVoice.handleSignal(" + sigJson + ") : false;";
                await _webView.CoreWebView2.ExecuteScriptAsync(script);
                return true;
            }
            catch
            {
                return false;
            }
        }

        private async Task EnsureReadyAsync()
        {
            if (_initialized && _webView.CoreWebView2 != null)
            {
                if (!_isReady) _webView.CoreWebView2.Navigate(BridgeUrl);
                return;
            }

            try
            {
                if (_env == null)
                {
                    var profileDir = Path.Combine(
                        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                        "Streamy",
                        "voice-profile");
                    var opts = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required");
                    _env = await CoreWebView2Environment.CreateAsync(null, profileDir, opts);
                }

                await _webView.EnsureCoreWebView2Async(_env);
                var core = _webView.CoreWebView2;
                await core.AddScriptToExecuteOnDocumentCreatedAsync(WebKitShim);

                core.PermissionRequested += (s, e) =>
                {
                    if (Routes.IsStreamyUrl(e.Uri) && (
                        e.PermissionKind == CoreWebView2PermissionKind.Microphone
                        || e.PermissionKind == CoreWebView2PermissionKind.Autoplay))
                    {
                        e.State = CoreWebView2PermissionState.Allow;
                    }
                    else
                    {
                        e.State = CoreWebView2PermissionState.Deny;
                    }
                };

                core.WebMessageReceived += (s, e) => HandleBridgeMessage(e.WebMessageAsJson);

                _initialized = true;
                core.Navigate(BridgeUrl);
            }
            catch (Exception ex)
            {
                IsJoining = false;
                _wantsJoin = false;
                Error = "Voice bridge failed: " + ex.Message;
                StateChanged?.Invoke();
            }
        }

        private void DispatchJoinOnce()
        {
            if (_dispatchedJoin || string.IsNullOrEmpty(_peerId)) return;
            _dispatchedJoin = true;
            EvalCall("init", new
            {
                peerId = _peerId,
                protocolVersion = 1,
                iceServers = _iceServers,
            });
            EvalCall("setMuted", IsMuted);
            EvalCall("setDeafened", IsDeafened);
            EvalCall("join", null);
        }

        private void EvalCall(string method, object arg)
        {
            var core = _webView?.CoreWebView2;
            if (core == null) return;
            var argJson = arg == null ? string.Empty : JsonSerializer.Serialize(arg);
            _ = core.ExecuteScriptAsync("window.__streamyVoice && window.__streamyVoice." + method + "(" + argJson + ");");
        }

        private void HandleBridgeMessage(string json)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                var type = root.TryGetProperty("type", out var tp) ? tp.GetString() : null;

                if (type == "ready")
                {
                    _isReady = true;
                    if (_wantsJoin) DispatchJoinOnce();
                }
                else if (type == "signal")
                {
                    if (_wantsJoin)
                    {
                        var to = root.TryGetProperty("toPeerId", out var t) ? t.GetString() : null;
                        var kind = root.TryGetProperty("kind", out var k) ? k.GetString() : null;
                        var payload = root.TryGetProperty("payload", out var p) ? p.GetString() : string.Empty;
                        if (!string.IsNullOrEmpty(to) && !string.IsNullOrEmpty(kind))
                        {
                            SignalProduced?.Invoke(to, kind, payload);
                        }
                    }
                }
                else if (type == "state")
                {
                    if (!_isReady || !_wantsJoin) return;
                    bool wasJoined = IsJoined;
                    if (root.TryGetProperty("joined", out var j))
                    {
                        IsJoined = j.ValueKind == JsonValueKind.True;
                        if (IsJoined) IsJoining = false;
                    }
                    if (root.TryGetProperty("muted", out var m)) IsMuted = m.ValueKind == JsonValueKind.True;
                    if (root.TryGetProperty("deafened", out var d)) IsDeafened = d.ValueKind == JsonValueKind.True;

                    if (root.TryGetProperty("error", out var err) && err.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(err.GetString()))
                    {
                        Error = err.GetString();
                        IsJoining = false;
                    }
                    else if (root.TryGetProperty("audioError", out var aErr) && aErr.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(aErr.GetString()))
                    {
                        Error = "Voice audio blocked (" + aErr.GetString() + ").";
                    }
                    else
                    {
                        Error = null;
                    }

                    StateChanged?.Invoke();
                    if (!wasJoined && IsJoined) JoinedChanged?.Invoke(true);
                    else if (wasJoined && !IsJoined) JoinedChanged?.Invoke(false);
                }
                else if (type == "speaking")
                {
                    if (IsJoined && root.TryGetProperty("peerId", out var pid) && root.TryGetProperty("speaking", out var sp))
                    {
                        var id = pid.GetString();
                        if (!string.IsNullOrEmpty(id))
                        {
                            if (sp.ValueKind == JsonValueKind.True) SpeakingPeers.Add(id);
                            else SpeakingPeers.Remove(id);
                            StateChanged?.Invoke();
                        }
                    }
                }
            }
            catch { }
        }
    }
}

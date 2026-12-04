using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Threading;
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
  window.__streamyDeliverSignal = async (signal) => {
    try {
      const bridge = window.streamyVoice || window.__streamyVoice;
      if (!bridge || typeof bridge.handleSignal !== 'function') {
        window.chrome.webview.postMessage({ type: 'signalAck', id: signal.id, ok: false });
        return;
      }
      const reply = await bridge.handleSignal(signal);
      const ok = reply === true || (reply && reply.ok === true);
      window.chrome.webview.postMessage({ type: 'signalAck', id: signal.id, ok: !!ok });
    } catch (e) {
      window.chrome.webview.postMessage({ type: 'signalAck', id: signal.id, ok: false });
    }
  };
})();
";

        private readonly WebView2 _webView;
        private readonly ConcurrentDictionary<string, TaskCompletionSource<bool>> _pendingAcks =
            new ConcurrentDictionary<string, TaskCompletionSource<bool>>(StringComparer.Ordinal);
        private CoreWebView2Environment _env;
        private CancellationTokenSource _readyTimeoutCts;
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
        public string PeersRawJson { get; private set; } = "{}";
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

            StartReadyTimeout();
            await EnsureReadyAsync();
            if (_isReady && _wantsJoin)
            {
                CancelReadyTimeout();
                DispatchJoinOnce();
            }
        }

        public void Leave(bool notify = true)
        {
            CancelReadyTimeout();
            bool wasJoined = IsJoined;
            _wantsJoin = false;
            IsJoining = false;
            IsJoined = false;
            IsMuted = false;
            IsDeafened = false;
            _dispatchedJoin = false;
            SpeakingPeers.Clear();
            foreach (var kv in _pendingAcks)
            {
                if (_pendingAcks.TryRemove(kv.Key, out var tcs)) tcs.TrySetResult(false);
            }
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
            if (!_isReady || !IsJoined || _webView == null) return false;
            var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pendingAcks[id] = tcs;
            try
            {
                var sigJson = JsonSerializer.Serialize(new { id, fromPeerId, kind, payload });
                var script = "window.__streamyDeliverSignal && window.__streamyDeliverSignal(" + sigJson + ");";
                await _webView.Dispatcher.InvokeAsync(async () =>
                {
                    if (_webView.CoreWebView2 != null)
                    {
                        await _webView.CoreWebView2.ExecuteScriptAsync(script);
                    }
                    else
                    {
                        tcs.TrySetResult(false);
                    }
                }).Task.Unwrap();
                var finished = await Task.WhenAny(tcs.Task, Task.Delay(3500));
                if (finished == tcs.Task) return await tcs.Task;
                return false;
            }
            catch
            {
                return false;
            }
            finally
            {
                _pendingAcks.TryRemove(id, out _);
            }
        }

        private void StartReadyTimeout()
        {
            CancelReadyTimeout();
            _readyTimeoutCts = new CancellationTokenSource();
            var token = _readyTimeoutCts.Token;
            _ = Task.Run(async () =>
            {
                try { await Task.Delay(10000, token); } catch { return; }
                if (!token.IsCancellationRequested && !_isReady && _wantsJoin)
                {
                    IsJoining = false;
                    _wantsJoin = false;
                    Error = "Voice bridge timed out. Check your connection and try again.";
                    StateChanged?.Invoke();
                }
            }, token);
        }

        private void CancelReadyTimeout()
        {
            try { _readyTimeoutCts?.Cancel(); } catch { }
            _readyTimeoutCts = null;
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

                core.NavigationCompleted += (s, e) =>
                {
                    if (!e.IsSuccess && _wantsJoin && !_isReady)
                    {
                        CancelReadyTimeout();
                        IsJoining = false;
                        _wantsJoin = false;
                        Error = "Voice bridge unreachable (" + e.WebErrorStatus + ").";
                        StateChanged?.Invoke();
                    }
                };

                core.WebMessageReceived += (s, e) => HandleBridgeMessage(e.WebMessageAsJson);

                _initialized = true;
                core.Navigate(BridgeUrl);
            }
            catch (Exception ex)
            {
                CancelReadyTimeout();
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
            if (_webView == null) return;
            var argJson = arg == null ? string.Empty : JsonSerializer.Serialize(arg);
            var script = "window.__streamyVoice && window.__streamyVoice." + method + "(" + argJson + ");";
            void Run()
            {
                var core = _webView.CoreWebView2;
                if (core != null) _ = core.ExecuteScriptAsync(script);
            }
            if (_webView.Dispatcher.CheckAccess()) Run();
            else _ = _webView.Dispatcher.BeginInvoke(new Action(Run));
        }

        private void HandleBridgeMessage(string json)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                var type = root.TryGetProperty("type", out var tp) ? tp.GetString() : null;

                if (type == "signalAck")
                {
                    var id = root.TryGetProperty("id", out var idp) ? idp.GetString() : null;
                    var ok = root.TryGetProperty("ok", out var okp) && okp.ValueKind == JsonValueKind.True;
                    if (!string.IsNullOrEmpty(id) && _pendingAcks.TryRemove(id, out var tcs))
                    {
                        tcs.TrySetResult(ok);
                    }
                    return;
                }

                if (type == "ready")
                {
                    CancelReadyTimeout();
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

                    if (root.TryGetProperty("peers", out var peersProp) && peersProp.ValueKind == JsonValueKind.Object)
                    {
                        PeersRawJson = peersProp.GetRawText();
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
                            if (root.TryGetProperty("peers", out var peersProp) && peersProp.ValueKind == JsonValueKind.Object)
                    {
                        PeersRawJson = peersProp.GetRawText();
                    }

                    StateChanged?.Invoke();
                        }
                    }
                }
            }
            catch { }
        }
    }
}

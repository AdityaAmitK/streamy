using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Streamy
{
    internal sealed class PartyMemberInfo
    {
        public string PeerId { get; set; }
        public string DisplayName { get; set; }
        public string Platform { get; set; }
        public string Role { get; set; }
        public bool VoiceJoined { get; set; }
        public bool VoiceMuted { get; set; }
    }

    internal sealed class PartyMessageInfo
    {
        public string Id { get; set; }
        public string SenderName { get; set; }
        public string Body { get; set; }
        public string Kind { get; set; }
    }

    internal sealed class WatchPartyController
    {
        private readonly BackendClient _backend;
        private readonly VoiceBridgeController _voice;
        private CancellationTokenSource _liveCts;
        private ClientWebSocket _ws;
        private readonly SemaphoreSlim _wsSendLock = new SemaphoreSlim(1, 1);
        private readonly ConcurrentDictionary<string, TaskCompletionSource<JsonElement>> _pendingRpcs =
            new ConcurrentDictionary<string, TaskCompletionSource<JsonElement>>(StringComparer.Ordinal);
        private readonly ConcurrentDictionary<long, long> _pendingPings = new ConcurrentDictionary<long, long>();
        private long _pingCounter;
        private double _bestPingRttMs = double.MaxValue;

        private long _lastAppliedVersion;
        private bool _pendingApply;
        private long _updatedAtMs;
        private DateTime _suppressLocalUntil = DateTime.MinValue;
        private DateTime _suppressSeekUntil = DateTime.MinValue;
        private double _lastReportedPos;
        private bool _lastReportedPlaying;
        private double _nudgedRate;
        private bool _voicePresenceConfirmed;
        private long _voiceGen;
        private readonly HashSet<string> _processedSignals = new HashSet<string>(StringComparer.Ordinal);

        public VoiceBridgeController Voice => _voice;
        public string Code { get; private set; }
        public string Title { get; private set; }
        public string MediaUrl { get; private set; }
        public string HostPeerId { get; private set; }
        public bool AllowParticipantControl { get; private set; }
        public bool IsHost => !string.IsNullOrEmpty(HostPeerId) && HostPeerId == _backend.DeviceId;
        public bool CanControlPlayback => IsHost || AllowParticipantControl;
        public bool IsPlaying { get; private set; }
        public double PositionSec { get; private set; }
        public double PlaybackRate { get; private set; } = 1.0;
        public long StateVersion { get; private set; }
        public bool IsInParty => !string.IsNullOrEmpty(Code);
        public bool WsConnected { get; private set; }
        public double ClockOffsetMs { get; private set; }
        public double ActiveRate => _nudgedRate > 0 ? _nudgedRate : PlaybackRate;
        public string Error { get; private set; }
        public List<PartyMemberInfo> Members { get; } = new List<PartyMemberInfo>();
        public List<PartyMessageInfo> Messages { get; } = new List<PartyMessageInfo>();

        public event Action StateChanged;
        public event Action<string> OpenMediaRequested;
        public event Action<bool, double, double, bool> ApplyPlaybackRequested; // playing, pos, rate, forceSeek

        public WatchPartyController(BackendClient backend, VoiceBridgeController voice)
        {
            _backend = backend;
            _voice = voice;

            _voice.StateChanged += () => StateChanged?.Invoke();
            _voice.JoinedChanged += (joined) => _ = OnVoiceJoinedChangedAsync(joined);
            _voice.SignalProduced += (toPeerId, kind, payload) => _ = SendVoiceSignalAsync(toPeerId, kind, payload);
        }

        private long ServerNowMs()
        {
            return DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + (long)Math.Round(ClockOffsetMs);
        }

        public double ExpectedPositionSec()
        {
            if (!IsPlaying) return PositionSec;
            if (_updatedAtMs <= 0) return PositionSec;
            var elapsed = Math.Max(0, (ServerNowMs() - _updatedAtMs) / 1000.0);
            return PositionSec + elapsed * (PlaybackRate > 0 ? PlaybackRate : 1.0);
        }

        private static bool MatchesPartyMedia(string currentUrl, string partyUrl)
        {
            var keyA = Routes.MediaKey(currentUrl);
            var keyB = Routes.MediaKey(partyUrl);
            if (keyA != null && keyA == keyB) return true;
            var srcA = Routes.FindSource(currentUrl);
            var srcB = Routes.FindSource(partyUrl);
            if (srcA != null && srcB != null && srcA.Id == "primevideo" && srcB.Id == "primevideo")
            {
                bool hasIdA = keyA != null && keyA.StartsWith("primevideo:", StringComparison.Ordinal);
                bool hasIdB = keyB != null && keyB.StartsWith("primevideo:", StringComparison.Ordinal);
                if (!hasIdA || !hasIdB) return true;
            }
            return false;
        }

        public void OnPlayerReady(string currentUrl, double currentPos, bool currentlyPlaying)
        {
            _lastReportedPos = currentPos;
            _lastReportedPlaying = currentlyPlaying;
            if (!IsInParty || string.IsNullOrEmpty(MediaUrl)) return;
            if (!MatchesPartyMedia(currentUrl, MediaUrl)) return;

            var targetPos = ExpectedPositionSec();
            var drift = currentPos - targetPos; // positive = ahead, negative = behind
            var absDrift = Math.Abs(drift);

            if (_pendingApply)
            {
                _pendingApply = false;
                _nudgedRate = 0;
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.0);
                _suppressSeekUntil = DateTime.UtcNow.AddSeconds(3.0);
                ApplyPlaybackRequested?.Invoke(IsPlaying, targetPos, PlaybackRate, absDrift > 0.6);
                return;
            }

            if (DateTime.UtcNow < _suppressSeekUntil) return;

            // Play/pause state mismatch -> reconcile right away
            if (currentlyPlaying != IsPlaying)
            {
                _nudgedRate = 0;
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.0);
                _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
                ApplyPlaybackRequested?.Invoke(IsPlaying, targetPos, PlaybackRate, absDrift > 0.6);
                return;
            }

            if (!IsPlaying)
            {
                if (absDrift > 0.8)
                {
                    _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.8);
                    _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
                    ApplyPlaybackRequested?.Invoke(false, targetPos, PlaybackRate, true);
                }
                return;
            }

            // While playing: hard seek only if drift > 2.2s; otherwise smoothly nudge playbackRate (0.95x - 1.05x)
            // so Prime Video doesn't suffer DRM keyframe rebuffer stalls!
            if (absDrift > 2.2)
            {
                _nudgedRate = 0;
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.0);
                _suppressSeekUntil = DateTime.UtcNow.AddSeconds(3.5);
                ApplyPlaybackRequested?.Invoke(true, targetPos, PlaybackRate, true);
            }
            else if (absDrift > 0.35)
            {
                double baseRate = PlaybackRate > 0 ? PlaybackRate : 1.0;
                double step = absDrift > 1.0 ? 0.05 : 0.03;
                double desired = drift < 0 ? Math.Min(1.15, baseRate + step) : Math.Max(0.85, baseRate - step);
                if (Math.Abs(_nudgedRate - desired) > 0.005)
                {
                    _nudgedRate = desired;
                    _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.0);
                    ApplyPlaybackRequested?.Invoke(true, targetPos, desired, false);
                }
            }
            else if (_nudgedRate > 0 && absDrift < 0.15)
            {
                _nudgedRate = 0;
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.0);
                ApplyPlaybackRequested?.Invoke(true, targetPos, PlaybackRate, false);
            }
        }

        public async Task<bool> CreatePartyAsync(string title, string mediaUrl, string serviceId, double positionSec, bool isPlaying)
        {
            if (!_backend.IsSignedIn) { Error = "Sign in first to start a Watch Party."; StateChanged?.Invoke(); return false; }
            Error = null;
            try
            {
                var displayName = _backend.CurrentUser?.Name ?? _backend.CurrentUser?.Email ?? "Windows";
                var res = await _backend.RpcAsync("watchParty:create", new
                {
                    peerId = _backend.DeviceId,
                    displayName,
                    platform = "windows",
                    title = string.IsNullOrWhiteSpace(title) ? "Watch Party" : title,
                    mediaUrl,
                    service = serviceId,
                    positionSec,
                    isPlaying,
                    allowParticipantControl = true,
                });
                Code = res.GetProperty("code").GetString();
                Title = title;
                MediaUrl = mediaUrl;
                HostPeerId = _backend.DeviceId;
                AllowParticipantControl = true;
                PositionSec = positionSec;
                IsPlaying = isPlaying;
                PlaybackRate = 1.0;
                _updatedAtMs = ServerNowMs();
                _lastAppliedVersion = 0;
                _pendingApply = false;
                _nudgedRate = 0;
                StartLiveSession();
                StateChanged?.Invoke();
                return true;
            }
            catch (Exception ex)
            {
                Error = ex.Message;
                StateChanged?.Invoke();
                return false;
            }
        }

        public async Task<bool> JoinPartyAsync(string rawCode)
        {
            if (!_backend.IsSignedIn) { Error = "Sign in first to join a Watch Party."; StateChanged?.Invoke(); return false; }
            var code = (rawCode ?? string.Empty).Trim().ToUpperInvariant();
            if (!Routes.PartyCodeRegex.IsMatch(code)) { Error = "Enter a valid room code."; StateChanged?.Invoke(); return false; }
            Error = null;
            try
            {
                var displayName = _backend.CurrentUser?.Name ?? _backend.CurrentUser?.Email ?? "Windows";
                await _backend.RpcAsync("watchParty:join", new
                {
                    code,
                    peerId = _backend.DeviceId,
                    displayName,
                    platform = "windows",
                });
                Code = code;
                _lastAppliedVersion = 0;
                _pendingApply = true;
                _nudgedRate = 0;
                StartLiveSession();
                await PollHttpFallbackAsync();
                StateChanged?.Invoke();
                return true;
            }
            catch (Exception ex)
            {
                Error = ex.Message;
                StateChanged?.Invoke();
                return false;
            }
        }

        public async Task LeavePartyAsync()
        {
            var code = Code;
            StopLiveSession();
            _voicePresenceConfirmed = false;
            _processedSignals.Clear();
            _voice.Leave(notify: false);
            Code = null;
            Title = null;
            MediaUrl = null;
            _pendingApply = false;
            _nudgedRate = 0;
            Members.Clear();
            Messages.Clear();
            Error = null;
            StateChanged?.Invoke();
            if (!string.IsNullOrEmpty(code) && _backend.IsSignedIn)
            {
                try { await _backend.RpcAsync("watchParty:leave", new { code, peerId = _backend.DeviceId }); } catch { }
            }
        }

        public async Task JoinVoiceAsync()
        {
            if (!IsInParty) return;
            _voicePresenceConfirmed = false;
            var ice = await _backend.FetchIceServersAsync();
            await _voice.JoinAsync(_backend.DeviceId, ice);
        }

        public async Task LeaveVoiceAsync()
        {
            var wasJoined = _voice.IsJoined;
            _voicePresenceConfirmed = false;
            _processedSignals.Clear();
            _voice.Leave(notify: false);
            if (wasJoined && IsInParty)
            {
                await PublishVoiceStateAsync(false, false, false);
            }
        }

        public async Task ToggleMuteAsync()
        {
            var next = !_voice.IsMuted;
            _voice.SetMuted(next);
            if (_voice.IsJoined && IsInParty)
            {
                await PublishVoiceStateAsync(true, next, true);
            }
        }

        public void ToggleDeafen() => _voice.SetDeafened(!_voice.IsDeafened);

        private async Task OnVoiceJoinedChangedAsync(bool joined)
        {
            if (!IsInParty) return;
            if (!joined)
            {
                _voicePresenceConfirmed = false;
                await PublishVoiceStateAsync(false, false, false);
                return;
            }
            bool ok = await PublishVoiceStateAsync(true, _voice.IsMuted, false);
            if (!ok)
            {
                _voice.Leave(notify: false);
                Error = "Couldn't join voice right now.";
                StateChanged?.Invoke();
                return;
            }
            _voicePresenceConfirmed = true;
            SyncVoicePeers();
            await PollSignalsHttpAsync(Code);
        }

        private async Task<bool> PublishVoiceStateAsync(bool joined, bool muted, bool muteOnly)
        {
            if (!IsInParty || !_backend.IsSignedIn) return false;
            try
            {
                _voiceGen++;
                object args = muteOnly
                    ? (object)new { code = Code, peerId = _backend.DeviceId, voiceJoined = joined, voiceMuted = muted, muteOnly = true, voiceGen = _voiceGen }
                    : new { code = Code, peerId = _backend.DeviceId, voiceJoined = joined, voiceMuted = muted, voiceGen = _voiceGen };
                await FastRpcAsync("watchParty:setVoiceState", args);
                return true;
            }
            catch
            {
                return false;
            }
        }

        private async Task SendVoiceSignalAsync(string toPeerId, string kind, string payload)
        {
            if (!IsInParty || !_voicePresenceConfirmed || !_backend.IsSignedIn) return;
            try
            {
                await FastRpcAsync("watchParty:sendSignal", new
                {
                    code = Code,
                    fromPeerId = _backend.DeviceId,
                    toPeerId,
                    kind,
                    payload,
                    actionId = Guid.NewGuid().ToString(),
                });
            }
            catch { }
        }

        private void SyncVoicePeers()
        {
            if (!_voice.IsJoined || !_voicePresenceConfirmed) return;
            var peers = Members.Where(m => m.VoiceJoined && m.PeerId != _backend.DeviceId).Select(m => m.PeerId).ToList();
            _voice.SetPeers(peers);
        }

        public async Task SendChatAsync(string body)
        {
            if (!IsInParty || string.IsNullOrWhiteSpace(body)) return;
            try
            {
                await FastRpcAsync("watchParty:sendMessage", new
                {
                    code = Code,
                    peerId = _backend.DeviceId,
                    body = body.Trim(),
                    kind = "chat",
                    actionId = Guid.NewGuid().ToString(),
                });
            }
            catch (Exception ex)
            {
                Error = ex.Message;
                StateChanged?.Invoke();
            }
        }

        public async Task BroadcastLocalPlaybackAsync(bool isPlaying, double positionSec, double playbackRate)
        {
            if (!IsInParty || DateTime.UtcNow < _suppressLocalUntil) return;
            if (!CanControlPlayback)
            {
                Error = "Only the host can control playback in this room.";
                StateChanged?.Invoke();
                return;
            }
            _nudgedRate = 0;
            _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
            try
            {
                var nowMs = ServerNowMs();
                IsPlaying = isPlaying;
                PositionSec = positionSec;
                PlaybackRate = playbackRate > 0 ? playbackRate : 1.0;
                _updatedAtMs = nowMs;

                var res = await FastRpcAsync("watchParty:syncPlayback", new
                {
                    code = Code,
                    peerId = _backend.DeviceId,
                    isPlaying,
                    positionSec,
                    playbackRate = PlaybackRate,
                    baseVersion = StateVersion,
                    clientUpdatedAt = nowMs,
                    actionId = Guid.NewGuid().ToString(),
                });
                if (res.ValueKind == JsonValueKind.Object && res.TryGetProperty("stateVersion", out var sv) && sv.TryGetInt64(out var svl))
                {
                    StateVersion = svl;
                    _lastAppliedVersion = Math.Max(_lastAppliedVersion, svl);
                }
                if (!string.IsNullOrEmpty(Error)) { Error = null; StateChanged?.Invoke(); }
            }
            catch (Exception ex)
            {
                Error = "Sync failed: " + ex.Message;
                StateChanged?.Invoke();
            }
        }

        private async Task<JsonElement> FastRpcAsync(string fn, object args)
        {
            var ws = _ws;
            if (WsConnected && ws != null && ws.State == WebSocketState.Open)
            {
                var id = Guid.NewGuid().ToString("N");
                var tcs = new TaskCompletionSource<JsonElement>(TaskCreationOptions.RunContinuationsAsynchronously);
                _pendingRpcs[id] = tcs;
                try
                {
                    await SendWsFrameAsync(ws, new { type = "rpc", id, fn, args }, CancellationToken.None);
                    var done = await Task.WhenAny(tcs.Task, Task.Delay(1800));
                    if (done == tcs.Task) return await tcs.Task;
                }
                catch { }
                finally
                {
                    _pendingRpcs.TryRemove(id, out _);
                }
            }
            return await _backend.RpcAsync(fn, args);
        }

        private void StartLiveSession()
        {
            StopLiveSession();
            _liveCts = new CancellationTokenSource();
            var token = _liveCts.Token;
            var code = Code;
            _ = Task.Run(() => RunWebSocketLoopAsync(code, token), token);
            _ = Task.Run(() => RunHeartbeatLoopAsync(code, token), token);
        }

        private void StopLiveSession()
        {
            WsConnected = false;
            try { _liveCts?.Cancel(); } catch { }
            _liveCts = null;
            try { _ws?.Abort(); _ws?.Dispose(); } catch { }
            _ws = null;
            foreach (var kv in _pendingRpcs)
            {
                if (_pendingRpcs.TryRemove(kv.Key, out var tcs)) tcs.TrySetCanceled();
            }
        }

        private async Task RunWebSocketLoopAsync(string code, CancellationToken token)
        {
            int attempt = 0;
            while (!token.IsCancellationRequested && Code == code)
            {
                ClientWebSocket ws = null;
                try
                {
                    var accessToken = await _backend.GetValidAccessTokenAsync();
                    if (string.IsNullOrEmpty(accessToken))
                    {
                        await Task.Delay(2000, token);
                        continue;
                    }

                    ws = new ClientWebSocket();
                    var wsUrl = Routes.ApiBaseUrl.Replace("https://", "wss://").Replace("http://", "ws://") + "/v1/ws";
                    await ws.ConnectAsync(new Uri(wsUrl), token);
                    _ws = ws;

                    await SendWsFrameAsync(ws, new { type = "auth", token = accessToken }, token);

                    var buf = new byte[16384];
                    while (!token.IsCancellationRequested && ws.State == WebSocketState.Open && Code == code)
                    {
                        using var ms = new MemoryStream();
                        WebSocketReceiveResult result;
                        do
                        {
                            result = await ws.ReceiveAsync(new ArraySegment<byte>(buf), token);
                            if (result.MessageType == WebSocketMessageType.Close) break;
                            ms.Write(buf, 0, result.Count);
                        } while (!result.EndOfMessage);

                        if (result.MessageType == WebSocketMessageType.Close) break;
                        var text = Encoding.UTF8.GetString(ms.ToArray());
                        await HandleWsFrameAsync(ws, code, text, token);
                        attempt = 0;
                    }
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    // Reconnect below; also fallback-poll once while disconnected.
                    if (!token.IsCancellationRequested && Code == code) await PollHttpFallbackAsync();
                }
                finally
                {
                    WsConnected = false;
                    if (_ws == ws) _ws = null;
                    try { ws?.Dispose(); } catch { }
                    foreach (var kv in _pendingRpcs)
                    {
                        if (_pendingRpcs.TryRemove(kv.Key, out var tcs)) tcs.TrySetCanceled();
                    }
                    StateChanged?.Invoke();
                }

                if (token.IsCancellationRequested || Code != code) break;
                int delayMs = Math.Min(10000, 1000 * (1 << Math.Min(attempt, 3)));
                attempt++;
                try { await Task.Delay(delayMs, token); } catch { break; }
            }
        }

        private async Task HandleWsFrameAsync(ClientWebSocket ws, string code, string text, CancellationToken token)
        {
            try
            {
                using var doc = JsonDocument.Parse(text);
                var root = doc.RootElement;
                var type = root.TryGetProperty("type", out var tp) ? tp.GetString() : null;

                if (type == "auth_ok")
                {
                    WsConnected = true;
                    _bestPingRttMs = double.MaxValue;
                    await SendWsFrameAsync(ws, new { type = "subscribe", id = "state", fn = "watchParty:state", args = new { code, peerId = _backend.DeviceId } }, token);
                    await SendWsFrameAsync(ws, new { type = "subscribe", id = "messages", fn = "watchParty:messages", args = new { code, peerId = _backend.DeviceId } }, token);
                    await SendWsFrameAsync(ws, new { type = "subscribe", id = "signals", fn = "watchParty:signals", args = new { code, peerId = _backend.DeviceId } }, token);
                    _ = CalibrateClockAsync(ws, token);
                    StateChanged?.Invoke();
                }
                else if (type == "pong")
                {
                    if (root.TryGetProperty("clientTs", out var cts) && cts.TryGetInt64(out var pingId)
                        && _pendingPings.TryRemove(pingId, out var sentMs)
                        && root.TryGetProperty("serverNow", out var sn) && sn.TryGetDouble(out var serverNow))
                    {
                        var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                        var rtt = Math.Max(0, nowMs - sentMs);
                        if (rtt < 5000 && rtt <= _bestPingRttMs + 25)
                        {
                            _bestPingRttMs = Math.Min(_bestPingRttMs, rtt);
                            ClockOffsetMs = serverNow - (sentMs + rtt / 2.0);
                        }
                    }
                }
                else if (type == "rpc_ok")
                {
                    var id = root.TryGetProperty("id", out var idp) ? idp.GetString() : null;
                    if (!string.IsNullOrEmpty(id) && _pendingRpcs.TryRemove(id, out var tcs))
                    {
                        var val = root.TryGetProperty("value", out var vp) ? vp.Clone() : default;
                        tcs.TrySetResult(val);
                    }
                }
                else if (type == "rpc_error")
                {
                    var id = root.TryGetProperty("id", out var idp) ? idp.GetString() : null;
                    var errMsg = root.TryGetProperty("error", out var ep) ? ep.GetString() : "RPC failed.";
                    if (!string.IsNullOrEmpty(id) && _pendingRpcs.TryRemove(id, out var tcs))
                    {
                        tcs.TrySetException(new InvalidOperationException(errMsg));
                    }
                }
                else if (type == "update")
                {
                    var id = root.TryGetProperty("id", out var idp) ? idp.GetString() : null;
                    if (!root.TryGetProperty("value", out var val)) return;
                    if (id == "state") await ApplyStatePayloadAsync(val);
                    else if (id == "messages") ApplyMessagesPayload(val);
                    else if (id == "signals") await ApplySignalsPayloadAsync(code, val);
                }
            }
            catch { }
        }

        private async Task CalibrateClockAsync(ClientWebSocket ws, CancellationToken token)
        {
            for (int i = 0; i < 5 && !token.IsCancellationRequested && ws.State == WebSocketState.Open; i++)
            {
                if (i > 0) try { await Task.Delay(150, token); } catch { return; }
                await SendPingAsync(ws, token);
            }
        }

        private async Task SendPingAsync(ClientWebSocket ws, CancellationToken token)
        {
            var id = Interlocked.Increment(ref _pingCounter);
            _pendingPings[id] = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            await SendWsFrameAsync(ws, new { type = "ping", clientTs = id }, token);
        }

        private async Task SendWsFrameAsync(ClientWebSocket ws, object frame, CancellationToken token)
        {
            if (ws == null || ws.State != WebSocketState.Open) return;
            var bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(frame));
            await _wsSendLock.WaitAsync(token);
            try
            {
                if (ws.State == WebSocketState.Open)
                {
                    await ws.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Text, true, token);
                }
            }
            finally
            {
                _wsSendLock.Release();
            }
        }

        private async Task RunHeartbeatLoopAsync(string code, CancellationToken token)
        {
            int tick = 0;
            while (!token.IsCancellationRequested && Code == code)
            {
                try { await Task.Delay(10000, token); } catch { break; }
                if (token.IsCancellationRequested || Code != code) break;
                tick++;
                try
                {
                    await FastRpcAsync("watchParty:heartbeat", new
                    {
                        code,
                        peerId = _backend.DeviceId,
                        reportedPositionSec = _lastReportedPos,
                        reportedPlaying = _lastReportedPlaying,
                    });
                }
                catch { }
                if (WsConnected && _ws != null && tick % 2 == 0)
                {
                    try { await SendPingAsync(_ws, token); } catch { }
                }
                if (!WsConnected)
                {
                    await PollHttpFallbackAsync();
                }
            }
        }

        private async Task PollHttpFallbackAsync()
        {
            var code = Code;
            if (string.IsNullOrEmpty(code) || !_backend.IsSignedIn) return;
            try
            {
                var stateRes = await _backend.RpcAsync("watchParty:state", new { code, peerId = _backend.DeviceId });
                await ApplyStatePayloadAsync(stateRes);
                var msgRes = await _backend.RpcAsync("watchParty:messages", new { code, peerId = _backend.DeviceId });
                ApplyMessagesPayload(msgRes);
                if (_voice.IsJoined && _voicePresenceConfirmed) await PollSignalsHttpAsync(code);
            }
            catch { }
        }

        private async Task PollSignalsHttpAsync(string code)
        {
            if (string.IsNullOrEmpty(code) || !_backend.IsSignedIn) return;
            try
            {
                var sigRes = await _backend.RpcAsync("watchParty:signals", new { code, peerId = _backend.DeviceId });
                await ApplySignalsPayloadAsync(code, sigRes);
            }
            catch { }
        }

        private async Task ApplyStatePayloadAsync(JsonElement stateRes)
        {
            if (stateRes.ValueKind != JsonValueKind.Object) return;
            if (stateRes.TryGetProperty("party", out var party) && party.ValueKind == JsonValueKind.Object)
            {
                var status = party.TryGetProperty("status", out var st) ? st.GetString() : "active";
                if (status != "active")
                {
                    await LeavePartyAsync();
                    return;
                }

                var newUrl = party.TryGetProperty("mediaUrl", out var mu) ? mu.GetString() : null;
                var newTitle = party.TryGetProperty("title", out var t) ? t.GetString() : null;
                var version = party.TryGetProperty("stateVersion", out var v) && v.TryGetInt64(out var vl) ? vl : 0;
                var playing = party.TryGetProperty("isPlaying", out var ip) && ip.ValueKind == JsonValueKind.True;
                var pos = party.TryGetProperty("positionSec", out var ps) && ps.TryGetDouble(out var pd) ? pd : 0;
                var rate = party.TryGetProperty("playbackRate", out var pr) && pr.TryGetDouble(out var rd) ? rd : 1.0;
                var updatedAt = party.TryGetProperty("updatedAt", out var ua) && ua.TryGetInt64(out var ual) ? ual : ServerNowMs();
                var updatedBy = party.TryGetProperty("updatedByPeerId", out var ub) ? ub.GetString() : null;
                var hostPeer = party.TryGetProperty("hostPeerId", out var hp) ? hp.GetString() : null;
                var allowGuest = party.TryGetProperty("allowParticipantControl", out var apc) && apc.ValueKind == JsonValueKind.True;

                bool urlChanged = !string.IsNullOrEmpty(newUrl) && !string.Equals(newUrl, MediaUrl, StringComparison.OrdinalIgnoreCase);
                Title = newTitle ?? Title;
                MediaUrl = newUrl ?? MediaUrl;
                HostPeerId = hostPeer ?? HostPeerId;
                AllowParticipantControl = allowGuest;
                IsPlaying = playing;
                PositionSec = pos;
                PlaybackRate = rate > 0 ? rate : 1.0;
                StateVersion = version;
                _updatedAtMs = updatedAt;

                if (urlChanged)
                {
                    _pendingApply = true;
                    OpenMediaRequested?.Invoke(MediaUrl);
                }

                if (version > _lastAppliedVersion && updatedBy != _backend.DeviceId)
                {
                    _lastAppliedVersion = version;
                    _pendingApply = true;
                    _nudgedRate = 0;
                    _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.0);
                    _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
                    ApplyPlaybackRequested?.Invoke(IsPlaying, ExpectedPositionSec(), PlaybackRate, true);
                }
            }

            if (stateRes.TryGetProperty("members", out var members) && members.ValueKind == JsonValueKind.Array)
            {
                Members.Clear();
                foreach (var m in members.EnumerateArray())
                {
                    Members.Add(new PartyMemberInfo
                    {
                        PeerId = m.TryGetProperty("peerId", out var p) ? p.GetString() : string.Empty,
                        DisplayName = m.TryGetProperty("displayName", out var d) ? d.GetString() : "Member",
                        Platform = m.TryGetProperty("platform", out var pl) ? pl.GetString() : string.Empty,
                        Role = m.TryGetProperty("role", out var r) ? r.GetString() : "guest",
                        VoiceJoined = m.TryGetProperty("voiceJoined", out var vj) && vj.ValueKind == JsonValueKind.True,
                        VoiceMuted = m.TryGetProperty("voiceMuted", out var vm) && vm.ValueKind == JsonValueKind.True,
                    });
                }
                SyncVoicePeers();
            }

            StateChanged?.Invoke();
        }

        private void ApplyMessagesPayload(JsonElement msgRes)
        {
            if (msgRes.ValueKind != JsonValueKind.Array) return;
            Messages.Clear();
            foreach (var m in msgRes.EnumerateArray())
            {
                Messages.Add(new PartyMessageInfo
                {
                    Id = m.TryGetProperty("id", out var id) ? id.GetString() : string.Empty,
                    SenderName = m.TryGetProperty("senderName", out var sn) ? sn.GetString() : string.Empty,
                    Body = m.TryGetProperty("body", out var b) ? b.GetString() : string.Empty,
                    Kind = m.TryGetProperty("kind", out var k) ? k.GetString() : "chat",
                });
            }
            StateChanged?.Invoke();
        }

        private async Task ApplySignalsPayloadAsync(string code, JsonElement sigRes)
        {
            if (!_voice.IsJoined || !_voicePresenceConfirmed || sigRes.ValueKind != JsonValueKind.Array) return;
            var ackIds = new List<string>();
            foreach (var s in sigRes.EnumerateArray())
            {
                var id = s.TryGetProperty("id", out var idp) ? idp.GetString() : null;
                var from = s.TryGetProperty("fromPeerId", out var fp) ? fp.GetString() : null;
                var kind = s.TryGetProperty("kind", out var kp) ? kp.GetString() : null;
                var payload = s.TryGetProperty("payload", out var pp) ? pp.GetString() : string.Empty;
                if (string.IsNullOrEmpty(id) || string.IsNullOrEmpty(from) || string.IsNullOrEmpty(kind)) continue;
                if (_processedSignals.Contains(id))
                {
                    ackIds.Add(id);
                    continue;
                }
                bool handled = await _voice.HandleIncomingSignalAsync(id, from, kind, payload);
                if (handled)
                {
                    _processedSignals.Add(id);
                    ackIds.Add(id);
                }
            }
            if (ackIds.Count > 0)
            {
                try { await FastRpcAsync("watchParty:ackSignals", new { code, peerId = _backend.DeviceId, signalIds = ackIds }); } catch { }
            }
        }
    }
}

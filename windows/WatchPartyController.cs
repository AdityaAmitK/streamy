using System;
using System.Collections.Generic;
using System.Linq;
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
        private CancellationTokenSource _pollCts;
        private long _lastAppliedVersion;
        private bool _pendingApply;
        private long _updatedAtMs;
        private DateTime _suppressLocalUntil = DateTime.MinValue;
        private DateTime _suppressDriftUntil = DateTime.MinValue;
        private double _lastReportedPos;
        private bool _lastReportedPlaying;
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
        public string Error { get; private set; }
        public List<PartyMemberInfo> Members { get; } = new List<PartyMemberInfo>();
        public List<PartyMessageInfo> Messages { get; } = new List<PartyMessageInfo>();

        public event Action StateChanged;
        public event Action<string> OpenMediaRequested;
        public event Action<bool, double, double> ApplyPlaybackRequested;

        public WatchPartyController(BackendClient backend, VoiceBridgeController voice)
        {
            _backend = backend;
            _voice = voice;

            _voice.StateChanged += () => StateChanged?.Invoke();
            _voice.JoinedChanged += (joined) => _ = OnVoiceJoinedChangedAsync(joined);
            _voice.SignalProduced += (toPeerId, kind, payload) => _ = SendVoiceSignalAsync(toPeerId, kind, payload);
        }

        public double ExpectedPositionSec()
        {
            if (!IsPlaying) return PositionSec;
            if (_updatedAtMs <= 0) return PositionSec;
            var elapsed = Math.Max(0, (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - _updatedAtMs) / 1000.0);
            return PositionSec + elapsed * (PlaybackRate > 0 ? PlaybackRate : 1.0);
        }

        private static bool MatchesPartyMedia(string currentUrl, string partyUrl)
        {
            var keyA = Routes.MediaKey(currentUrl);
            var keyB = Routes.MediaKey(partyUrl);
            if (keyA != null && keyA == keyB) return true;
            // Prime Video can open its full-screen overlay player directly on primevideo.com/ without a /detail/ path.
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
            if (!_pendingApply && DateTime.UtcNow < _suppressDriftUntil) return;

            var targetPos = ExpectedPositionSec();
            if (_pendingApply || currentlyPlaying != IsPlaying || Math.Abs(currentPos - targetPos) > 2.5)
            {
                _pendingApply = false;
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.5);
                _suppressDriftUntil = DateTime.UtcNow.AddSeconds(3.5);
                ApplyPlaybackRequested?.Invoke(IsPlaying, targetPos, PlaybackRate);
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
                _updatedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                _lastAppliedVersion = 0;
                _pendingApply = false;
                StartPolling();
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
                StartPolling();
                await PollOnceAsync();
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
            StopPolling();
            _voicePresenceConfirmed = false;
            _processedSignals.Clear();
            _voice.Leave(notify: false);
            Code = null;
            Title = null;
            MediaUrl = null;
            _pendingApply = false;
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

        public void ToggleDeafen()
        {
            _voice.SetDeafened(!_voice.IsDeafened);
        }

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
        }

        private async Task<bool> PublishVoiceStateAsync(bool joined, bool muted, bool muteOnly)
        {
            if (!IsInParty || !_backend.IsSignedIn) return false;
            try
            {
                _voiceGen++;
                if (muteOnly)
                {
                    await _backend.RpcAsync("watchParty:setVoiceState", new
                    {
                        code = Code,
                        peerId = _backend.DeviceId,
                        voiceJoined = joined,
                        voiceMuted = muted,
                        muteOnly = true,
                        voiceGen = _voiceGen,
                    });
                }
                else
                {
                    await _backend.RpcAsync("watchParty:setVoiceState", new
                    {
                        code = Code,
                        peerId = _backend.DeviceId,
                        voiceJoined = joined,
                        voiceMuted = muted,
                        voiceGen = _voiceGen,
                    });
                }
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
                await _backend.RpcAsync("watchParty:sendSignal", new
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
                await _backend.RpcAsync("watchParty:sendMessage", new
                {
                    code = Code,
                    peerId = _backend.DeviceId,
                    body = body.Trim(),
                    kind = "chat",
                    actionId = Guid.NewGuid().ToString(),
                });
                await PollOnceAsync();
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
            _suppressDriftUntil = DateTime.UtcNow.AddSeconds(3.5);
            try
            {
                IsPlaying = isPlaying;
                PositionSec = positionSec;
                PlaybackRate = playbackRate > 0 ? playbackRate : 1.0;
                _updatedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

                var res = await _backend.RpcAsync("watchParty:syncPlayback", new
                {
                    code = Code,
                    peerId = _backend.DeviceId,
                    isPlaying,
                    positionSec,
                    playbackRate = PlaybackRate,
                    baseVersion = StateVersion,
                    clientUpdatedAt = _updatedAtMs,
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

        private void StartPolling()
        {
            StopPolling();
            _pollCts = new CancellationTokenSource();
            var token = _pollCts.Token;
            _ = Task.Run(async () =>
            {
                int tick = 0;
                while (!token.IsCancellationRequested && IsInParty)
                {
                    await PollOnceAsync();
                    tick++;
                    if (tick % 8 == 0 && IsInParty)
                    {
                        try
                        {
                            await _backend.RpcAsync("watchParty:heartbeat", new
                            {
                                code = Code,
                                peerId = _backend.DeviceId,
                                reportedPositionSec = _lastReportedPos,
                                reportedPlaying = _lastReportedPlaying,
                            });
                        }
                        catch { }
                    }
                    try { await Task.Delay(1200, token); } catch { break; }
                }
            }, token);
        }

        private void StopPolling()
        {
            try { _pollCts?.Cancel(); } catch { }
            _pollCts = null;
        }

        private async Task PollOnceAsync()
        {
            var code = Code;
            if (string.IsNullOrEmpty(code) || !_backend.IsSignedIn) return;
            try
            {
                var stateRes = await _backend.RpcAsync("watchParty:state", new { code, peerId = _backend.DeviceId });
                if (stateRes.ValueKind == JsonValueKind.Object && stateRes.TryGetProperty("party", out var party))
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
                    var updatedAt = party.TryGetProperty("updatedAt", out var ua) && ua.TryGetInt64(out var ual) ? ual : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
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
                        _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.5);
                        _suppressDriftUntil = DateTime.UtcNow.AddSeconds(3.5);
                        ApplyPlaybackRequested?.Invoke(IsPlaying, ExpectedPositionSec(), PlaybackRate);
                    }
                }

                if (stateRes.ValueKind == JsonValueKind.Object && stateRes.TryGetProperty("members", out var members) && members.ValueKind == JsonValueKind.Array)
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

                if (_voice.IsJoined && _voicePresenceConfirmed)
                {
                    await PollVoiceSignalsAsync(code);
                }

                var msgRes = await _backend.RpcAsync("watchParty:messages", new { code, peerId = _backend.DeviceId });
                if (msgRes.ValueKind == JsonValueKind.Array)
                {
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
                }

                StateChanged?.Invoke();
            }
            catch { }
        }

        private async Task PollVoiceSignalsAsync(string code)
        {
            try
            {
                var sigRes = await _backend.RpcAsync("watchParty:signals", new { code, peerId = _backend.DeviceId });
                if (sigRes.ValueKind != JsonValueKind.Array) return;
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
                    await _backend.RpcAsync("watchParty:ackSignals", new { code, peerId = _backend.DeviceId, signalIds = ackIds });
                }
            }
            catch { }
        }
    }
}

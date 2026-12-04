using System;
using System.Collections.Generic;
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
        private CancellationTokenSource _pollCts;
        private long _lastAppliedVersion;
        private DateTime _suppressLocalUntil = DateTime.MinValue;

        public string Code { get; private set; }
        public string Title { get; private set; }
        public string MediaUrl { get; private set; }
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

        public WatchPartyController(BackendClient backend)
        {
            _backend = backend;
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
                _lastAppliedVersion = 0;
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
            Code = null;
            Title = null;
            MediaUrl = null;
            Members.Clear();
            Messages.Clear();
            Error = null;
            StateChanged?.Invoke();
            if (!string.IsNullOrEmpty(code) && _backend.IsSignedIn)
            {
                try { await _backend.RpcAsync("watchParty:leave", new { code, peerId = _backend.DeviceId }); } catch { }
            }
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
            try
            {
                await _backend.RpcAsync("watchParty:syncPlayback", new
                {
                    code = Code,
                    peerId = _backend.DeviceId,
                    isPlaying,
                    positionSec,
                    playbackRate = playbackRate > 0 ? playbackRate : 1.0,
                    baseVersion = StateVersion,
                    actionId = Guid.NewGuid().ToString(),
                });
            }
            catch { }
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
                    if (tick % 6 == 0 && IsInParty)
                    {
                        try { await _backend.RpcAsync("watchParty:heartbeat", new { code = Code, peerId = _backend.DeviceId }); } catch { }
                    }
                    try { await Task.Delay(1500, token); } catch { break; }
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
                    var updatedBy = party.TryGetProperty("updatedByPeerId", out var ub) ? ub.GetString() : null;

                    bool urlChanged = !string.IsNullOrEmpty(newUrl) && !string.Equals(newUrl, MediaUrl, StringComparison.OrdinalIgnoreCase);
                    Title = newTitle ?? Title;
                    MediaUrl = newUrl ?? MediaUrl;
                    IsPlaying = playing;
                    PositionSec = pos;
                    PlaybackRate = rate;
                    StateVersion = version;

                    if (urlChanged) OpenMediaRequested?.Invoke(MediaUrl);

                    if (version > _lastAppliedVersion && updatedBy != _backend.DeviceId)
                    {
                        _lastAppliedVersion = version;
                        _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2);
                        ApplyPlaybackRequested?.Invoke(playing, pos, rate);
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
    }
}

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

    internal sealed class PartyQueueItemInfo
    {
        public string Id { get; set; }
        public string Title { get; set; }
        public string MediaUrl { get; set; }
        public string Service { get; set; }
        public string PosterUrl { get; set; }
        public string AddedByName { get; set; }
        public long AddedAt { get; set; }
    }

    internal sealed class SavedRoomInfo
    {
        public string Id { get; set; }
        public string Code { get; set; }
        public string Name { get; set; }
        public string Title { get; set; }
        public string MediaUrl { get; set; }
        public string Service { get; set; }
        public string PosterUrl { get; set; }
        public string HostName { get; set; }
        public int MemberCount { get; set; }
        public int QueueCount { get; set; }
        public bool IsPlaying { get; set; }
        public bool IsCreator { get; set; }
        public long LastVisitedAt { get; set; }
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
        private bool? _suppressedEchoPlaying;
        private DateTime _suppressSeekUntil = DateTime.MinValue;
        private double _lastReportedPos;
        private bool _lastReportedPlaying;
        private bool _voicePresenceConfirmed;
        private long NextClientSeq()
        {
            var nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            while (true)
            {
                var prev = Interlocked.Read(ref _clientSeq);
                var next = Math.Max(prev + 1, nowMs);
                if (Interlocked.CompareExchange(ref _clientSeq, next, prev) == prev) return next;
            }
        }

        private long _voiceGen;
        private long _clientSeq;
        private bool _clockCalibrated;
        private string _lastAdvancedQueueItemId;
        private bool _hadMatchingPlayback;
        private string _previousMediaUrl;
        private string _pendingEpisodeKey;
        private CancellationTokenSource _episodeAdvanceCts;
        private readonly HashSet<string> _processedSignals = new HashSet<string>(StringComparer.Ordinal);

        public VoiceBridgeController Voice => _voice;
        public string Code { get; private set; }
        public string RoomName { get; private set; }
        public string Title { get; private set; }
        public string MediaUrl { get; private set; }
        public string CurrentQueueItemId { get; private set; }
        public string CreatorSubject { get; private set; }
        public string HostPeerId { get; private set; }
        public bool IsHost => !string.IsNullOrEmpty(HostPeerId) && HostPeerId == _backend.DeviceId;
        public bool IsRoomCreator => IsHost || (!string.IsNullOrEmpty(CreatorSubject) && CreatorSubject == _backend.CurrentUser?.Id);
        public bool HasNextInQueue
        {
            get
            {
                if (string.IsNullOrEmpty(CurrentQueueItemId)) return false;
                var idx = Queue.FindIndex(q => q.Id == CurrentQueueItemId);
                return idx >= 0 && idx + 1 < Queue.Count;
            }
        }
        public bool IsPlaying { get; private set; }
        public double PositionSec { get; private set; }
        public double PlaybackRate { get; private set; } = 1.0;
        public long StateVersion { get; private set; }
        public bool IsInParty => !string.IsNullOrEmpty(Code);
        public bool IsPendingApply => _pendingApply;
        public bool MatchesCurrentMedia(string url) => MatchesPartyMedia(url, MediaUrl);
        public bool WsConnected { get; private set; }
        public double ClockOffsetMs { get; private set; }
        public double ActiveRate => PlaybackRate;
        public string Error { get; private set; }
        public List<PartyMemberInfo> Members { get; } = new List<PartyMemberInfo>();
        public List<PartyMessageInfo> Messages { get; } = new List<PartyMessageInfo>();
        public List<PartyQueueItemInfo> Queue { get; } = new List<PartyQueueItemInfo>();
        public List<SavedRoomInfo> SavedRooms { get; } = new List<SavedRoomInfo>();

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
            if (string.IsNullOrEmpty(currentUrl) || string.IsNullOrEmpty(partyUrl)) return false;
            var keyA = Routes.MediaKey(currentUrl);
            var keyB = Routes.MediaKey(partyUrl);
            if (!string.IsNullOrEmpty(keyA) && !string.IsNullOrEmpty(keyB))
            {
                return string.Equals(keyA, keyB, StringComparison.OrdinalIgnoreCase);
            }
            var srcA = Routes.FindSource(currentUrl);
            var srcB = Routes.FindSource(partyUrl);
            if (srcA != null || srcB != null)
            {
                if (srcA == null || srcB == null || srcA.Id != srcB.Id) return false;
                try
                {
                    var pA = new Uri(currentUrl).AbsolutePath.TrimEnd('/').ToLowerInvariant();
                    var pB = new Uri(partyUrl).AbsolutePath.TrimEnd('/').ToLowerInvariant();
                    return pA == pB;
                }
                catch { return false; }
            }
            try
            {
                var uA = new Uri(currentUrl);
                var uB = new Uri(partyUrl);
                var hA = uA.Host.ToLowerInvariant().Replace("www.", "");
                var hB = uB.Host.ToLowerInvariant().Replace("www.", "");
                return hA == hB && uA.AbsolutePath.TrimEnd('/').ToLowerInvariant() == uB.AbsolutePath.TrimEnd('/').ToLowerInvariant();
            }
            catch { return false; }
        }

        private void CancelEpisodeAdvance()
        {
            try { _episodeAdvanceCts?.Cancel(); } catch { }
            _episodeAdvanceCts = null;
            _pendingEpisodeKey = null;
        }

        private void ConsiderEpisodeAdvance(string currentUrl, string pageTitle, double currentPos, bool currentlyPlaying)
        {
            if (!IsInParty || string.IsNullOrEmpty(MediaUrl) || string.IsNullOrEmpty(currentUrl)) return;
            var partySrc = Routes.FindSource(MediaUrl);
            var curSrc = Routes.FindSource(currentUrl);
            if (partySrc == null || curSrc == null || partySrc.Id != curSrc.Id) return;

            var epKey = Routes.WatchEpisodeKey(currentUrl);
            if (string.IsNullOrEmpty(epKey)) return;

            var partyKey = Routes.WatchEpisodeKey(MediaUrl);
            var prevKey = Routes.WatchEpisodeKey(_previousMediaUrl);
            if (string.Equals(epKey, partyKey, StringComparison.OrdinalIgnoreCase) ||
                string.Equals(epKey, prevKey, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }

            var isNetflixTitleLaunch = partySrc.Id == "netflix" &&
                string.Equals(Routes.MediaKey(MediaUrl)?.StartsWith("netflix:title/", StringComparison.Ordinal) == true ? "1" : "0", "1", StringComparison.Ordinal);

            if (!isNetflixTitleLaunch && !(_hadMatchingPlayback && (currentlyPlaying || currentPos < 15)))
            {
                return;
            }

            if (string.Equals(_pendingEpisodeKey, epKey, StringComparison.OrdinalIgnoreCase)) return;
            CancelEpisodeAdvance();
            _pendingEpisodeKey = epKey;
            var cts = new CancellationTokenSource();
            _episodeAdvanceCts = cts;
            var capturedCode = Code;
            var capturedPartyUrl = MediaUrl;
            var capturedTitle = string.IsNullOrWhiteSpace(pageTitle) ? Title : pageTitle;
            var serviceId = curSrc.Id;

            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(1300, cts.Token);
                    if (cts.IsCancellationRequested || Code != capturedCode || MediaUrl != capturedPartyUrl) return;
                    await BroadcastMediaSwitchAsync(currentUrl, capturedTitle, serviceId, Math.Max(0, currentPos), currentlyPlaying);
                }
                catch { }
            });
        }

        public async Task BroadcastMediaSwitchAsync(string mediaUrl, string title, string serviceId, double positionSec, bool isPlaying)
        {
            if (!IsInParty || string.IsNullOrEmpty(mediaUrl)) return;
            try
            {
                var seq = NextClientSeq();
                var args = new Dictionary<string, object>
                {
                    ["code"] = Code,
                    ["peerId"] = _backend.DeviceId,
                    ["isPlaying"] = isPlaying,
                    ["positionSec"] = Math.Max(0, positionSec),
                    ["playbackRate"] = PlaybackRate > 0 ? PlaybackRate : 1.0,
                    ["mediaUrl"] = mediaUrl,
                    ["title"] = string.IsNullOrWhiteSpace(title) ? (Title ?? "Watch Party") : title,
                    ["baseVersion"] = StateVersion,
                    ["actionId"] = Guid.NewGuid().ToString(),
                    ["clientSeq"] = seq,
                };
                if (_clockCalibrated) args["clientUpdatedAt"] = ServerNowMs();
                if (!string.IsNullOrEmpty(serviceId)) args["service"] = serviceId;
                var res = await FastRpcAsync("watchParty:syncPlayback", args);
                bool applied = !res.TryGetProperty("applied", out var ap) || ap.ValueKind != JsonValueKind.False;
                if (applied)
                {
                    if (res.ValueKind == JsonValueKind.Object && res.TryGetProperty("stateVersion", out var sv) && sv.TryGetInt64(out var ver))
                    {
                        _lastAppliedVersion = Math.Max(_lastAppliedVersion, ver);
                        StateVersion = Math.Max(StateVersion, ver);
                    }
                    _previousMediaUrl = MediaUrl;
                    MediaUrl = mediaUrl;
                    if (!string.IsNullOrWhiteSpace(title)) Title = title;
                    _hadMatchingPlayback = true;
                    CancelEpisodeAdvance();
                    StateChanged?.Invoke();
                }
                else
                {
                    _pendingApply = true;
                    _ = PollHttpFallbackAsync();
                }
            }
            catch { }
        }

        public void OnPlayerReady(string currentUrl, double currentPos, bool currentlyPlaying, double duration = 0, string pageTitle = null, bool isLive = false)
        {
            _lastReportedPos = currentPos;
            _lastReportedPlaying = currentlyPlaying;
            if (!IsInParty || string.IsNullOrEmpty(MediaUrl)) return;
            if (!MatchesPartyMedia(currentUrl, MediaUrl))
            {
                if (duration > 0 || currentlyPlaying)
                {
                    ConsiderEpisodeAdvance(currentUrl, pageTitle, currentPos, currentlyPlaying);
                }
                return;
            }
            _hadMatchingPlayback = true;
            CancelEpisodeAdvance();

            // Auto-advance to the next queued video when the current video finishes.
            if (!isLive && !currentlyPlaying && duration > 5 && currentPos >= 0 && duration - currentPos <= 1.5 &&
                !string.IsNullOrEmpty(CurrentQueueItemId) && HasNextInQueue &&
                _lastAdvancedQueueItemId != CurrentQueueItemId)
            {
                _lastAdvancedQueueItemId = CurrentQueueItemId;
                _ = AdvanceQueueAsync(CurrentQueueItemId);
                return;
            }

            var targetPos = ExpectedPositionSec();
            var drift = currentPos - targetPos; // positive = ahead, negative = behind
            var absDrift = Math.Abs(drift);

            if (_pendingApply)
            {
                if (currentlyPlaying == IsPlaying && (isLive || absDrift <= 1.5))
                {
                    _pendingApply = false;
                    return;
                }
                if (DateTime.UtcNow >= _suppressSeekUntil)
                {
                    _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.5);
                    _suppressedEchoPlaying = IsPlaying;
                    _suppressSeekUntil = DateTime.UtcNow.AddSeconds(1.5);
                    ApplyPlaybackRequested?.Invoke(IsPlaying, targetPos, PlaybackRate, !isLive && absDrift > 0.8);
                }
                return;
            }

            if (DateTime.UtcNow < _suppressSeekUntil) return;

            // Play/pause state mismatch -> reconcile right away
            if (currentlyPlaying != IsPlaying)
            {
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.8);
                _suppressedEchoPlaying = IsPlaying;
                _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.0);
                ApplyPlaybackRequested?.Invoke(IsPlaying, targetPos, PlaybackRate, !isLive && absDrift > 0.8);
                return;
            }

            if (isLive) return;

            if (!IsPlaying)
            {
                if (absDrift > 1.0)
                {
                    _suppressLocalUntil = DateTime.UtcNow.AddSeconds(1.8);
                    _suppressedEchoPlaying = false;
                    _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
                    ApplyPlaybackRequested?.Invoke(false, targetPos, PlaybackRate, true);
                }
                return;
            }

            // Only hard-seek if drift exceeds 1.8s (at most once per 5s to prevent seek-rebuffer loops).
            if (absDrift > 1.8)
            {
                _suppressLocalUntil = DateTime.UtcNow.AddSeconds(2.0);
                _suppressedEchoPlaying = true;
                _suppressSeekUntil = DateTime.UtcNow.AddSeconds(5.0);
                ApplyPlaybackRequested?.Invoke(true, targetPos, PlaybackRate, true);
            }
        }

        public async Task RefreshSavedRoomsAsync()
        {
            if (!_backend.IsSignedIn)
            {
                SavedRooms.Clear();
                StateChanged?.Invoke();
                return;
            }
            try
            {
                var res = await _backend.RpcAsync("watchParty:myRooms", new { });
                SavedRooms.Clear();
                if (res.ValueKind == JsonValueKind.Array)
                {
                    foreach (var r in res.EnumerateArray())
                    {
                        SavedRooms.Add(new SavedRoomInfo
                        {
                            Id = r.TryGetProperty("id", out var id) ? id.GetString() : string.Empty,
                            Code = r.TryGetProperty("code", out var c) ? c.GetString() : string.Empty,
                            Name = r.TryGetProperty("name", out var n) ? n.GetString() : "Watch Party",
                            Title = r.TryGetProperty("title", out var t) ? t.GetString() : string.Empty,
                            MediaUrl = r.TryGetProperty("mediaUrl", out var mu) ? mu.GetString() : string.Empty,
                            Service = r.TryGetProperty("service", out var sv) ? sv.GetString() : null,
                            PosterUrl = r.TryGetProperty("posterUrl", out var pu) ? pu.GetString() : null,
                            HostName = r.TryGetProperty("hostName", out var hn) ? hn.GetString() : string.Empty,
                            MemberCount = r.TryGetProperty("memberCount", out var mc) && mc.TryGetInt32(out var mci) ? mci : 0,
                            QueueCount = r.TryGetProperty("queueCount", out var qc) && qc.TryGetInt32(out var qci) ? qci : 0,
                            IsPlaying = r.TryGetProperty("isPlaying", out var ip) && ip.ValueKind == JsonValueKind.True,
                            IsCreator = r.TryGetProperty("isCreator", out var ic) && ic.ValueKind == JsonValueKind.True,
                            LastVisitedAt = r.TryGetProperty("lastVisitedAt", out var lv) && lv.TryGetInt64(out var lvl) ? lvl : 0,
                        });
                    }
                }
                StateChanged?.Invoke();
            }
            catch { }
        }

        public async Task<bool> CreatePartyAsync(string title, string mediaUrl, string serviceId, double positionSec, bool isPlaying, string roomName = null)
        {
            if (!_backend.IsSignedIn) { Error = "Sign in first to start a Watch Party."; StateChanged?.Invoke(); return false; }
            Error = null;
            try
            {
                var displayName = _backend.CurrentUser?.Name ?? _backend.CurrentUser?.Email ?? "Windows";
                var trimmedName = (roomName ?? string.Empty).Trim();
                var trimmedUrl = (mediaUrl ?? string.Empty).Trim();
                var trimmedTitle = (title ?? string.Empty).Trim();
                var args = new Dictionary<string, object>
                {
                    ["peerId"] = _backend.DeviceId,
                    ["displayName"] = displayName,
                    ["platform"] = "windows",
                    ["positionSec"] = Math.Max(0, positionSec),
                    ["isPlaying"] = !string.IsNullOrEmpty(trimmedUrl) && isPlaying,
                    ["allowParticipantControl"] = true,
                };
                if (!string.IsNullOrEmpty(trimmedName)) args["name"] = trimmedName;
                if (!string.IsNullOrEmpty(trimmedTitle)) args["title"] = trimmedTitle;
                if (!string.IsNullOrEmpty(trimmedUrl))
                {
                    args["mediaUrl"] = trimmedUrl;
                    if (!string.IsNullOrEmpty(serviceId)) args["service"] = serviceId;
                }
                var res = await _backend.RpcAsync("watchParty:create", args);
                Code = res.GetProperty("code").GetString();
                RoomName = !string.IsNullOrEmpty(trimmedName) ? trimmedName : (!string.IsNullOrEmpty(trimmedTitle) ? trimmedTitle : "Watch Party");
                Title = trimmedTitle;
                MediaUrl = trimmedUrl;
                HostPeerId = _backend.DeviceId;
                PositionSec = positionSec;
                IsPlaying = !string.IsNullOrEmpty(trimmedUrl) && isPlaying;
                PlaybackRate = 1.0;
                StateVersion = 0;
                _updatedAtMs = ServerNowMs();
                _lastAppliedVersion = 0;
                _lastAdvancedQueueItemId = null;
                _pendingApply = false;
                StartLiveSession();
                _ = RefreshSavedRoomsAsync();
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

        public async Task<bool> StartLiveWatchlistAsync(string watchlistId, string itemId = null)
        {
            if (!_backend.IsSignedIn) { Error = "Sign in first to start a Watch Party."; StateChanged?.Invoke(); return false; }
            if (string.IsNullOrWhiteSpace(watchlistId)) return false;
            Error = null;
            try
            {
                var displayName = _backend.CurrentUser?.Name ?? _backend.CurrentUser?.Email ?? "Windows";
                var args = new Dictionary<string, object>
                {
                    ["watchlistId"] = watchlistId,
                    ["peerId"] = _backend.DeviceId,
                    ["displayName"] = displayName,
                    ["platform"] = "windows",
                };
                if (!string.IsNullOrWhiteSpace(itemId)) args["itemId"] = itemId;
                var res = await _backend.RpcAsync("watchlist:startLive", args);
                Code = res.GetProperty("code").GetString();
                StateVersion = 0;
                _lastAppliedVersion = 0;
                _lastAdvancedQueueItemId = null;
                _pendingApply = true;
                StartLiveSession();
                _ = RefreshSavedRoomsAsync();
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
            var trimmed = (rawCode ?? string.Empty).Trim();
            var linkMatch = System.Text.RegularExpressions.Regex.Match(trimmed, @"(?:streamy://party/|/party/)([A-Za-z0-9]{6})", System.Text.RegularExpressions.RegexOptions.IgnoreCase);
            var code = (linkMatch.Success ? linkMatch.Groups[1].Value : trimmed).Trim().ToUpperInvariant();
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
                StateVersion = 0;
                _lastAppliedVersion = 0;
                _pendingApply = true;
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
            RoomName = null;
            Title = null;
            MediaUrl = null;
            CurrentQueueItemId = null;
            CreatorSubject = null;
            StateVersion = 0;
            _lastAppliedVersion = 0;
            _lastAdvancedQueueItemId = null;
            _hadMatchingPlayback = false;
            _previousMediaUrl = null;
            CancelEpisodeAdvance();
            _pendingApply = false;
            Members.Clear();
            Messages.Clear();
            Queue.Clear();
            Error = null;
            StateChanged?.Invoke();
            if (!string.IsNullOrEmpty(code) && _backend.IsSignedIn)
            {
                try { await _backend.RpcAsync("watchParty:leave", new { code, peerId = _backend.DeviceId }); } catch { }
                _ = RefreshSavedRoomsAsync();
            }
        }

        public async Task RenameRoomAsync(string newName)
        {
            var trimmed = (newName ?? string.Empty).Trim();
            if (!IsInParty || string.IsNullOrEmpty(trimmed)) return;
            try
            {
                await FastRpcAsync("watchParty:renameRoom", new { code = Code, peerId = _backend.DeviceId, name = trimmed });
                RoomName = trimmed;
                StateChanged?.Invoke();
                _ = RefreshSavedRoomsAsync();
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task ForgetRoomAsync(string code)
        {
            if (string.IsNullOrEmpty(code) || !_backend.IsSignedIn) return;
            if (Code == code) await LeavePartyAsync();
            try
            {
                await _backend.RpcAsync("watchParty:forgetRoom", new { code });
                SavedRooms.RemoveAll(r => r.Code == code);
                StateChanged?.Invoke();
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task DeleteRoomAsync(string code)
        {
            if (string.IsNullOrEmpty(code) || !_backend.IsSignedIn) return;
            var wasActive = Code == code;
            try
            {
                var args = new Dictionary<string, object> { ["code"] = code };
                if (wasActive) args["peerId"] = _backend.DeviceId;
                await _backend.RpcAsync("watchParty:deleteRoom", args);
                SavedRooms.RemoveAll(r => r.Code == code);
                if (wasActive) await LeavePartyAsync();
                else StateChanged?.Invoke();
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task<bool> AddToQueueAsync(string targetCode, string title, string mediaUrl, string serviceId = null, string posterUrl = null, bool playNow = false)
        {
            if (!_backend.IsSignedIn) { Error = "Sign in first."; StateChanged?.Invoke(); return false; }
            var code = (targetCode ?? Code ?? SavedRooms.FirstOrDefault()?.Code ?? string.Empty).Trim().ToUpperInvariant();
            if (code.Length != 6) { Error = "Create or join a Watch Party room first."; StateChanged?.Invoke(); return false; }
            var trimmedUrl = (mediaUrl ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(trimmedUrl)) return false;
            var resolvedTitle = (title ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(resolvedTitle))
            {
                try { resolvedTitle = new Uri(trimmedUrl).Host; } catch { resolvedTitle = "Video"; }
            }
            if (string.IsNullOrEmpty(serviceId))
            {
                serviceId = Routes.FindSource(trimmedUrl)?.Id;
            }
            var args = new Dictionary<string, object>
            {
                ["code"] = code,
                ["title"] = resolvedTitle,
                ["mediaUrl"] = trimmedUrl,
                ["playNow"] = playNow,
            };
            if (Code == code) args["peerId"] = _backend.DeviceId;
            if (!string.IsNullOrEmpty(serviceId)) args["service"] = serviceId;
            if (!string.IsNullOrEmpty(posterUrl)) args["posterUrl"] = posterUrl;
            try
            {
                await FastRpcAsync("watchParty:addToQueue", args);
                Error = null;
                _ = RefreshSavedRoomsAsync();
                StateChanged?.Invoke();
                return true;
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); return false; }
        }

        public async Task PlayQueueItemAsync(string itemId)
        {
            if (!IsInParty || string.IsNullOrEmpty(itemId)) return;
            try
            {
                await FastRpcAsync("watchParty:playQueueItem", new { code = Code, peerId = _backend.DeviceId, itemId });
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task RemoveFromQueueAsync(string itemId)
        {
            if (!IsInParty || string.IsNullOrEmpty(itemId)) return;
            try
            {
                await FastRpcAsync("watchParty:removeFromQueue", new { code = Code, peerId = _backend.DeviceId, itemId });
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task MoveQueueItemAsync(string itemId, int offset)
        {
            if (!IsInParty || string.IsNullOrEmpty(itemId)) return;
            var idx = Queue.FindIndex(q => q.Id == itemId);
            var dest = idx + offset;
            if (idx < 0 || dest < 0 || dest >= Queue.Count) return;
            var ids = Queue.Select(q => q.Id).ToList();
            var moved = ids[idx];
            ids.RemoveAt(idx);
            ids.Insert(dest, moved);
            try
            {
                await FastRpcAsync("watchParty:reorderQueue", new { code = Code, peerId = _backend.DeviceId, itemIds = ids });
            }
            catch (Exception ex) { Error = ex.Message; StateChanged?.Invoke(); }
        }

        public async Task AdvanceQueueAsync(string fromItemId = null)
        {
            if (!IsInParty) return;
            var args = new Dictionary<string, object> { ["code"] = Code, ["peerId"] = _backend.DeviceId };
            if (!string.IsNullOrEmpty(fromItemId)) args["fromItemId"] = fromItemId;
            try
            {
                await FastRpcAsync("watchParty:advanceQueue", args);
            }
            catch { }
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
            if (!IsInParty) return;
            _pendingApply = false;
            if (DateTime.UtcNow < _suppressLocalUntil)
            {
                if (_suppressedEchoPlaying == null || isPlaying == _suppressedEchoPlaying.Value) return;
                _suppressLocalUntil = DateTime.MinValue;
                _suppressedEchoPlaying = null;
            }
            _suppressSeekUntil = DateTime.UtcNow.AddSeconds(2.5);
            try
            {
                var nowMs = ServerNowMs();
                IsPlaying = isPlaying;
                PositionSec = positionSec;
                PlaybackRate = playbackRate > 0 ? playbackRate : 1.0;
                _updatedAtMs = nowMs;

                var seq = NextClientSeq();
                var args = new Dictionary<string, object>
                {
                    ["code"] = Code,
                    ["peerId"] = _backend.DeviceId,
                    ["isPlaying"] = isPlaying,
                    ["positionSec"] = positionSec,
                    ["playbackRate"] = PlaybackRate,
                    ["baseVersion"] = StateVersion,
                    ["actionId"] = Guid.NewGuid().ToString(),
                    ["clientSeq"] = seq,
                };
                if (_clockCalibrated) args["clientUpdatedAt"] = nowMs;
                var res = await FastRpcAsync("watchParty:syncPlayback", args);
                bool applied = !res.TryGetProperty("applied", out var ap) || ap.ValueKind != JsonValueKind.False;
                if (applied)
                {
                    if (res.ValueKind == JsonValueKind.Object && res.TryGetProperty("stateVersion", out var sv) && sv.TryGetInt64(out var svl))
                    {
                        StateVersion = Math.Max(StateVersion, svl);
                        _lastAppliedVersion = Math.Max(_lastAppliedVersion, svl);
                    }
                }
                else
                {
                    _pendingApply = true;
                    _ = PollHttpFallbackAsync();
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
                            _clockCalibrated = true;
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

                var newName = party.TryGetProperty("name", out var nm) ? nm.GetString() : null;
                var newCreator = party.TryGetProperty("creatorSubject", out var cs) ? cs.GetString() : null;
                var newQueueItemId = party.TryGetProperty("currentQueueItemId", out var cq) ? cq.GetString() : null;
                var newUrl = party.TryGetProperty("mediaUrl", out var mu) ? mu.GetString() : null;
                var newTitle = party.TryGetProperty("title", out var t) ? t.GetString() : null;
                var version = party.TryGetProperty("stateVersion", out var v) && v.TryGetInt64(out var vl) ? vl : 0;
                if (version > 0 && version < StateVersion)
                {
                    return;
                }
                var playing = party.TryGetProperty("isPlaying", out var ip) && ip.ValueKind == JsonValueKind.True;
                var pos = party.TryGetProperty("positionSec", out var ps) && ps.TryGetDouble(out var pd) ? pd : 0;
                var rate = party.TryGetProperty("playbackRate", out var pr) && pr.TryGetDouble(out var rd) ? rd : 1.0;
                var updatedAt = party.TryGetProperty("updatedAt", out var ua) && ua.TryGetInt64(out var ual) ? ual : ServerNowMs();
                var updatedBy = party.TryGetProperty("updatedByPeerId", out var ub) ? ub.GetString() : null;
                var hostPeer = party.TryGetProperty("hostPeerId", out var hp) ? hp.GetString() : null;

                bool urlChanged = !string.IsNullOrEmpty(newUrl) && !string.Equals(newUrl, MediaUrl, StringComparison.OrdinalIgnoreCase);
                if (urlChanged)
                {
                    _previousMediaUrl = MediaUrl;
                    _hadMatchingPlayback = false;
                    CancelEpisodeAdvance();
                }
                RoomName = !string.IsNullOrWhiteSpace(newName) ? newName : (!string.IsNullOrWhiteSpace(newTitle) ? newTitle : (RoomName ?? "Watch Party"));
                CreatorSubject = newCreator ?? CreatorSubject;
                CurrentQueueItemId = newQueueItemId;
                Title = newTitle ?? string.Empty;
                MediaUrl = newUrl ?? string.Empty;
                HostPeerId = hostPeer ?? HostPeerId;
                IsPlaying = playing;
                PositionSec = pos;
                PlaybackRate = rate > 0 ? rate : 1.0;
                StateVersion = version;
                _updatedAtMs = updatedAt;

                if (urlChanged)
                {
                    _lastAdvancedQueueItemId = null;
                    _pendingApply = true;
                    OpenMediaRequested?.Invoke(MediaUrl);
                }

                if (version > _lastAppliedVersion && updatedBy != _backend.DeviceId)
                {
                    _lastAppliedVersion = version;
                    _pendingApply = true;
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

            if (stateRes.TryGetProperty("queue", out var queueEl) && queueEl.ValueKind == JsonValueKind.Array)
            {
                Queue.Clear();
                foreach (var q in queueEl.EnumerateArray())
                {
                    Queue.Add(new PartyQueueItemInfo
                    {
                        Id = q.TryGetProperty("id", out var qid) ? qid.GetString() : string.Empty,
                        Title = q.TryGetProperty("title", out var qt) ? qt.GetString() : "Video",
                        MediaUrl = q.TryGetProperty("mediaUrl", out var qm) ? qm.GetString() : string.Empty,
                        Service = q.TryGetProperty("service", out var qs) ? qs.GetString() : null,
                        PosterUrl = q.TryGetProperty("posterUrl", out var qp) ? qp.GetString() : null,
                        AddedByName = q.TryGetProperty("addedByName", out var qa) ? qa.GetString() : string.Empty,
                        AddedAt = q.TryGetProperty("addedAt", out var qat) && qat.TryGetInt64(out var qatl) ? qatl : 0,
                    });
                }
            }

            StateChanged?.Invoke();
        }

        private void ApplyMessagesPayload(JsonElement msgRes)
        {
            if (msgRes.ValueKind != JsonValueKind.Array) return;
            Messages.Clear();
            foreach (var m in msgRes.EnumerateArray())
            {
                var sender = m.TryGetProperty("displayName", out var dn) ? dn.GetString()
                    : (m.TryGetProperty("senderName", out var sn) ? sn.GetString() : string.Empty);
                Messages.Add(new PartyMessageInfo
                {
                    Id = m.TryGetProperty("id", out var id) ? id.GetString() : string.Empty,
                    SenderName = sender,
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

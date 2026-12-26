using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;

namespace Streamy
{
    internal sealed class WatchlistItem
    {
        public string Id { get; set; }
        public string Title { get; set; }
        public string Service { get; set; }
        public string Url { get; set; }
        public string Artwork { get; set; }
        public DateTime DateAdded { get; set; }
        public DateTime? WatchedAt { get; set; }
        public DateTime? ModifiedAt { get; set; }

        public bool IsWatched => WatchedAt.HasValue;
        public DateTime LastModified => ModifiedAt ?? WatchedAt ?? DateAdded;
    }

    internal sealed class HistoryItem
    {
        public string Id { get; set; }
        public string Service { get; set; }
        public string Url { get; set; }
        public string Title { get; set; }
        public string Artwork { get; set; }
        public double Position { get; set; }
        public double Duration { get; set; }
        public DateTime UpdatedAt { get; set; }
        public bool Completed { get; set; }

        public double Progress => Duration > 0 && Duration <= 24 * 3600 ? Math.Min(Math.Max(Position / Duration, 0), 1) : 0;
        public bool IsInProgress => !Completed && Position > 5 && Duration > 0 && Duration <= 24 * 3600 && !(Progress >= 0.85 && Duration - Position < 120);
    }

    /// The account-wide settings shared with the Mac, iPhone and web apps, in SyncedSettings.swift's format.
    internal sealed class SyncedSettingsSnapshot
    {
        public Dictionary<string, string> Strings { get; set; } = new Dictionary<string, string>();
        public Dictionary<string, bool> Bools { get; set; } = new Dictionary<string, bool>();

        public string GetString(string key) => Strings != null && Strings.TryGetValue(key, out var v) ? v : null;
        public bool? GetBool(string key) => Bools != null && Bools.TryGetValue(key, out var v) ? v : (bool?)null;

        public SyncedSettingsSnapshot Clone() => new SyncedSettingsSnapshot
        {
            Strings = new Dictionary<string, string>(Strings ?? new Dictionary<string, string>()),
            Bools = new Dictionary<string, bool>(Bools ?? new Dictionary<string, bool>()),
        };
    }

    internal sealed class LibraryStore
    {
        private const string SettingsType = "Settings";
        private const string SettingsId = "settings";
        private const double PausedPositionTolerance = 0.25;

        private static readonly JsonSerializerOptions JsonOpts = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = true,
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            WriteIndented = true,
        };

        private readonly BackendClient _backend;
        private readonly string _watchlistPath;
        private readonly string _historyPath;
        private readonly string _cursorPath;
        private readonly string _settingsPath;
        private double _cursor;
        // Last settings snapshot seen from (or pushed to) the account. Keys this app doesn't use, such as languages or
        // subscriptions, stay in it so a push from Windows never erases them on other devices.
        private SyncedSettingsSnapshot _settings = new SyncedSettingsSnapshot();
        private DateTime _settingsModified = DateTime.MinValue;
        // False until one sync has run from the start of the account's change feed. Earlier versions skipped the
        // "Settings" row, so the cursor may already be past it; one full pass picks it up.
        private bool _settingsBaseline;
        private int _syncDepth;
        private bool _historyNeedsSave;
        // A null report marks a video that was playing. Keep the player report separate from the
        // history row so a remote edit does not make the next identical report look like a seek.
        private readonly Dictionary<string, PausedHistoryReport> _pausedReports = new Dictionary<string, PausedHistoryReport>();
        private readonly Dictionary<string, HistoryPush> _historyPushes = new Dictionary<string, HistoryPush>();

        private sealed class PausedHistoryReport
        {
            public string Title;
            public string Artwork;
            public double Position;
            public double Duration;
        }

        private sealed class HistoryPush
        {
            public string AccountId;
            public HistoryItem Item;
            public Task<bool> Request;
            public int Failures;
            public DateTime RetryAt;
        }

        public List<WatchlistItem> Watchlist { get; } = new List<WatchlistItem>();
        public List<HistoryItem> History { get; } = new List<HistoryItem>();
        public string SyncStatus { get; private set; } = "Signed out";

        public bool IsSyncing => _syncDepth > 0;
        /// True once a complete sync of the signed-in account has run, so its settings (or their absence) are known.
        public bool HasSettingsBaseline => _settingsBaseline;
        public SyncedSettingsSnapshot SyncedSettings => _settings.Clone();

        public event Action LibraryChanged;
        /// Raised (on the caller's thread) when the account's settings arrive from another device.
        public event Action<SyncedSettingsSnapshot> SettingsSynced;

        public LibraryStore(BackendClient backend)
        {
            _backend = backend;
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Streamy");
            Directory.CreateDirectory(dir);
            _watchlistPath = Path.Combine(dir, "watchlist.json");
            _historyPath = Path.Combine(dir, "history.json");
            _cursorPath = Path.Combine(dir, "sync-cursor.txt");
            _settingsPath = Path.Combine(dir, "synced-settings.json");
            LoadLocal();
        }

        private void LoadLocal()
        {
            try
            {
                if (File.Exists(_watchlistPath))
                {
                    var items = JsonSerializer.Deserialize<List<WatchlistItem>>(File.ReadAllText(_watchlistPath), JsonOpts);
                    if (items != null) Watchlist.AddRange(items);
                }
            }
            catch { }

            try
            {
                if (File.Exists(_historyPath))
                {
                    var items = JsonSerializer.Deserialize<List<HistoryItem>>(File.ReadAllText(_historyPath), JsonOpts);
                    if (items != null) History.AddRange(items);
                }
            }
            catch { }

            try
            {
                if (File.Exists(_cursorPath) && double.TryParse(File.ReadAllText(_cursorPath).Trim(), out var c))
                    _cursor = c;
            }
            catch { }

            try
            {
                if (File.Exists(_settingsPath))
                {
                    var stored = JsonSerializer.Deserialize<StoredSettings>(File.ReadAllText(_settingsPath), JsonOpts);
                    if (stored?.Snapshot != null)
                    {
                        _settings = Normalize(stored.Snapshot);
                        _settingsModified = stored.Modified;
                    }
                    _settingsBaseline = stored != null && stored.Baseline;
                }
            }
            catch { }
        }

        private sealed class StoredSettings
        {
            public SyncedSettingsSnapshot Snapshot { get; set; }
            public DateTime Modified { get; set; }
            public bool Baseline { get; set; }
        }

        private static SyncedSettingsSnapshot Normalize(SyncedSettingsSnapshot s)
        {
            if (s.Strings == null) s.Strings = new Dictionary<string, string>();
            if (s.Bools == null) s.Bools = new Dictionary<string, bool>();
            return s;
        }

        private void SaveSettingsLocal()
        {
            try
            {
                File.WriteAllText(_settingsPath, JsonSerializer.Serialize(new StoredSettings { Snapshot = _settings, Modified = _settingsModified, Baseline = _settingsBaseline }, JsonOpts));
            }
            catch { }
        }

        /// Account switch: the next account's settings come from the account, not from the previous one's snapshot.
        public void ResetSyncedSettings()
        {
            _settings = new SyncedSettingsSnapshot();
            _settingsModified = DateTime.MinValue;
            _settingsBaseline = false;
            SaveSettingsLocal();
        }

        /// Merges the given values into the last synced snapshot (keeping every key Windows doesn't manage) and
        /// uploads it as the account's single "Settings" row, exactly as SyncedSettings.swift encodes it.
        public async Task PushSettingsAsync(IDictionary<string, string> strings, IDictionary<string, bool> bools)
        {
            var next = _settings.Clone();
            if (strings != null)
                foreach (var kv in strings)
                {
                    if (kv.Value == null) next.Strings.Remove(kv.Key);
                    else next.Strings[kv.Key] = kv.Value;
                }
            if (bools != null)
                foreach (var kv in bools) next.Bools[kv.Key] = kv.Value;

            var now = DateTime.UtcNow;
            _settings = next;
            _settingsModified = now;
            SaveSettingsLocal();

            if (!_backend.IsSignedIn) return;
            try
            {
                // Sorted keys, like the Swift encoder, so identical settings always encode to identical bytes.
                var payload = JsonSerializer.Serialize(new SortedDictionary<string, object>(StringComparer.Ordinal)
                {
                    { "bools", new SortedDictionary<string, bool>(next.Bools, StringComparer.Ordinal) },
                    { "strings", new SortedDictionary<string, string>(next.Strings, StringComparer.Ordinal) },
                });
                await _backend.RpcAsync("sync:push", new
                {
                    items = new[]
                    {
                        new { type = SettingsType, itemId = SettingsId, data = payload, deleted = false, modified = new DateTimeOffset(now).ToUnixTimeMilliseconds() }
                    }
                });
            }
            catch { }
        }

        private void SaveLocal()
        {
            try { File.WriteAllText(_watchlistPath, JsonSerializer.Serialize(Watchlist, JsonOpts)); } catch { }
            SaveHistoryLocal();
            try { File.WriteAllText(_cursorPath, _cursor.ToString(System.Globalization.CultureInfo.InvariantCulture)); } catch { }
        }

        private void SaveHistoryLocal()
        {
            var temporaryPath = _historyPath + ".tmp";
            try
            {
                File.WriteAllText(temporaryPath, JsonSerializer.Serialize(History, JsonOpts));
                if (File.Exists(_historyPath)) File.Replace(temporaryPath, _historyPath, null);
                else File.Move(temporaryPath, _historyPath);
                _historyNeedsSave = false;
            }
            catch
            {
                _historyNeedsSave = true;
                try { File.Delete(temporaryPath); } catch { }
            }
        }

        public bool IsInWatchlist(string url)
        {
            if (string.IsNullOrEmpty(url)) return false;
            return Watchlist.Any(w => string.Equals(w.Url, url, StringComparison.OrdinalIgnoreCase));
        }

        public WatchlistItem AddToWatchlist(string title, string serviceId, string url, string artwork = null)
        {
            var existing = Watchlist.FirstOrDefault(w => string.Equals(w.Url, url, StringComparison.OrdinalIgnoreCase));
            if (existing != null)
            {
                bool changed = false;
                if (!string.IsNullOrWhiteSpace(title) && SharedWatchlistController.IsSuspiciousTitle(existing.Title) && !SharedWatchlistController.IsSuspiciousTitle(title))
                {
                    existing.Title = title.Trim();
                    changed = true;
                }
                var cleanArt = SharedWatchlistController.SanitizePosterUrl(artwork, url);
                if (!string.IsNullOrWhiteSpace(cleanArt) && (string.IsNullOrWhiteSpace(existing.Artwork) || existing.Artwork.StartsWith("blob:", StringComparison.OrdinalIgnoreCase)))
                {
                    existing.Artwork = cleanArt;
                    changed = true;
                }
                if (changed)
                {
                    var nowExisting = DateTime.UtcNow;
                    existing.ModifiedAt = nowExisting;
                    SaveLocal();
                    LibraryChanged?.Invoke();
                    _ = PushItemAsync("WatchlistItem", existing.Id, existing, false, nowExisting);
                }
                return existing;
            }

            var now = DateTime.UtcNow;
            var item = new WatchlistItem
            {
                Id = Guid.NewGuid().ToString().ToUpperInvariant(),
                Title = string.IsNullOrWhiteSpace(title) ? "Untitled" : title.Trim(),
                Service = serviceId ?? "netflix",
                Url = url,
                Artwork = artwork,
                DateAdded = now,
                ModifiedAt = now,
            };
            Watchlist.Insert(0, item);
            SaveLocal();
            LibraryChanged?.Invoke();
            _ = PushItemAsync("WatchlistItem", item.Id, item, false, now);
            return item;
        }

        private readonly HashSet<string> _repairedYouTubeIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        public async Task RepairBrokenYouTubeWatchlistAsync()
        {
            var candidates = Watchlist.Where(w =>
                !_repairedYouTubeIds.Contains(w.Id) &&
                (w.Service == "youtube" || SharedWatchlistController.ExtractYouTubeId(w.Url) != null) &&
                (SharedWatchlistController.IsSuspiciousTitle(w.Title) ||
                 string.IsNullOrWhiteSpace(w.Artwork) ||
                 w.Artwork.StartsWith("blob:", StringComparison.OrdinalIgnoreCase))).ToList();
            if (candidates.Count == 0) return;

            bool anyChanged = false;
            foreach (var item in candidates)
            {
                _repairedYouTubeIds.Add(item.Id);
                var meta = await SharedWatchlistController.FetchYouTubeOEmbedAsync(item.Url);
                var cleanThumb = SharedWatchlistController.YouTubeThumbnailUrl(item.Url) ?? meta?.ThumbnailUrl;
                bool itemChanged = false;
                if (SharedWatchlistController.IsSuspiciousTitle(item.Title) && meta != null && !string.IsNullOrWhiteSpace(meta.Value.Title))
                {
                    item.Title = meta.Value.Title;
                    itemChanged = true;
                }
                if ((string.IsNullOrWhiteSpace(item.Artwork) || item.Artwork.StartsWith("blob:", StringComparison.OrdinalIgnoreCase)) && !string.IsNullOrWhiteSpace(cleanThumb))
                {
                    item.Artwork = cleanThumb;
                    itemChanged = true;
                }
                if (itemChanged)
                {
                    var nowRepair = DateTime.UtcNow;
                    item.ModifiedAt = nowRepair;
                    anyChanged = true;
                    _ = PushItemAsync("WatchlistItem", item.Id, item, false, nowRepair);
                }
            }
            if (anyChanged)
            {
                SaveLocal();
                LibraryChanged?.Invoke();
            }
        }

        public void RemoveFromWatchlist(string id)
        {
            var idx = Watchlist.FindIndex(w => string.Equals(w.Id, id, StringComparison.OrdinalIgnoreCase));
            if (idx < 0) return;
            var removed = Watchlist[idx];
            Watchlist.RemoveAt(idx);
            SaveLocal();
            LibraryChanged?.Invoke();
            _ = PushItemAsync("WatchlistItem", removed.Id, null, true, DateTime.UtcNow);
        }

        public void ToggleWatched(string id)
        {
            var item = Watchlist.FirstOrDefault(w => string.Equals(w.Id, id, StringComparison.OrdinalIgnoreCase));
            if (item == null) return;
            var now = DateTime.UtcNow;
            item.WatchedAt = item.IsWatched ? (DateTime?)null : now;
            item.ModifiedAt = now;
            SaveLocal();
            LibraryChanged?.Invoke();
            _ = PushItemAsync("WatchlistItem", item.Id, item, false, now);
        }

        public void RecordHistory(string serviceId, string url, string title, double position, double duration, bool playing, string artwork = null, bool seeked = false)
        {
            if (string.IsNullOrEmpty(serviceId) || string.IsNullOrEmpty(url) || duration <= 30 || duration > 24 * 3600 || position <= 2)
                return;

            var id = serviceId + ":" + url;
            var existing = History.FirstOrDefault(h => h.Id == id);
            if (!playing && existing == null) return;

            var now = DateTime.UtcNow;
            var cleanTitle = string.IsNullOrWhiteSpace(title) ? null : title.Trim();
            var nextTitle = cleanTitle ?? existing?.Title ?? serviceId;
            var nextArtwork = artwork ?? existing?.Artwork;
            var completed = position / duration >= 0.92;
            if (playing)
            {
                _pausedReports[id] = null;
                if (existing != null && (now - existing.UpdatedAt).TotalSeconds < 10)
                {
                    RetryHistoryCheckpoint(existing, now);
                    return;
                }
            }
            else
            {
                var justPaused = _pausedReports.TryGetValue(id, out var previous) && previous == null;
                var previousPosition = previous?.Position ?? existing.Position;
                var previousDuration = previous?.Duration ?? existing.Duration;
                var positionChanged = Math.Abs(position - previousPosition) >
                    (seeked || justPaused ? 0 : PausedPositionTolerance);
                var durationChanged = duration != previousDuration;
                var titleChanged = previous != null && cleanTitle != previous.Title;
                var artworkChanged = previous != null && artwork != previous.Artwork;
                if (previous == null || positionChanged || durationChanged || titleChanged || artworkChanged)
                {
                    _pausedReports[id] = new PausedHistoryReport
                    {
                        Position = positionChanged || previous == null ? position : previousPosition,
                        Duration = duration,
                        Title = cleanTitle,
                        Artwork = artwork,
                    };
                }
                if (!positionChanged) position = existing.Position;
                if (!durationChanged) duration = existing.Duration;
                if (previous != null && !titleChanged) nextTitle = existing.Title;
                if (previous != null && !artworkChanged) nextArtwork = existing.Artwork;
                completed = previous == null || positionChanged || durationChanged
                    ? position / duration >= 0.92
                    : existing.Completed;
                if (!justPaused && position == existing.Position && duration == existing.Duration &&
                    nextTitle == existing.Title && nextArtwork == existing.Artwork &&
                    completed == existing.Completed)
                {
                    RetryHistoryCheckpoint(existing, now);
                    return;
                }
            }

            var item = new HistoryItem
            {
                Id = id,
                Service = serviceId,
                Url = url,
                Title = nextTitle,
                Artwork = nextArtwork,
                Position = position,
                Duration = duration,
                UpdatedAt = now,
                Completed = completed,
            };
            History.RemoveAll(h => h.Id == id);
            History.Insert(0, item);
            if (History.Count > 100)
            {
                for (int i = 100; i < History.Count; i++)
                {
                    _pausedReports.Remove(History[i].Id);
                    _historyPushes.Remove(History[i].Id);
                }
                History.RemoveRange(100, History.Count - 100);
            }
            SaveHistoryLocal();
            LibraryChanged?.Invoke();
            if (_backend.IsSignedIn)
            {
                _historyPushes[id] = new HistoryPush
                {
                    AccountId = _backend.CurrentUser?.Id,
                    Item = item,
                    Request = PushItemAsync("HistoryItem", item.Id, item, false, now),
                };
            }
            else _historyPushes.Remove(id);
        }

        private void RetryHistoryCheckpoint(HistoryItem item, DateTime now)
        {
            if (_historyNeedsSave) SaveHistoryLocal();
            if (!_historyPushes.TryGetValue(item.Id, out var pending)) return;
            if (!_backend.IsSignedIn || pending.AccountId != _backend.CurrentUser?.Id || pending.Item != item)
            {
                _historyPushes.Remove(item.Id);
                return;
            }
            if (pending.Request != null)
            {
                if (!pending.Request.IsCompleted) return;
                if (pending.Request.Result)
                {
                    _historyPushes.Remove(item.Id);
                    return;
                }
                // Retry once on the next report, then back off while the same checkpoint fails.
                if (pending.Failures++ > 0)
                    pending.RetryAt = now.AddSeconds(Math.Min(15, 1 << Math.Min(pending.Failures - 2, 4)));
                pending.Request = null;
            }
            if (now < pending.RetryAt) return;
            // Retain this checkpoint's timestamp. A delayed retry must not beat a newer remote edit.
            pending.Request = PushItemAsync("HistoryItem", item.Id, item, false, item.UpdatedAt);
        }

        public void RemoveHistory(string id)
        {
            if (History.RemoveAll(h => h.Id == id) == 0) return;
            _pausedReports.Remove(id);
            _historyPushes.Remove(id);
            SaveLocal();
            LibraryChanged?.Invoke();
            _ = PushItemAsync("HistoryItem", id, null, true, DateTime.UtcNow);
        }

        public async Task SyncNowAsync(bool resetCursor = false)
        {
            if (!_backend.IsSignedIn)
            {
                SyncStatus = "Signed out";
                LibraryChanged?.Invoke();
                return;
            }

            var fullPass = resetCursor || !_settingsBaseline;
            if (fullPass) _cursor = 0;
            SyncStatus = "Syncing…";
            _syncDepth++;
            LibraryChanged?.Invoke();
            SyncedSettingsSnapshot arrivedSettings = null;

            try
            {
                for (int pageNum = 0; pageNum < 15; pageNum++)
                {
                    var result = await _backend.RpcAsync("sync:changes", new { since = _cursor });
                    if (result.ValueKind != JsonValueKind.Array) break;

                    int count = 0;
                    foreach (var change in result.EnumerateArray())
                    {
                        count++;
                        var type = change.TryGetProperty("type", out var t) ? t.GetString() : null;
                        var itemId = change.TryGetProperty("itemId", out var id) ? id.GetString() : null;
                        var data = change.TryGetProperty("data", out var d) ? d.GetString() : null;
                        var deleted = change.TryGetProperty("deleted", out var del) && del.ValueKind == JsonValueKind.True;
                        var modifiedMs = change.TryGetProperty("modified", out var mod) && mod.TryGetDouble(out var mVal) ? mVal : 0;
                        var seq = change.TryGetProperty("seq", out var sq) && sq.TryGetDouble(out var sVal) ? sVal : _cursor;
                        if (seq > _cursor) _cursor = seq;

                        var remoteTime = DateTimeOffset.FromUnixTimeMilliseconds((long)modifiedMs).UtcDateTime;
                        if (type == SettingsType)
                        {
                            var applied = ApplySettingsChange(itemId, data, deleted, remoteTime);
                            if (applied != null) arrivedSettings = applied;
                        }
                        else
                        {
                            ApplyChange(type, itemId, data, deleted, remoteTime);
                        }
                    }
                    if (count < 200) break;
                }

                Watchlist.Sort((a, b) => b.DateAdded.CompareTo(a.DateAdded));
                History.Sort((a, b) => b.UpdatedAt.CompareTo(a.UpdatedAt));
                SaveLocal();
                if (fullPass && !_settingsBaseline)
                {
                    _settingsBaseline = true;
                    SaveSettingsLocal();
                }
                SyncStatus = "Synced";
            }
            catch (Exception ex)
            {
                SyncStatus = "Sync error: " + ex.Message;
            }
            finally
            {
                _syncDepth = Math.Max(0, _syncDepth - 1);
            }
            if (arrivedSettings != null) SettingsSynced?.Invoke(arrivedSettings.Clone());
            LibraryChanged?.Invoke();
        }

        // Settings are never deleted remotely; a missing row just means nothing has synced yet.
        private SyncedSettingsSnapshot ApplySettingsChange(string itemId, string data, bool deleted, DateTime remoteTime)
        {
            if (deleted || itemId != SettingsId || string.IsNullOrEmpty(data)) return null;
            if (_settingsModified > remoteTime.AddSeconds(1)) return null;
            try
            {
                var remote = JsonSerializer.Deserialize<SyncedSettingsSnapshot>(data, JsonOpts);
                if (remote == null) return null;
                _settings = Normalize(remote);
                _settingsModified = remoteTime;
                SaveSettingsLocal();
                return _settings;
            }
            catch { return null; }
        }

        private void ApplyChange(string type, string itemId, string data, bool deleted, DateTime remoteTime)
        {
            if (string.IsNullOrEmpty(type) || string.IsNullOrEmpty(itemId)) return;

            if (type == "WatchlistItem")
            {
                var existing = Watchlist.FirstOrDefault(w => string.Equals(w.Id, itemId, StringComparison.OrdinalIgnoreCase));
                if (existing != null && existing.LastModified > remoteTime.AddSeconds(1)) return;
                if (deleted)
                {
                    Watchlist.RemoveAll(w => string.Equals(w.Id, itemId, StringComparison.OrdinalIgnoreCase));
                    return;
                }
                if (string.IsNullOrEmpty(data)) return;
                try
                {
                    var item = JsonSerializer.Deserialize<WatchlistItem>(data, JsonOpts);
                    if (item == null || string.IsNullOrEmpty(item.Url)) return;
                    if (string.IsNullOrEmpty(item.Id)) item.Id = itemId;
                    Watchlist.RemoveAll(w => string.Equals(w.Id, item.Id, StringComparison.OrdinalIgnoreCase));
                    Watchlist.Add(item);
                }
                catch { }
            }
            else if (type == "HistoryItem")
            {
                var existing = History.FirstOrDefault(h => h.Id == itemId);
                if (existing != null && existing.UpdatedAt > remoteTime.AddSeconds(1)) return;
                if (existing != null && _historyPushes.TryGetValue(itemId, out var pending) &&
                    pending.Item == existing && pending.AccountId == _backend.CurrentUser?.Id &&
                    existing.UpdatedAt >= remoteTime.AddMilliseconds(1)) return;
                if (deleted)
                {
                    History.RemoveAll(h => h.Id == itemId);
                    _pausedReports.Remove(itemId);
                    _historyPushes.Remove(itemId);
                    return;
                }
                if (string.IsNullOrEmpty(data)) return;
                try
                {
                    var item = JsonSerializer.Deserialize<HistoryItem>(data, JsonOpts);
                    if (item == null || string.IsNullOrEmpty(item.Url)) return;
                    if (string.IsNullOrEmpty(item.Id)) item.Id = itemId;
                    History.RemoveAll(h => h.Id == item.Id);
                    History.Add(item);
                    _historyPushes.Remove(item.Id);
                }
                catch { }
            }
        }

        private async Task<bool> PushItemAsync(string type, string itemId, object item, bool deleted, DateTime modified)
        {
            if (!_backend.IsSignedIn) return false;
            try
            {
                var payload = deleted ? string.Empty : JsonSerializer.Serialize(item, JsonOpts);
                var modifiedMs = new DateTimeOffset(modified.ToUniversalTime()).ToUnixTimeMilliseconds();
                await _backend.RpcAsync("sync:push", new
                {
                    items = new[]
                    {
                        new { type, itemId, data = payload, deleted, modified = modifiedMs }
                    }
                });
                return true;
            }
            catch { return false; }
        }
    }
}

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

    internal sealed class LibraryStore
    {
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
        private double _cursor;

        public List<WatchlistItem> Watchlist { get; } = new List<WatchlistItem>();
        public List<HistoryItem> History { get; } = new List<HistoryItem>();
        public string SyncStatus { get; private set; } = "Signed out";

        public event Action LibraryChanged;

        public LibraryStore(BackendClient backend)
        {
            _backend = backend;
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Streamy");
            Directory.CreateDirectory(dir);
            _watchlistPath = Path.Combine(dir, "watchlist.json");
            _historyPath = Path.Combine(dir, "history.json");
            _cursorPath = Path.Combine(dir, "sync-cursor.txt");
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
        }

        private void SaveLocal()
        {
            try { File.WriteAllText(_watchlistPath, JsonSerializer.Serialize(Watchlist, JsonOpts)); } catch { }
            try { File.WriteAllText(_historyPath, JsonSerializer.Serialize(History, JsonOpts)); } catch { }
            try { File.WriteAllText(_cursorPath, _cursor.ToString(System.Globalization.CultureInfo.InvariantCulture)); } catch { }
        }

        public bool IsInWatchlist(string url)
        {
            if (string.IsNullOrEmpty(url)) return false;
            return Watchlist.Any(w => string.Equals(w.Url, url, StringComparison.OrdinalIgnoreCase));
        }

        public WatchlistItem AddToWatchlist(string title, string serviceId, string url, string artwork = null)
        {
            var existing = Watchlist.FirstOrDefault(w => string.Equals(w.Url, url, StringComparison.OrdinalIgnoreCase));
            if (existing != null) return existing;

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

        public void RecordHistory(string serviceId, string url, string title, double position, double duration, bool playing, string artwork = null)
        {
            if (string.IsNullOrEmpty(serviceId) || string.IsNullOrEmpty(url) || duration <= 30 || duration > 24 * 3600 || position <= 2)
                return;

            var id = serviceId + ":" + url;
            var existing = History.FirstOrDefault(h => h.Id == id);
            if (!playing && existing == null) return;

            var now = DateTime.UtcNow;
            if (existing != null && playing && (now - existing.UpdatedAt).TotalSeconds < 10) return;

            var completed = duration > 0 && position / duration >= 0.92;
            var item = new HistoryItem
            {
                Id = id,
                Service = serviceId,
                Url = url,
                Title = !string.IsNullOrWhiteSpace(title) ? title.Trim() : (existing?.Title ?? serviceId),
                Artwork = artwork ?? existing?.Artwork,
                Position = position,
                Duration = duration,
                UpdatedAt = now,
                Completed = completed,
            };
            History.RemoveAll(h => h.Id == id);
            History.Insert(0, item);
            if (History.Count > 100) History.RemoveRange(100, History.Count - 100);
            SaveLocal();
            LibraryChanged?.Invoke();
            _ = PushItemAsync("HistoryItem", item.Id, item, false, now);
        }

        public void RemoveHistory(string id)
        {
            if (History.RemoveAll(h => h.Id == id) == 0) return;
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

            if (resetCursor) _cursor = 0;
            SyncStatus = "Syncing…";
            LibraryChanged?.Invoke();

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
                        ApplyChange(type, itemId, data, deleted, remoteTime);
                    }
                    if (count < 200) break;
                }

                Watchlist.Sort((a, b) => b.DateAdded.CompareTo(a.DateAdded));
                History.Sort((a, b) => b.UpdatedAt.CompareTo(a.UpdatedAt));
                SaveLocal();
                SyncStatus = "Synced";
            }
            catch (Exception ex)
            {
                SyncStatus = "Sync error: " + ex.Message;
            }
            LibraryChanged?.Invoke();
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
                if (deleted)
                {
                    History.RemoveAll(h => h.Id == itemId);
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
                }
                catch { }
            }
        }

        private async Task PushItemAsync(string type, string itemId, object item, bool deleted, DateTime modified)
        {
            if (!_backend.IsSignedIn) return;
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
            }
            catch { }
        }
    }
}

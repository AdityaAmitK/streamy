using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Threading.Tasks;

namespace Streamy
{
    public sealed class SharedWatchlistSummary
    {
        public string Id { get; set; } = string.Empty;
        public string Code { get; set; } = string.Empty;
        public string Name { get; set; } = "Shared Watchlist";
        public string Role { get; set; } = "editor";
        public bool IsOwner { get; set; }
        public int ToWatchCount { get; set; }
        public int WatchedCount { get; set; }
        public int MemberCount { get; set; }
        public int LiveMemberCount { get; set; }
        public string ActivePartyCode { get; set; }
        public bool IsPlaying { get; set; }
        public bool IsLive => LiveMemberCount > 0 && !string.IsNullOrEmpty(ActivePartyCode);
    }

    public sealed class SharedWatchlistItemInfo
    {
        public string Id { get; set; } = string.Empty;
        public string WatchlistId { get; set; } = string.Empty;
        public double Position { get; set; }
        public string Status { get; set; } = "to_watch";
        public string Title { get; set; } = string.Empty;
        public string MediaUrl { get; set; } = string.Empty;
        public string Service { get; set; }
        public string PosterUrl { get; set; }
        public string AddedByName { get; set; } = string.Empty;
        public long AddedAt { get; set; }
        public long? WatchedAt { get; set; }
        public bool IsWatched => Status == "watched";
    }

    public sealed class SharedWatchlistController
    {
        private static readonly HttpClient OEmbedHttp = new HttpClient { Timeout = TimeSpan.FromSeconds(4) };
        private readonly BackendClient _backend;
        public List<SharedWatchlistSummary> Watchlists { get; } = new List<SharedWatchlistSummary>();
        public string SelectedWatchlistId { get; private set; }
        public Dictionary<string, List<SharedWatchlistItemInfo>> ItemsByList { get; } = new Dictionary<string, List<SharedWatchlistItemInfo>>();
        public string LastError { get; private set; }
        public event Action Changed;

        internal SharedWatchlistController(BackendClient backend)
        {
            _backend = backend;
        }

        public SharedWatchlistSummary SelectedWatchlist =>
            string.IsNullOrEmpty(SelectedWatchlistId)
                ? null
                : Watchlists.FirstOrDefault(w => w.Id == SelectedWatchlistId);

        public List<SharedWatchlistItemInfo> GetItems(string watchlistId, string filter)
        {
            if (string.IsNullOrEmpty(watchlistId) || !ItemsByList.TryGetValue(watchlistId, out var list))
                return new List<SharedWatchlistItemInfo>();
            if (filter == "unwatched")
                return list.Where(i => !i.IsWatched).OrderBy(i => i.Position).ToList();
            if (filter == "watched")
                return list.Where(i => i.IsWatched).OrderByDescending(i => i.WatchedAt ?? i.AddedAt).ToList();
            return list.OrderBy(i => i.IsWatched ? 1 : 0).ThenBy(i => i.Position).ToList();
        }

        public string InviteUrl(string code) => "https://streamy.adityakinjawadekar.com/list/" + (code ?? string.Empty).Trim().ToUpperInvariant();

        public async Task RefreshListsAsync()
        {
            if (!_backend.IsSignedIn)
            {
                Watchlists.Clear();
                ItemsByList.Clear();
                SelectedWatchlistId = null;
                Changed?.Invoke();
                return;
            }
            try
            {
                var res = await _backend.RpcAsync("watchlist:list", new { });
                Watchlists.Clear();
                if (res.ValueKind == JsonValueKind.Array)
                {
                    foreach (var el in res.EnumerateArray())
                    {
                        Watchlists.Add(new SharedWatchlistSummary
                        {
                            Id = GetString(el, "id"),
                            Code = GetString(el, "code"),
                            Name = GetString(el, "name", "Shared Watchlist"),
                            Role = GetString(el, "role", "editor"),
                            IsOwner = el.TryGetProperty("isOwner", out var io) && io.ValueKind == JsonValueKind.True,
                            ToWatchCount = GetInt(el, "toWatchCount"),
                            WatchedCount = GetInt(el, "watchedCount"),
                            MemberCount = GetInt(el, "memberCount"),
                            LiveMemberCount = GetInt(el, "liveMemberCount"),
                            ActivePartyCode = el.TryGetProperty("activePartyCode", out var apc) && apc.ValueKind == JsonValueKind.String ? apc.GetString() : null,
                            IsPlaying = el.TryGetProperty("isPlaying", out var ip) && ip.ValueKind == JsonValueKind.True,
                        });
                    }
                }
                if (!string.IsNullOrEmpty(SelectedWatchlistId) && !Watchlists.Any(w => w.Id == SelectedWatchlistId))
                    SelectedWatchlistId = null;
                LastError = null;
                Changed?.Invoke();
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
            }
        }

        public async Task SelectWatchlistAsync(string watchlistId)
        {
            SelectedWatchlistId = watchlistId;
            Changed?.Invoke();
            if (!string.IsNullOrEmpty(watchlistId))
                await RefreshItemsAsync(watchlistId);
        }

        public async Task RefreshItemsAsync(string watchlistId)
        {
            if (!_backend.IsSignedIn || string.IsNullOrEmpty(watchlistId)) return;
            try
            {
                var res = await _backend.RpcAsync("watchlist:changes", new { watchlistId, limit = 200 });
                var items = new List<SharedWatchlistItemInfo>();
                if (res.ValueKind == JsonValueKind.Object && res.TryGetProperty("items", out var arr) && arr.ValueKind == JsonValueKind.Array)
                {
                    foreach (var el in arr.EnumerateArray())
                    {
                        if (el.TryGetProperty("deleted", out var d) && d.ValueKind == JsonValueKind.True) continue;
                        items.Add(ParseItem(el));
                    }
                }
                ItemsByList[watchlistId] = items;
                LastError = null;
                Changed?.Invoke();
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Changed?.Invoke();
            }
        }

        public async Task<string> CreateAsync(string name)
        {
            if (!_backend.IsSignedIn || string.IsNullOrWhiteSpace(name)) return null;
            try
            {
                var res = await _backend.RpcAsync("watchlist:create", new { name = name.Trim() });
                var id = GetString(res, "id");
                await RefreshListsAsync();
                if (!string.IsNullOrEmpty(id)) await SelectWatchlistAsync(id);
                return id;
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Changed?.Invoke();
                return null;
            }
        }

        public async Task<string> JoinByCodeAsync(string rawCode)
        {
            if (!_backend.IsSignedIn || string.IsNullOrWhiteSpace(rawCode)) return null;
            var code = ExtractCode(rawCode);
            if (code.Length != 6) { LastError = "Enter a valid 6-character invite code or link."; Changed?.Invoke(); return null; }
            try
            {
                var res = await _backend.RpcAsync("watchlist:joinByCode", new { code });
                var id = GetString(res, "id");
                await RefreshListsAsync();
                if (!string.IsNullOrEmpty(id)) await SelectWatchlistAsync(id);
                return id;
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Changed?.Invoke();
                return null;
            }
        }

        public async Task<bool> AddItemAsync(string watchlistId, string title, string mediaUrl, string service = null, string posterUrl = null)
        {
            if (!_backend.IsSignedIn || string.IsNullOrEmpty(watchlistId)) return false;
            var resolvedTitle = (title ?? string.Empty).Trim();
            var resolvedPoster = SanitizePosterUrl(posterUrl, mediaUrl);
            bool suspiciousTitle = IsSuspiciousTitle(resolvedTitle);
            if (suspiciousTitle || string.IsNullOrWhiteSpace(resolvedPoster))
            {
                var meta = await FetchYouTubeOEmbedAsync(mediaUrl);
                if (meta != null)
                {
                    if (suspiciousTitle && !string.IsNullOrWhiteSpace(meta.Value.Title))
                        resolvedTitle = meta.Value.Title;
                    if (string.IsNullOrWhiteSpace(resolvedPoster))
                        resolvedPoster = meta.Value.ThumbnailUrl;
                }
            }
            if (string.IsNullOrWhiteSpace(resolvedPoster))
                resolvedPoster = YouTubeThumbnailUrl(mediaUrl);
            var args = new Dictionary<string, object>
            {
                ["watchlistId"] = watchlistId,
                ["title"] = string.IsNullOrWhiteSpace(resolvedTitle) ? mediaUrl : resolvedTitle,
                ["mediaUrl"] = mediaUrl.Trim(),
            };
            if (!string.IsNullOrWhiteSpace(service)) args["service"] = service;
            if (!string.IsNullOrWhiteSpace(resolvedPoster)) args["posterUrl"] = resolvedPoster;
            try
            {
                await _backend.RpcAsync("watchlist:addItem", args);
                await RefreshListsAsync();
                if (SelectedWatchlistId == watchlistId) await RefreshItemsAsync(watchlistId);
                return true;
            }
            catch (Exception ex)
            {
                LastError = ex.Message;
                Changed?.Invoke();
                return false;
            }
        }

        public async Task SetWatchedAsync(string watchlistId, string itemId, bool watched)
        {
            try
            {
                await _backend.RpcAsync("watchlist:updateItem", new { watchlistId, itemId, status = watched ? "watched" : "to_watch" });
                await RefreshListsAsync();
                await RefreshItemsAsync(watchlistId);
            }
            catch (Exception ex) { LastError = ex.Message; Changed?.Invoke(); }
        }

        public async Task MoveToTopAsync(string watchlistId, string itemId)
        {
            try
            {
                await _backend.RpcAsync("watchlist:moveItem", new { watchlistId, itemId });
                await RefreshItemsAsync(watchlistId);
            }
            catch (Exception ex) { LastError = ex.Message; Changed?.Invoke(); }
        }

        public async Task RemoveItemAsync(string watchlistId, string itemId)
        {
            try
            {
                await _backend.RpcAsync("watchlist:removeItem", new { watchlistId, itemId });
                await RefreshListsAsync();
                await RefreshItemsAsync(watchlistId);
            }
            catch (Exception ex) { LastError = ex.Message; Changed?.Invoke(); }
        }

        public async Task LeaveOrDeleteAsync(SharedWatchlistSummary list)
        {
            if (list == null) return;
            try
            {
                await _backend.RpcAsync(list.IsOwner ? "watchlist:delete" : "watchlist:leave", new { watchlistId = list.Id });
                SelectedWatchlistId = null;
                await RefreshListsAsync();
            }
            catch (Exception ex) { LastError = ex.Message; Changed?.Invoke(); }
        }

        private static SharedWatchlistItemInfo ParseItem(JsonElement el)
        {
            return new SharedWatchlistItemInfo
            {
                Id = GetString(el, "id"),
                WatchlistId = GetString(el, "watchlistId"),
                Position = el.TryGetProperty("position", out var p) && p.TryGetDouble(out var pd) ? pd : 0,
                Status = GetString(el, "status", "to_watch"),
                Title = GetString(el, "title"),
                MediaUrl = GetString(el, "mediaUrl"),
                Service = el.TryGetProperty("service", out var sv) && sv.ValueKind == JsonValueKind.String ? sv.GetString() : null,
                PosterUrl = el.TryGetProperty("posterUrl", out var pu) && pu.ValueKind == JsonValueKind.String ? pu.GetString() : null,
                AddedByName = GetString(el, "addedByName"),
                AddedAt = el.TryGetProperty("addedAt", out var aa) && aa.TryGetInt64(out var aal) ? aal : 0,
                WatchedAt = el.TryGetProperty("watchedAt", out var wa) && wa.TryGetInt64(out var wal) ? wal : (long?)null,
            };
        }

        public static bool IsSuspiciousTitle(string title)
        {
            if (string.IsNullOrWhiteSpace(title)) return true;
            var t = title.Trim();
            if (t.Equals("YouTube", StringComparison.OrdinalIgnoreCase) || t.Equals("Video", StringComparison.OrdinalIgnoreCase)) return true;
            if (t.Contains("\n") || t.Contains("\r")) return true;
            if (t.IndexOf("[music]", StringComparison.OrdinalIgnoreCase) >= 0) return true;
            if (System.Text.RegularExpressions.Regex.IsMatch(t, @"^\d{1,2}:\d{2}(:\d{2})?$")) return true;
            return false;
        }

        public static string ExtractYouTubeId(string rawUrl)
        {
            try
            {
                if (!Uri.TryCreate((rawUrl ?? string.Empty).Trim(), UriKind.Absolute, out var u)) return null;
                var host = u.Host.ToLowerInvariant();
                var segments = u.AbsolutePath.Trim('/').Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
                if (host == "youtu.be" && segments.Length > 0) return segments[0];
                if (host == "youtube.com" || host.EndsWith(".youtube.com"))
                {
                    if (segments.Length >= 2 && (segments[0] == "shorts" || segments[0] == "live" || segments[0] == "embed"))
                        return segments[1];
                    var query = u.Query.TrimStart('?').Split('&');
                    foreach (var pair in query)
                    {
                        var kv = pair.Split(new[] { '=' }, 2);
                        if (kv.Length == 2 && kv[0] == "v" && !string.IsNullOrWhiteSpace(kv[1]))
                            return Uri.UnescapeDataString(kv[1]);
                    }
                }
            }
            catch { }
            return null;
        }

        public static string YouTubeThumbnailUrl(string mediaUrl)
        {
            var id = ExtractYouTubeId(mediaUrl);
            return string.IsNullOrWhiteSpace(id) ? null : "https://i.ytimg.com/vi/" + id + "/hqdefault.jpg";
        }

        public static string SanitizePosterUrl(string posterUrl, string mediaUrl)
        {
            var p = (posterUrl ?? string.Empty).Trim();
            if (!string.IsNullOrWhiteSpace(p) && (p.StartsWith("http://", StringComparison.OrdinalIgnoreCase) || p.StartsWith("https://", StringComparison.OrdinalIgnoreCase)))
                return p;
            return YouTubeThumbnailUrl(mediaUrl);
        }

        public static async Task<(string Title, string ThumbnailUrl)?> FetchYouTubeOEmbedAsync(string rawUrl)
        {
            try
            {
                var ytId = ExtractYouTubeId(rawUrl);
                if (string.IsNullOrWhiteSpace(ytId)) return null;
                var canonical = "https://www.youtube.com/watch?v=" + ytId;
                var endpoint = "https://www.youtube.com/oembed?format=json&url=" + Uri.EscapeDataString(canonical);
                var json = await OEmbedHttp.GetStringAsync(endpoint);
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                var t = GetString(root, "title");
                var thumb = GetString(root, "thumbnail_url");
                if (string.IsNullOrWhiteSpace(thumb)) thumb = "https://i.ytimg.com/vi/" + ytId + "/hqdefault.jpg";
                if (string.IsNullOrWhiteSpace(t)) return null;
                return (t, thumb);
            }
            catch { return null; }
        }

        private static string ExtractCode(string raw)
        {
            var trimmed = (raw ?? string.Empty).Trim();
            if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
            {
                var last = uri.AbsolutePath.Trim('/').Split('/').LastOrDefault();
                if (!string.IsNullOrEmpty(last) && last.Length == 6) return last.ToUpperInvariant();
            }
            return trimmed.ToUpperInvariant();
        }

        private static string GetString(JsonElement el, string prop, string fallback = "")
            => el.ValueKind == JsonValueKind.Object && el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? (v.GetString() ?? fallback) : fallback;

        private static int GetInt(JsonElement el, string prop)
            => el.ValueKind == JsonValueKind.Object && el.TryGetProperty(prop, out var v) && v.TryGetInt32(out var n) ? n : 0;
    }
}

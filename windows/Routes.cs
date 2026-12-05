using System;
using System.Text.RegularExpressions;

namespace Streamy
{
    internal sealed class SourceDefinition
    {
        public string Id { get; }
        public string Name { get; }
        public string HomeUrl { get; }
        public string IconFile { get; }
        public string[] Domains { get; }

        public SourceDefinition(string id, string name, string homeUrl, string iconFile, params string[] domains)
        {
            Id = id;
            Name = name;
            HomeUrl = homeUrl;
            IconFile = iconFile;
            Domains = domains;
        }
    }

    internal static class Routes
    {
        public const string StreamyOrigin = "https://streamy.adityakinjawadekar.com";
        public const string ApiBaseUrl = "https://streamy-api.adityakinjawadekar.com";
        public static readonly Regex PartyCodeRegex = new Regex("^[a-z0-9]{1,32}$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex DigitsOnly = new Regex("^\\d+$", RegexOptions.Compiled);
        private static readonly Regex HotstarIdRegex = new Regex("^\\d{7,}$", RegexOptions.Compiled);
        private static readonly Regex HotstarWatchPath = new Regex("/watch/?$", RegexOptions.IgnoreCase | RegexOptions.Compiled);

        public static readonly SourceDefinition[] BuiltInSources = new[]
        {
            new SourceDefinition("netflix", "Netflix", "https://www.netflix.com/browse", "netflix.png", "netflix.com"),
            new SourceDefinition("primevideo", "Prime Video", "https://www.primevideo.com", "primevideo.png", "primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"),
            new SourceDefinition("jiohotstar", "JioHotstar", "https://www.hotstar.com/in", "jiohotstar.png", "hotstar.com", "jiohotstar.com"),
            new SourceDefinition("sonyliv", "SonyLIV", "https://www.sonyliv.com", "sonyliv.png", "sonyliv.com"),
            new SourceDefinition("zee5", "ZEE5", "https://www.zee5.com", "zee5.png", "zee5.com"),
            new SourceDefinition("fancode", "FanCode", "https://www.fancode.com", "fancode.png", "fancode.com"),
            new SourceDefinition("youtube", "YouTube", "https://www.youtube.com", "youtube.png", "youtube.com", "youtu.be", "accounts.google.com"),
        };

        public static Uri TryParseUri(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            return Uri.TryCreate(raw, UriKind.Absolute, out var uri) ? uri : null;
        }

        public static string OriginOf(Uri uri)
        {
            if (uri == null) return string.Empty;
            var port = uri.IsDefaultPort ? string.Empty : ":" + uri.Port;
            return uri.Scheme.ToLowerInvariant() + "://" + uri.Host.ToLowerInvariant() + port;
        }

        public static bool IsStreamyUrl(string raw)
        {
            var uri = TryParseUri(raw);
            return uri != null && string.Equals(OriginOf(uri), StreamyOrigin, StringComparison.OrdinalIgnoreCase);
        }

        public static bool IsAuthUrl(string raw)
        {
            var uri = TryParseUri(raw);
            if (uri == null) return false;
            var origin = OriginOf(uri);
            return string.Equals(origin, "https://streamy-f7b8b.firebaseapp.com", StringComparison.OrdinalIgnoreCase)
                || string.Equals(origin, "https://accounts.google.com", StringComparison.OrdinalIgnoreCase);
        }

        public static bool OwnsHost(string[] domains, string host)
        {
            if (string.IsNullOrEmpty(host)) return false;
            var lower = host.ToLowerInvariant();
            for (int i = 0; i < domains.Length; i++)
            {
                var d = domains[i];
                if (lower == d || lower.EndsWith("." + d, StringComparison.Ordinal))
                {
                    return true;
                }
            }
            return false;
        }

        public static SourceDefinition FindSource(string rawUrl)
        {
            var uri = TryParseUri(rawUrl);
            if (uri == null) return null;
            for (int i = 0; i < BuiltInSources.Length; i++)
            {
                if (OwnsHost(BuiltInSources[i].Domains, uri.Host)) return BuiltInSources[i];
            }
            return null;
        }

        public static SourceDefinition FindSourceById(string id)
        {
            if (string.IsNullOrEmpty(id)) return null;
            for (int i = 0; i < BuiltInSources.Length; i++)
            {
                if (string.Equals(BuiltInSources[i].Id, id, StringComparison.OrdinalIgnoreCase)) return BuiltInSources[i];
            }
            return null;
        }

        public static Uri StreamingUrl(string raw)
        {
            var uri = TryParseUri(raw);
            if (uri == null || !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return null;
            if (!string.IsNullOrEmpty(uri.UserInfo) || !uri.IsDefaultPort) return null;
            if (IsAuthUrl(raw)) return null;
            return FindSource(raw) != null ? uri : null;
        }

        public static string CleanTitle(string raw, SourceDefinition source)
        {
            var title = (raw ?? string.Empty).Trim();
            string[] suffixes = { " - YouTube", " | Netflix", " - Netflix", " | Prime Video", " - Prime Video", " | SonyLIV", " - SonyLIV", " | ZEE5", " - ZEE5", " | JioHotstar", " - JioHotstar", " | FanCode", " - FanCode" };
            for (int i = 0; i < suffixes.Length; i++)
            {
                if (title.EndsWith(suffixes[i], StringComparison.OrdinalIgnoreCase))
                {
                    title = title.Substring(0, title.Length - suffixes[i].Length).Trim();
                    break;
                }
            }
            if (source != null && title.EndsWith(" - " + source.Name, StringComparison.OrdinalIgnoreCase))
            {
                title = title.Substring(0, title.Length - source.Name.Length - 3).Trim();
            }
            return string.IsNullOrEmpty(title) ? (source?.Name ?? "Untitled") : title;
        }

        public static string MediaKey(string raw)
        {
            var uri = StreamingUrl(raw);
            if (uri == null) return null;
            var source = FindSource(raw);
            if (source == null) return null;

            var parts = uri.AbsolutePath.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            string id = null;

            if (source.Id == "youtube")
            {
                var host = uri.Host.ToLowerInvariant();
                if (host == "youtu.be" || host.EndsWith(".youtu.be", StringComparison.Ordinal))
                    id = parts.Length > 0 ? parts[0] : null;
                else if (parts.Length > 0 && parts[0] == "watch")
                    id = GetQueryParam(uri.Query, "v");
                else if (parts.Length > 1 && (parts[0] == "shorts" || parts[0] == "live" || parts[0] == "embed"))
                    id = parts[1];
            }
            else if (source.Id == "netflix")
            {
                int route = Array.FindIndex(parts, p => p == "watch" || p == "title");
                if (route >= 0 && route + 1 < parts.Length && DigitsOnly.IsMatch(parts[route + 1]))
                    id = parts[route] + "/" + parts[route + 1];
            }
            else if (source.Id == "primevideo")
            {
                var gti = GetQueryParam(uri.Query, "gti");
                if (!string.IsNullOrEmpty(gti))
                {
                    id = gti.ToLowerInvariant();
                }
                else
                {
                    int route = Array.FindIndex(parts, p => p == "detail" || p == "dp" || p == "watch");
                    if (route >= 0)
                    {
                        int tracking = -1;
                        for (int i = route + 1; i < parts.Length; i++)
                        {
                            if (parts[i].StartsWith("ref=", StringComparison.Ordinal)) { tracking = i; break; }
                        }
                        int end = tracking >= 0 ? tracking : parts.Length;
                        string candidate = end > route + 1 ? parts[end - 1] : (route > 0 ? parts[route - 1] : null);
                        id = candidate != null ? candidate.ToLowerInvariant() : null;
                    }
                }
            }
            else if (source.Id == "jiohotstar")
            {
                for (int i = parts.Length - 1; i >= 0; i--)
                {
                    if (HotstarIdRegex.IsMatch(parts[i])) { id = parts[i]; break; }
                }
            }
            else if (source.Id == "sonyliv" && parts.Length > 0)
            {
                var last = parts[parts.Length - 1];
                if (last.Length >= 6 && DigitsOnly.IsMatch(last))
                {
                    id = last;
                }
                else
                {
                    var dash = last.LastIndexOf('-');
                    if (dash >= 0 && dash + 1 < last.Length)
                    {
                        var suffix = last.Substring(dash + 1);
                        if (suffix.Length >= 6 && DigitsOnly.IsMatch(suffix)) id = suffix;
                    }
                }
            }
            else if (source.Id == "zee5" && parts.Length > 0)
            {
                var last = parts[parts.Length - 1];
                var lowerPath = uri.AbsolutePath.ToLowerInvariant();
                if (lowerPath.Contains("/details/") || lowerPath.Contains("/watch/") ||
                    lowerPath.Contains("/episodes/") || lowerPath.Contains("/movies/") ||
                    last.StartsWith("0-1-", StringComparison.OrdinalIgnoreCase) ||
                    last.StartsWith("0-0-", StringComparison.OrdinalIgnoreCase) ||
                    last.StartsWith("0-6-", StringComparison.OrdinalIgnoreCase))
                {
                    id = last.ToLowerInvariant();
                }
            }
            else if (source.Id == "fancode" && parts.Length >= 2)
            {
                var first = parts[0].ToLowerInvariant();
                if (first == "match" || first == "video" || first == "live" || first == "highlights" || first == "watch")
                {
                    id = string.Join("/", parts).ToLowerInvariant();
                }
            }

            if (!string.IsNullOrEmpty(id)) return source.Id + ":" + id;
            return OriginOf(uri) + uri.AbsolutePath.TrimEnd('/');
        }

        /// Returns a canonical episode/video key only when `raw` is a playable watch/episode route on a built-in platform.
        public static string WatchEpisodeKey(string raw)
        {
            var source = FindSource(raw);
            if (source == null) return null;
            var key = MediaKey(raw);
            if (string.IsNullOrEmpty(key) || !key.StartsWith(source.Id + ":", StringComparison.Ordinal)) return null;
            if (source.Id == "netflix" && !key.StartsWith("netflix:watch/", StringComparison.Ordinal)) return null;
            if (source.Id == "jiohotstar")
            {
                var uri = TryParseUri(raw);
                if (uri == null) return null;
                var lower = uri.AbsolutePath.ToLowerInvariant();
                if (!HotstarWatchPath.IsMatch(lower) && !lower.Contains("/shows/") && !lower.Contains("/movies/")) return null;
            }
            return key;
        }

        public static string WatchKind(string url, string media)
        {
            if (media != null && media.StartsWith("netflix:watch/", StringComparison.Ordinal)) return "netflix";
            if (media != null && media.StartsWith("jiohotstar:", StringComparison.Ordinal))
            {
                var uri = TryParseUri(url);
                if (uri != null && HotstarWatchPath.IsMatch(uri.AbsolutePath)) return "jiohotstar";
            }
            return null;
        }

        public static string GetQueryParam(string query, string key)
        {
            if (string.IsNullOrEmpty(query)) return null;
            var trimmed = query.TrimStart('?');
            var pairs = trimmed.Split('&');
            for (int i = 0; i < pairs.Length; i++)
            {
                var idx = pairs[i].IndexOf('=');
                if (idx <= 0) continue;
                var k = Uri.UnescapeDataString(pairs[i].Substring(0, idx));
                if (k == key)
                {
                    var val = Uri.UnescapeDataString(pairs[i].Substring(idx + 1));
                    return string.IsNullOrEmpty(val) ? null : val;
                }
            }
            return null;
        }
    }
}

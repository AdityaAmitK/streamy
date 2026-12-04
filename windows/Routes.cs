using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;

namespace Streamy
{
    internal sealed class SourceDefinition
    {
        public string Id { get; }
        public string[] Domains { get; }

        public SourceDefinition(string id, params string[] domains)
        {
            Id = id;
            Domains = domains;
        }
    }

    internal static class Routes
    {
        public const string StreamyOrigin = "https://streamy.adityakinjawadekar.com";
        public static readonly Regex PartyCodeRegex = new Regex("^[a-z0-9]{1,32}$", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex DigitsOnly = new Regex("^\\d+$", RegexOptions.Compiled);
        private static readonly Regex HotstarIdRegex = new Regex("^\\d{7,}$", RegexOptions.Compiled);
        private static readonly Regex HotstarWatchPath = new Regex("/watch/?$", RegexOptions.IgnoreCase | RegexOptions.Compiled);

        public static readonly SourceDefinition[] BuiltInSources = new[]
        {
            new SourceDefinition("netflix", "netflix.com"),
            new SourceDefinition("youtube", "youtube.com", "youtu.be", "accounts.google.com"),
            new SourceDefinition("sonyliv", "sonyliv.com"),
            new SourceDefinition("primevideo", "primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"),
            new SourceDefinition("zee5", "zee5.com"),
            new SourceDefinition("jiohotstar", "hotstar.com", "jiohotstar.com"),
            new SourceDefinition("fancode", "fancode.com"),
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

        public static Uri StreamingUrl(string raw)
        {
            var uri = TryParseUri(raw);
            if (uri == null || !string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return null;
            if (!string.IsNullOrEmpty(uri.UserInfo) || !uri.IsDefaultPort) return null;
            if (IsAuthUrl(raw)) return null;
            for (int i = 0; i < BuiltInSources.Length; i++)
            {
                if (OwnsHost(BuiltInSources[i].Domains, uri.Host)) return uri;
            }
            return null;
        }

        public static Uri DeepLink(string raw)
        {
            var uri = TryParseUri(raw);
            if (uri == null || !string.Equals(uri.Scheme, "streamy", StringComparison.OrdinalIgnoreCase)) return null;
            if (!string.IsNullOrEmpty(uri.UserInfo) || !uri.IsDefaultPort) return null;
            var host = uri.Host.ToLowerInvariant();
            var path = uri.AbsolutePath;
            if (host == "party" && path.Length > 1)
            {
                var code = path.Substring(1);
                if (PartyCodeRegex.IsMatch(code))
                {
                    return new Uri(StreamyOrigin + "/party/" + code);
                }
            }
            if (host == "auth" && path == "/callback")
            {
                return new Uri(StreamyOrigin + "/auth/callback");
            }
            return null;
        }

        public static string MediaKey(string raw)
        {
            var uri = StreamingUrl(raw);
            if (uri == null) return null;

            string sourceId = null;
            for (int i = 0; i < BuiltInSources.Length; i++)
            {
                if (OwnsHost(BuiltInSources[i].Domains, uri.Host))
                {
                    sourceId = BuiltInSources[i].Id;
                    break;
                }
            }
            if (sourceId == null) return null;

            var parts = uri.AbsolutePath.Split(new[] { '/' }, StringSplitOptions.RemoveEmptyEntries);
            string id = null;

            if (sourceId == "youtube")
            {
                var host = uri.Host.ToLowerInvariant();
                if (host == "youtu.be" || host.EndsWith(".youtu.be", StringComparison.Ordinal))
                {
                    id = parts.Length > 0 ? parts[0] : null;
                }
                else if (parts.Length > 0 && parts[0] == "watch")
                {
                    id = GetQueryParam(uri.Query, "v");
                }
                else if (parts.Length > 1 && (parts[0] == "shorts" || parts[0] == "live" || parts[0] == "embed"))
                {
                    id = parts[1];
                }
            }
            else if (sourceId == "netflix")
            {
                int route = Array.FindIndex(parts, p => p == "watch" || p == "title");
                if (route >= 0 && route + 1 < parts.Length && DigitsOnly.IsMatch(parts[route + 1]))
                {
                    id = parts[route] + "/" + parts[route + 1];
                }
            }
            else if (sourceId == "primevideo")
            {
                int route = Array.FindIndex(parts, p => p == "detail" || p == "dp");
                if (route >= 0)
                {
                    int tracking = -1;
                    for (int i = route + 1; i < parts.Length; i++)
                    {
                        if (parts[i].StartsWith("ref=", StringComparison.Ordinal))
                        {
                            tracking = i;
                            break;
                        }
                    }
                    int end = tracking >= 0 ? tracking : parts.Length;
                    string candidate = end > route + 1 ? parts[end - 1] : (route > 0 ? parts[route - 1] : null);
                    id = candidate != null ? candidate.ToLowerInvariant() : null;
                }
            }
            else if (sourceId == "jiohotstar")
            {
                for (int i = parts.Length - 1; i >= 0; i--)
                {
                    if (HotstarIdRegex.IsMatch(parts[i]))
                    {
                        id = parts[i];
                        break;
                    }
                }
            }

            if (!string.IsNullOrEmpty(id)) return sourceId + ":" + id;
            return OriginOf(uri) + uri.AbsolutePath.TrimEnd('/');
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

        private static string GetQueryParam(string query, string key)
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

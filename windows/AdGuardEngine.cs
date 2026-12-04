using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Web.WebView2.Core;

namespace Streamy
{
    internal sealed class AdGuardPayload
    {
        public string Css { get; set; }
        public string Scriptlets { get; set; }
        public string ImaStub { get; set; }
        public string NetflixSeek { get; set; }
    }

    internal sealed class AdGuardEngine
    {
        private sealed class NetworkRule
        {
            public Regex Regex;
            public bool ThirdPartyOnly;
            public HashSet<string> ResourceTypes;
            public string[] IfDomains;
        }

        private sealed class CosmeticRule
        {
            public string[] IfDomains;
            public string Selector;
        }

        private static readonly string[] ImaStubHosts = { "sonyliv.com", "zee5.com", "fancode.com" };

        private readonly List<NetworkRule> _blockRules = new List<NetworkRule>();
        private readonly List<NetworkRule> _allowRules = new List<NetworkRule>();
        private readonly List<CosmeticRule> _cosmeticRules = new List<CosmeticRule>();

        public string Scriptlets { get; }
        public string ImaStub { get; }
        public string NetflixSeek { get; }

        public AdGuardEngine()
        {
            var baseDir = AppDomain.CurrentDomain.BaseDirectory;
            Scriptlets = ReadTextSafe(Path.Combine(baseDir, "vendor", "AdGuard", "adguard-scriptlets.js"));
            ImaStub = ReadTextSafe(Path.Combine(baseDir, "vendor", "SonyLIV", "google-ima3.js"));
            NetflixSeek = ReadTextSafe(Path.Combine(baseDir, "vendor", "netflix-seek.js"));

            var rawJson = ReadTextSafe(Path.Combine(baseDir, "vendor", "AdGuard", "adguard-rules.json"));
            if (!string.IsNullOrEmpty(rawJson))
            {
                ParseRules(rawJson);
            }
        }

        private void ParseRules(string rawJson)
        {
            try
            {
                using var doc = JsonDocument.Parse(rawJson);
                if (doc.RootElement.ValueKind != JsonValueKind.Array) return;

                foreach (var entry in doc.RootElement.EnumerateArray())
                {
                    if (!entry.TryGetProperty("trigger", out var trigger) || !entry.TryGetProperty("action", out var action))
                        continue;
                    if (!action.TryGetProperty("type", out var typeProp) || typeProp.ValueKind != JsonValueKind.String)
                        continue;

                    var actionType = typeProp.GetString();
                    var ifDomains = ParseDomains(trigger);

                    if (actionType == "css-display-none")
                    {
                        if (action.TryGetProperty("selector", out var selProp) && selProp.ValueKind == JsonValueKind.String)
                        {
                            _cosmeticRules.Add(new CosmeticRule
                            {
                                IfDomains = ifDomains,
                                Selector = selProp.GetString(),
                            });
                        }
                        continue;
                    }

                    if (actionType != "block" && actionType != "ignore-previous-rules") continue;
                    if (!trigger.TryGetProperty("url-filter", out var filterProp) || filterProp.ValueKind != JsonValueKind.String)
                        continue;

                    Regex regex;
                    try
                    {
                        regex = new Regex(filterProp.GetString(), RegexOptions.IgnoreCase | RegexOptions.Compiled);
                    }
                    catch
                    {
                        continue;
                    }

                    bool thirdPartyOnly = false;
                    if (trigger.TryGetProperty("load-type", out var loadType) && loadType.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var lt in loadType.EnumerateArray())
                        {
                            if (lt.ValueKind == JsonValueKind.String && lt.GetString() == "third-party")
                            {
                                thirdPartyOnly = true;
                                break;
                            }
                        }
                    }

                    HashSet<string> resourceTypes = null;
                    if (trigger.TryGetProperty("resource-type", out var resType) && resType.ValueKind == JsonValueKind.Array)
                    {
                        resourceTypes = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                        foreach (var rt in resType.EnumerateArray())
                        {
                            if (rt.ValueKind == JsonValueKind.String)
                                resourceTypes.Add(rt.GetString());
                        }
                    }

                    var rule = new NetworkRule
                    {
                        Regex = regex,
                        ThirdPartyOnly = thirdPartyOnly,
                        ResourceTypes = resourceTypes,
                        IfDomains = ifDomains,
                    };

                    if (actionType == "ignore-previous-rules") _allowRules.Add(rule);
                    else _blockRules.Add(rule);
                }
            }
            catch
            {
                // Ignore malformed rules file.
            }
        }

        public bool ShouldBlock(string url, string pageUrl, CoreWebView2WebResourceContext context)
        {
            if (context == CoreWebView2WebResourceContext.Document) return false;

            var reqHost = ExtractHost(url);
            var pageHost = ExtractHost(pageUrl);
            bool isThirdParty = reqHost != null && pageHost != null && !SameSite(reqHost, pageHost);
            string mappedType = MapResourceContext(context);

            for (int i = 0; i < _allowRules.Count; i++)
            {
                if (MatchesRule(_allowRules[i], url, pageHost, isThirdParty, mappedType)) return false;
            }
            for (int i = 0; i < _blockRules.Count; i++)
            {
                if (MatchesRule(_blockRules[i], url, pageHost, isThirdParty, mappedType)) return true;
            }
            return false;
        }

        public AdGuardPayload PayloadForHost(string hostname)
        {
            var host = (hostname ?? string.Empty).ToLowerInvariant();
            bool needsIma = MatchesAnyDomain(host, ImaStubHosts);
            bool isNetflix = host == "netflix.com" || host.EndsWith(".netflix.com", StringComparison.Ordinal);

            var selectors = new List<string>();
            for (int i = 0; i < _cosmeticRules.Count; i++)
            {
                var rule = _cosmeticRules[i];
                if (rule.IfDomains == null || MatchesAnyDomain(host, rule.IfDomains))
                {
                    selectors.Add(rule.Selector);
                }
            }

            return new AdGuardPayload
            {
                Css = selectors.Count > 0 ? string.Join(", ", selectors) + " { display: none !important; }" : string.Empty,
                Scriptlets = Scriptlets,
                ImaStub = needsIma ? ImaStub : null,
                NetflixSeek = isNetflix ? NetflixSeek : null,
            };
        }

        private static bool MatchesRule(NetworkRule rule, string url, string pageHost, bool isThirdParty, string mappedType)
        {
            if (rule.ThirdPartyOnly && !isThirdParty) return false;
            if (rule.ResourceTypes != null && (mappedType == null || !rule.ResourceTypes.Contains(mappedType))) return false;
            if (rule.IfDomains != null && (pageHost == null || !MatchesAnyDomain(pageHost, rule.IfDomains))) return false;
            return rule.Regex.IsMatch(url);
        }

        private static string[] ParseDomains(JsonElement trigger)
        {
            if (!trigger.TryGetProperty("if-domain", out var arr) || arr.ValueKind != JsonValueKind.Array)
                return null;
            var list = new List<string>();
            foreach (var item in arr.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                {
                    list.Add(item.GetString().TrimStart('*').ToLowerInvariant());
                }
            }
            return list.Count > 0 ? list.ToArray() : null;
        }

        private static bool MatchesAnyDomain(string host, string[] domains)
        {
            if (string.IsNullOrEmpty(host)) return false;
            for (int i = 0; i < domains.Length; i++)
            {
                var d = domains[i].TrimStart('.');
                if (host == d || host.EndsWith("." + d, StringComparison.Ordinal)) return true;
            }
            return false;
        }

        private static string ExtractHost(string raw)
        {
            var uri = Routes.TryParseUri(raw);
            return uri != null ? uri.Host.ToLowerInvariant() : null;
        }

        private static bool SameSite(string a, string b)
        {
            if (a == b) return true;
            return RegistrableDomain(a) == RegistrableDomain(b);
        }

        private static string RegistrableDomain(string host)
        {
            var parts = host.Split('.');
            if (parts.Length <= 2) return host;
            var last = parts[parts.Length - 1];
            var prev = parts[parts.Length - 2];
            if (last.Length == 2 && (prev == "co" || prev == "com" || prev == "org" || prev == "net" || prev == "gov" || prev == "edu") && parts.Length >= 3)
            {
                return parts[parts.Length - 3] + "." + prev + "." + last;
            }
            return prev + "." + last;
        }

        private static string MapResourceContext(CoreWebView2WebResourceContext context)
        {
            switch (context)
            {
                case CoreWebView2WebResourceContext.Script: return "script";
                case CoreWebView2WebResourceContext.Stylesheet: return "style-sheet";
                case CoreWebView2WebResourceContext.Image: return "image";
                case CoreWebView2WebResourceContext.Font: return "font";
                case CoreWebView2WebResourceContext.Media: return "media";
                case CoreWebView2WebResourceContext.XmlHttpRequest:
                case CoreWebView2WebResourceContext.Fetch:
                case CoreWebView2WebResourceContext.Ping:
                case CoreWebView2WebResourceContext.EventSource:
                case CoreWebView2WebResourceContext.Websocket:
                    return "raw";
                case CoreWebView2WebResourceContext.Document:
                    return "document";
                default:
                    return "raw";
            }
        }

        private static string ReadTextSafe(string path)
        {
            try
            {
                return File.Exists(path) ? File.ReadAllText(path) : null;
            }
            catch
            {
                return null;
            }
        }
    }
}

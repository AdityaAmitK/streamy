using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Microsoft.Web.WebView2.Core;

namespace Streamy
{
    internal sealed class AdGuardRedirect
    {
        public string ContentType { get; set; }
        public string Body { get; set; }
    }

    internal sealed class AdGuardEngine
    {
        private sealed class NetworkRule
        {
            public Regex Regex;
            public bool ThirdPartyOnly;
            public HashSet<string> ResourceTypes;
            public string[] IfDomains;
            public string[] UnlessDomains;
        }

        private sealed class CosmeticRule
        {
            public string[] IfDomains;
            public string Selector;
        }

        private sealed class CompiledRedirect
        {
            public Regex Regex;
            public string[] IfDomains;
            public string ContentType;
            public string Body;
        }

        private sealed class EngineSnapshot
        {
            public List<NetworkRule> BlockRules = new List<NetworkRule>();
            public List<NetworkRule> AllowRules = new List<NetworkRule>();
            public HashSet<string> ThirdPartyBlockDomains = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public HashSet<string> AnyPartyBlockDomains = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public string[] DynamicUnlessDomains;
            public List<CosmeticRule> CosmeticRules = new List<CosmeticRule>();
            public List<CompiledRedirect> Redirects = new List<CompiledRedirect>();
            public string Scriptlets;
            public string ImaStub;
            public string ETag;
        }

        // Matches simple domain-only rules produced by the backend bundle:
        // ^https?://([^:/]+\.)?example\.com[:/?#] (WebKit-safe) or legacy (/|$)
        private static readonly Regex SimpleDomainRuleRegex = new Regex(
            @"^\^https\?://\(\[\^:/\]\+\\\.\)\?([a-z0-9\\.-]+)\[:/\?#\]$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly HttpClient Http = new HttpClient(new HttpClientHandler
        {
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
        })
        {
            Timeout = TimeSpan.FromSeconds(15),
        };
        private static readonly string[] DefaultImaStubHosts = { "sonyliv.com", "zee5.com", "fancode.com" };

        private const string DefaultGptStubJs =
            "(()=>{const g=window.googletag=window.googletag||{};g.cmd=g.cmd||[];g.apiReady=true;" +
            "const slot={addService(){return this;},setTargeting(){return this;},defineSizeMapping(){return this;},setCollapseEmptyDiv(){return this;}};" +
            "const pubads={enableSingleRequest(){},collapseEmptyDivs(){},addEventListener(){},removeEventListener(){},setTargeting(){},clearTargeting(){},refresh(){},disableInitialLoad(){},setCentering(){}};" +
            "g.pubads=g.pubads||(()=>pubads);g.defineSlot=g.defineSlot||(()=>slot);g.defineOutOfPageSlot=g.defineOutOfPageSlot||(()=>slot);" +
            "g.enableServices=g.enableServices||(()=>{});g.display=g.display||(()=>{});g.destroySlots=g.destroySlots||(()=>true);" +
            "while(g.cmd.length){const fn=g.cmd.shift();if(typeof fn==='function'){try{fn();}catch(_){}}}" +
            "g.cmd.push=(fn)=>{if(typeof fn==='function'){try{fn();}catch(_){}}return 0;};})();";

        private const string DefaultAdsByGoogleStubJs =
            "(()=>{const a=window.adsbygoogle=window.adsbygoogle||[];a.loaded=true;a.push=()=>0;})();";

        private const string DefaultEmptyVastXml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><VAST version=\"3.0\"/>";

        private readonly string _cachePath;
        private readonly string _netflixSeek;
        private volatile EngineSnapshot _snapshot;

        public AdGuardEngine()
        {
            var dataDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Streamy");
            _cachePath = Path.Combine(dataDir, "adguard-bundle.json");

            var baseDir = AppDomain.CurrentDomain.BaseDirectory;
            _netflixSeek = ReadTextSafe(Path.Combine(baseDir, "vendor", "netflix-seek.js"));

            var cachedBundle = ReadTextSafe(_cachePath);
            if (!string.IsNullOrEmpty(cachedBundle) && TryParseBundle(cachedBundle, out var cachedSnap))
            {
                _snapshot = cachedSnap;
                return;
            }

            _snapshot = LoadBundledFallback(baseDir);
        }

        public async Task<bool> RefreshFromBackendAsync()
        {
            try
            {
                var url = Routes.ApiBaseUrl.TrimEnd('/') + "/v1/adguard/bundle";
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.UserAgent.ParseAdd("Streamy-Windows/1.0");
                var currentETag = _snapshot?.ETag;
                if (!string.IsNullOrEmpty(currentETag))
                {
                    req.Headers.TryAddWithoutValidation("If-None-Match", currentETag);
                }

                using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                if (resp.StatusCode == HttpStatusCode.NotModified) return false;
                if (!resp.IsSuccessStatusCode) return false;

                var body = await resp.Content.ReadAsStringAsync().ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(body)) return false;

                if (!TryParseBundle(body, out var nextSnap)) return false;
                if (string.IsNullOrEmpty(nextSnap.ETag) && resp.Headers.ETag != null)
                {
                    nextSnap.ETag = resp.Headers.ETag.Tag;
                }

                _snapshot = nextSnap;
                try
                {
                    var dir = Path.GetDirectoryName(_cachePath);
                    if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                    File.WriteAllText(_cachePath, body);
                }
                catch { }
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static EngineSnapshot LoadBundledFallback(string baseDir)
        {
            var snap = new EngineSnapshot
            {
                Scriptlets = ReadTextSafe(Path.Combine(baseDir, "vendor", "AdGuard", "adguard-scriptlets.js")),
                ImaStub = ReadTextSafe(Path.Combine(baseDir, "vendor", "SonyLIV", "google-ima3.js")),
            };

            var rawJson = ReadTextSafe(Path.Combine(baseDir, "vendor", "AdGuard", "adguard-rules.json"));
            if (!string.IsNullOrEmpty(rawJson))
            {
                try
                {
                    using var doc = JsonDocument.Parse(rawJson);
                    if (doc.RootElement.ValueKind == JsonValueKind.Array)
                    {
                        ParseRulesArray(doc.RootElement, snap);
                    }
                }
                catch { }
            }

            AddDefaultRedirects(snap);
            return snap;
        }

        private static bool TryParseBundle(string rawJson, out EngineSnapshot snap)
        {
            snap = null;
            try
            {
                using var doc = JsonDocument.Parse(rawJson);
                if (doc.RootElement.ValueKind != JsonValueKind.Object) return false;

                var root = doc.RootElement;
                var next = new EngineSnapshot
                {
                    ETag = root.TryGetProperty("etag", out var et) && et.ValueKind == JsonValueKind.String ? et.GetString() : null,
                    Scriptlets = root.TryGetProperty("scriptlets", out var sc) && sc.ValueKind == JsonValueKind.String ? sc.GetString() : null,
                    ImaStub = root.TryGetProperty("imaStub", out var im) && im.ValueKind == JsonValueKind.String ? im.GetString() : null,
                };

                if (root.TryGetProperty("rules", out var rulesEl) && rulesEl.ValueKind == JsonValueKind.Array)
                {
                    ParseRulesArray(rulesEl, next);
                }

                if (root.TryGetProperty("redirects", out var redEl) && redEl.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in redEl.EnumerateArray())
                    {
                        if (!item.TryGetProperty("urlFilter", out var uf) || uf.ValueKind != JsonValueKind.String) continue;
                        if (!item.TryGetProperty("contentType", out var ct) || ct.ValueKind != JsonValueKind.String) continue;
                        if (!item.TryGetProperty("body", out var bd) || bd.ValueKind != JsonValueKind.String) continue;

                        Regex regex;
                        try
                        {
                            regex = new Regex(uf.GetString(), RegexOptions.IgnoreCase | RegexOptions.Compiled);
                        }
                        catch
                        {
                            continue;
                        }

                        string[] ifDomains = null;
                        if (item.TryGetProperty("ifDomains", out var doms) && doms.ValueKind == JsonValueKind.Array)
                        {
                            var list = new List<string>();
                            foreach (var d in doms.EnumerateArray())
                            {
                                if (d.ValueKind == JsonValueKind.String)
                                    list.Add(d.GetString().TrimStart('*').ToLowerInvariant());
                            }
                            if (list.Count > 0) ifDomains = list.ToArray();
                        }

                        next.Redirects.Add(new CompiledRedirect
                        {
                            Regex = regex,
                            IfDomains = ifDomains,
                            ContentType = ct.GetString(),
                            Body = bd.GetString(),
                        });
                    }
                }

                if (next.Redirects.Count == 0)
                {
                    AddDefaultRedirects(next);
                }

                if (next.BlockRules.Count == 0 && next.ThirdPartyBlockDomains.Count == 0 && next.AnyPartyBlockDomains.Count == 0 && next.Redirects.Count == 0) return false;
                snap = next;
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static void AddDefaultRedirects(EngineSnapshot snap)
        {
            if (!string.IsNullOrEmpty(snap.ImaStub))
            {
                snap.Redirects.Add(new CompiledRedirect
                {
                    Regex = new Regex(@"^https?://imasdk\.googleapis\.com/js/sdkloader/ima3\.js([?].*)?$", RegexOptions.IgnoreCase | RegexOptions.Compiled),
                    IfDomains = DefaultImaStubHosts,
                    ContentType = "application/javascript; charset=utf-8",
                    Body = snap.ImaStub,
                });
            }
            snap.Redirects.Add(new CompiledRedirect
            {
                Regex = new Regex(@"^https?://(securepubads\.g\.doubleclick\.net|www\.googletagservices\.com)/tag/js/gpt\.js([?].*)?$", RegexOptions.IgnoreCase | RegexOptions.Compiled),
                ContentType = "application/javascript; charset=utf-8",
                Body = DefaultGptStubJs,
            });
            snap.Redirects.Add(new CompiledRedirect
            {
                Regex = new Regex(@"^https?://pagead2\.googlesyndication\.com/pagead/js/adsbygoogle\.js([?].*)?$", RegexOptions.IgnoreCase | RegexOptions.Compiled),
                ContentType = "application/javascript; charset=utf-8",
                Body = DefaultAdsByGoogleStubJs,
            });
            snap.Redirects.Add(new CompiledRedirect
            {
                Regex = new Regex(@"^https?://(secure)?pubads\.g\.doubleclick\.net/gampad/ads([?].*)?$", RegexOptions.IgnoreCase | RegexOptions.Compiled),
                ContentType = "application/xml; charset=utf-8",
                Body = DefaultEmptyVastXml,
            });
        }

        private static void ParseRulesArray(JsonElement arrayEl, EngineSnapshot snap)
        {
            foreach (var entry in arrayEl.EnumerateArray())
            {
                if (!entry.TryGetProperty("trigger", out var trigger) || !entry.TryGetProperty("action", out var action))
                    continue;
                if (!action.TryGetProperty("type", out var typeProp) || typeProp.ValueKind != JsonValueKind.String)
                    continue;

                var actionType = typeProp.GetString();
                var ifDomains = ParseDomainList(trigger, "if-domain");
                var unlessDomains = ParseDomainList(trigger, "unless-domain");

                if (actionType == "css-display-none")
                {
                    if (action.TryGetProperty("selector", out var selProp) && selProp.ValueKind == JsonValueKind.String)
                    {
                        snap.CosmeticRules.Add(new CosmeticRule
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
                var urlFilter = filterProp.GetString();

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

                // O(1) fast-path for simple domain-only block rules (avoids compiling 20,000+ Regexes on .NET 4.8).
                if (actionType == "block" && ifDomains == null && resourceTypes == null)
                {
                    var m = SimpleDomainRuleRegex.Match(urlFilter);
                    if (m.Success)
                    {
                        var domain = m.Groups[1].Value.Replace("\\.", ".").ToLowerInvariant();
                        if (unlessDomains != null && snap.DynamicUnlessDomains == null)
                        {
                            snap.DynamicUnlessDomains = unlessDomains;
                        }
                        if (thirdPartyOnly) snap.ThirdPartyBlockDomains.Add(domain);
                        else snap.AnyPartyBlockDomains.Add(domain);
                        continue;
                    }
                }

                Regex regex;
                try
                {
                    regex = new Regex(urlFilter, RegexOptions.IgnoreCase);
                }
                catch
                {
                    continue;
                }

                var rule = new NetworkRule
                {
                    Regex = regex,
                    ThirdPartyOnly = thirdPartyOnly,
                    ResourceTypes = resourceTypes,
                    IfDomains = ifDomains,
                    UnlessDomains = unlessDomains,
                };

                if (actionType == "ignore-previous-rules") snap.AllowRules.Add(rule);
                else snap.BlockRules.Add(rule);
            }
        }

        public AdGuardRedirect MatchRedirect(string url, string pageUrl, CoreWebView2WebResourceContext context)
        {
            if (string.IsNullOrEmpty(url) || context == CoreWebView2WebResourceContext.Document) return null;
            var snap = _snapshot;
            if (snap == null || snap.Redirects.Count == 0) return null;

            var pageHost = ExtractHost(pageUrl);
            for (int i = 0; i < snap.Redirects.Count; i++)
            {
                var r = snap.Redirects[i];
                if (r.IfDomains != null && (pageHost == null || !MatchesAnyDomain(pageHost, r.IfDomains))) continue;
                if (r.Regex.IsMatch(url))
                {
                    return new AdGuardRedirect
                    {
                        ContentType = r.ContentType,
                        Body = r.Body,
                    };
                }
            }
            return null;
        }

        public bool ShouldBlock(string url, string pageUrl, CoreWebView2WebResourceContext context)
        {
            if (context == CoreWebView2WebResourceContext.Document) return false;
            var snap = _snapshot;
            if (snap == null) return false;

            var reqHost = ExtractHost(url);
            var pageHost = ExtractHost(pageUrl);
            bool isThirdParty = reqHost != null && pageHost != null && !SameSite(reqHost, pageHost);
            string mappedType = MapResourceContext(context);

            for (int i = 0; i < snap.AllowRules.Count; i++)
            {
                if (MatchesRule(snap.AllowRules[i], url, pageHost, isThirdParty, mappedType)) return false;
            }
            for (int i = 0; i < snap.BlockRules.Count; i++)
            {
                if (MatchesRule(snap.BlockRules[i], url, pageHost, isThirdParty, mappedType)) return true;
            }
            if (reqHost != null && (snap.DynamicUnlessDomains == null || pageHost == null || !MatchesAnyDomain(pageHost, snap.DynamicUnlessDomains)))
            {
                if (HostInDomainSet(reqHost, snap.AnyPartyBlockDomains)) return true;
                if (isThirdParty && HostInDomainSet(reqHost, snap.ThirdPartyBlockDomains)) return true;
            }
            return false;
        }

        private static bool HostInDomainSet(string host, HashSet<string> set)
        {
            if (set == null || set.Count == 0 || string.IsNullOrEmpty(host)) return false;
            if (set.Contains(host)) return true;
            int idx = host.IndexOf('.');
            while (idx > 0 && idx < host.Length - 1)
            {
                if (set.Contains(host.Substring(idx + 1))) return true;
                idx = host.IndexOf('.', idx + 1);
            }
            return false;
        }

        public string BuildDocumentStartScript()
        {
            var snap = _snapshot;
            var sb = new StringBuilder();
            sb.AppendLine("(() => {");
            sb.AppendLine("  const host = (location.hostname || '').toLowerCase();");
            sb.AppendLine("  const matchHost = (domains) => !domains || domains.some((d) => host === d || host.endsWith('.' + d));");

            if (snap != null && snap.CosmeticRules.Count > 0)
            {
                var rulesJson = new List<object>();
                foreach (var rule in snap.CosmeticRules)
                {
                    rulesJson.Add(new
                    {
                        domains = rule.IfDomains,
                        selector = rule.Selector,
                    });
                }
                sb.Append("  const cosmeticRules = ").Append(JsonSerializer.Serialize(rulesJson)).AppendLine(";");
                sb.AppendLine("  const selectors = cosmeticRules.filter((r) => matchHost(r.domains)).map((r) => r.selector);");
                sb.AppendLine("  if (selectors.length > 0) {");
                sb.AppendLine("    const css = selectors.join(', ') + ' { display: none !important; }';");
                sb.AppendLine("    const injectCss = () => {");
                sb.AppendLine("      if (document.querySelector('style[data-streamy-adguard]')) return;");
                sb.AppendLine("      const s = document.createElement('style');");
                sb.AppendLine("      s.dataset.streamyAdguard = '1';");
                sb.AppendLine("      s.textContent = css;");
                sb.AppendLine("      (document.head || document.documentElement)?.appendChild(s);");
                sb.AppendLine("    };");
                sb.AppendLine("    if (document.head || document.documentElement) injectCss();");
                sb.AppendLine("    else document.addEventListener('DOMContentLoaded', injectCss, { once: true });");
                sb.AppendLine("  }");
            }

            if (snap != null && !string.IsNullOrEmpty(snap.Scriptlets))
            {
                sb.AppendLine("  try {");
                sb.AppendLine(snap.Scriptlets);
                sb.AppendLine("  } catch (_) {}");
            }

            sb.AppendLine("})();");
            return sb.ToString();
        }

        public string BuildNetflixSeekScript()
        {
            if (string.IsNullOrEmpty(_netflixSeek)) return null;
            return "(() => { const h = (location.hostname || '').toLowerCase(); if (h === 'netflix.com' || h.endsWith('.netflix.com')) {\n"
                + _netflixSeek
                + "\n} })();";
        }

        private static bool MatchesRule(NetworkRule rule, string url, string pageHost, bool isThirdParty, string mappedType)
        {
            if (rule.ThirdPartyOnly && !isThirdParty) return false;
            if (rule.ResourceTypes != null && (mappedType == null || !rule.ResourceTypes.Contains(mappedType))) return false;
            if (rule.IfDomains != null && (pageHost == null || !MatchesAnyDomain(pageHost, rule.IfDomains))) return false;
            if (rule.UnlessDomains != null && pageHost != null && MatchesAnyDomain(pageHost, rule.UnlessDomains)) return false;
            return rule.Regex.IsMatch(url);
        }

        private static string[] ParseDomainList(JsonElement trigger, string propName)
        {
            if (!trigger.TryGetProperty(propName, out var arr) || arr.ValueKind != JsonValueKind.Array)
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

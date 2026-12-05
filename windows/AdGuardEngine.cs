using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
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
        }

        private sealed class CosmeticRule
        {
            public string[] IfDomains;
            public string Selector;
        }

        private static readonly string[] ImaStubHosts = { "sonyliv.com", "zee5.com", "fancode.com" };

        private static readonly Regex Ima3ScriptRegex = new Regex(
            @"^https?://imasdk\.googleapis\.com/js/sdkloader/ima3\.js([?].*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex Ima3DaiScriptRegex = new Regex(
            @"^https?://imasdk\.googleapis\.com/js/sdkloader/ima3_dai\.js([?].*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex GptScriptRegex = new Regex(
            @"^https?://(securepubads\.g\.doubleclick\.net|www\.googletagservices\.com)/tag/js/gpt\.js([?].*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex AdsByGoogleRegex = new Regex(
            @"^https?://pagead2\.googlesyndication\.com/pagead/js/adsbygoogle\.js([?].*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex VastTagRegex = new Regex(
            @"^https?://(secure)?pubads\.g\.doubleclick\.net/gampad/ads([?].*)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private const string GptStubJs =
            "(()=>{const g=window.googletag=window.googletag||{};g.cmd=g.cmd||[];g.apiReady=true;" +
            "const slot={addService(){return this;},setTargeting(){return this;},defineSizeMapping(){return this;},setCollapseEmptyDiv(){return this;}};" +
            "const pubads={enableSingleRequest(){},collapseEmptyDivs(){},addEventListener(){},removeEventListener(){},setTargeting(){},clearTargeting(){},refresh(){},disableInitialLoad(){},setCentering(){}};" +
            "g.pubads=g.pubads||(()=>pubads);g.defineSlot=g.defineSlot||(()=>slot);g.defineOutOfPageSlot=g.defineOutOfPageSlot||(()=>slot);" +
            "g.enableServices=g.enableServices||(()=>{});g.display=g.display||(()=>{});g.destroySlots=g.destroySlots||(()=>true);" +
            "while(g.cmd.length){const fn=g.cmd.shift();if(typeof fn==='function'){try{fn();}catch(_){}}}" +
            "g.cmd.push=(fn)=>{if(typeof fn==='function'){try{fn();}catch(_){}}return 0;};})();";

        private const string AdsByGoogleStubJs =
            "(()=>{const a=window.adsbygoogle=window.adsbygoogle||[];a.loaded=true;a.push=()=>0;})();";

        private const string NoopJs = "/* streamy-adguard noop */";

        private const string EmptyVastXml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><VAST version=\"3.0\"/>";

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

        public AdGuardRedirect MatchRedirect(string url, string pageUrl, CoreWebView2WebResourceContext context)
        {
            if (string.IsNullOrEmpty(url) || context == CoreWebView2WebResourceContext.Document) return null;

            var pageHost = ExtractHost(pageUrl);
            bool isImaHost = pageHost != null && MatchesAnyDomain(pageHost, ImaStubHosts);

            if (isImaHost)
            {
                if (!string.IsNullOrEmpty(ImaStub) && Ima3ScriptRegex.IsMatch(url))
                {
                    return new AdGuardRedirect
                    {
                        ContentType = "application/javascript; charset=utf-8",
                        Body = ImaStub,
                    };
                }
                if (Ima3DaiScriptRegex.IsMatch(url))
                {
                    return new AdGuardRedirect
                    {
                        ContentType = "application/javascript; charset=utf-8",
                        Body = NoopJs,
                    };
                }
            }

            if (GptScriptRegex.IsMatch(url))
            {
                return new AdGuardRedirect
                {
                    ContentType = "application/javascript; charset=utf-8",
                    Body = GptStubJs,
                };
            }

            if (AdsByGoogleRegex.IsMatch(url))
            {
                return new AdGuardRedirect
                {
                    ContentType = "application/javascript; charset=utf-8",
                    Body = AdsByGoogleStubJs,
                };
            }

            if (VastTagRegex.IsMatch(url))
            {
                return new AdGuardRedirect
                {
                    ContentType = "application/xml; charset=utf-8",
                    Body = EmptyVastXml,
                };
            }

            return null;
        }

        public string BuildDocumentStartScript()
        {
            var sb = new StringBuilder();
            sb.AppendLine("(() => {");
            sb.AppendLine("  const host = (location.hostname || '').toLowerCase();");
            sb.AppendLine("  const matchHost = (domains) => !domains || domains.some((d) => host === d || host.endsWith('.' + d));");

            if (_cosmeticRules.Count > 0)
            {
                var rulesJson = new List<object>();
                foreach (var rule in _cosmeticRules)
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

            if (!string.IsNullOrEmpty(Scriptlets))
            {
                sb.AppendLine("  try {");
                sb.AppendLine(Scriptlets);
                sb.AppendLine("  } catch (_) {}");
            }

            sb.AppendLine("})();");
            return sb.ToString();
        }

        public string BuildNetflixSeekScript()
        {
            if (string.IsNullOrEmpty(NetflixSeek)) return null;
            return "(() => { const h = (location.hostname || '').toLowerCase(); if (h === 'netflix.com' || h.endsWith('.netflix.com')) {\n"
                + NetflixSeek
                + "\n} })();";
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

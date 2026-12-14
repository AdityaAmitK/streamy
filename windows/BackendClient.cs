using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Streamy
{
    internal sealed class UserProfile
    {
        public string Id { get; set; }
        public string Email { get; set; }
        public string Name { get; set; }
    }

    internal sealed class StoredSession
    {
        public string AccessToken { get; set; }
        public string RefreshToken { get; set; }
        public UserProfile User { get; set; }
    }

    internal sealed class CatalogItem
    {
        public int TmdbId { get; set; }
        public string MediaType { get; set; } // "movie" or "tv"
        public string Title { get; set; }
        public string Overview { get; set; }
        public string Year { get; set; }
        public string PosterUrl { get; set; }
        public string BackdropUrl { get; set; }
        public double Rating { get; set; }
        public string DirectUrl { get; set; }
        public string ServiceId { get; set; }
    }

    internal sealed class WatchProviderLink
    {
        public string ServiceId { get; set; }
        public int Priority { get; set; }
        public string Name { get; set; }
        public string Url { get; set; }
    }

    internal sealed partial class BackendClient
    {
        private static readonly HttpClient Http = CreateHttpClient();
        private static readonly JsonSerializerOptions JsonOpts = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = true,
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        };

        private readonly string _sessionPath;
        private readonly string _deviceIdPath;
        private readonly SemaphoreSlim _refreshLock = new SemaphoreSlim(1, 1);

        private StoredSession _session;
        private string _pendingState;
        private string _pendingVerifier;
        private TaskCompletionSource<string> _pendingAuthTcs;

        public event Action SessionChanged;

        public UserProfile CurrentUser => _session?.User;
        public bool IsSignedIn => _session != null && !string.IsNullOrEmpty(_session.AccessToken);
        public string DeviceId { get; }

        public BackendClient()
        {
            var dataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Streamy");
            Directory.CreateDirectory(dataDir);
            _sessionPath = Path.Combine(dataDir, "session.dat");
            _deviceIdPath = Path.Combine(dataDir, "device-id.txt");
            DeviceId = LoadOrCreateDeviceId();
            LoadSession();
        }

        private static HttpClient CreateHttpClient()
        {
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12 | (SecurityProtocolType)12288;
            var client = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            client.DefaultRequestHeaders.UserAgent.ParseAdd("StreamyWindows/0.3.0");
            return client;
        }

        private string LoadOrCreateDeviceId()
        {
            try
            {
                if (File.Exists(_deviceIdPath))
                {
                    var existing = File.ReadAllText(_deviceIdPath).Trim();
                    if (!string.IsNullOrEmpty(existing)) return existing;
                }
                var created = Guid.NewGuid().ToString().ToUpperInvariant();
                File.WriteAllText(_deviceIdPath, created);
                return created;
            }
            catch
            {
                return Guid.NewGuid().ToString().ToUpperInvariant();
            }
        }

        private void LoadSession()
        {
            try
            {
                if (!File.Exists(_sessionPath)) return;
                var encrypted = File.ReadAllBytes(_sessionPath);
                var plain = ProtectedData.Unprotect(encrypted, null, DataProtectionScope.CurrentUser);
                _session = JsonSerializer.Deserialize<StoredSession>(Encoding.UTF8.GetString(plain), JsonOpts);
            }
            catch
            {
                _session = null;
            }
        }

        private void SaveSession(StoredSession session)
        {
            _session = session;
            try
            {
                if (session == null)
                {
                    if (File.Exists(_sessionPath)) File.Delete(_sessionPath);
                }
                else
                {
                    var plain = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(session, JsonOpts));
                    var encrypted = ProtectedData.Protect(plain, null, DataProtectionScope.CurrentUser);
                    File.WriteAllBytes(_sessionPath, encrypted);
                }
            }
            catch { }
            SessionChanged?.Invoke();
        }

        public async Task<string> SignInAsync()
        {
            try
            {
                var configJson = await Http.GetStringAsync(Routes.ApiBaseUrl + "/v1/auth/config");
                using var doc = JsonDocument.Parse(configJson);
                var webAuthUrl = doc.RootElement.GetProperty("webAuthUrl").GetString();
                if (string.IsNullOrEmpty(webAuthUrl)) return "Sign-in is not configured on the server.";

                _pendingVerifier = RandomBase64Url(32);
                _pendingState = RandomBase64Url(24);
                var challenge = Sha256Base64Url(_pendingVerifier);
                _pendingAuthTcs = new TaskCompletionSource<string>();

                var sep = webAuthUrl.Contains("?") ? "&" : "?";
                var authUrl = webAuthUrl + sep + "state=" + Uri.EscapeDataString(_pendingState)
                    + "&challenge=" + Uri.EscapeDataString(challenge);

                Process.Start(new ProcessStartInfo(authUrl) { UseShellExecute = true });

                var completed = await Task.WhenAny(_pendingAuthTcs.Task, Task.Delay(TimeSpan.FromMinutes(3)));
                if (completed != _pendingAuthTcs.Task)
                {
                    _pendingAuthTcs = null;
                    return "Sign-in timed out. Please try again.";
                }

                return await _pendingAuthTcs.Task;
            }
            catch (Exception ex)
            {
                return ex.Message;
            }
        }

        public async Task HandleAuthCallbackAsync(Uri callbackUri)
        {
            if (_pendingAuthTcs == null) return;
            var tcs = _pendingAuthTcs;
            _pendingAuthTcs = null;

            try
            {
                var err = Routes.GetQueryParam(callbackUri.Query, "error");
                if (!string.IsNullOrEmpty(err))
                {
                    var desc = Routes.GetQueryParam(callbackUri.Query, "error_description") ?? err;
                    tcs.TrySetResult(desc);
                    return;
                }

                var state = Routes.GetQueryParam(callbackUri.Query, "state");
                var code = Routes.GetQueryParam(callbackUri.Query, "code");
                if (state != _pendingState || string.IsNullOrEmpty(code))
                {
                    tcs.TrySetResult("Sign-in state mismatch. Please try again.");
                    return;
                }

                var body = JsonSerializer.Serialize(new { code, codeVerifier = _pendingVerifier });
                var resp = await Http.PostAsync(
                    Routes.ApiBaseUrl + "/v1/auth/token",
                    new StringContent(body, Encoding.UTF8, "application/json"));
                var respText = await resp.Content.ReadAsStringAsync();
                if (!resp.IsSuccessStatusCode)
                {
                    tcs.TrySetResult("Sign-in failed (" + (int)resp.StatusCode + ").");
                    return;
                }

                var session = JsonSerializer.Deserialize<StoredSession>(respText, JsonOpts);
                if (session == null || string.IsNullOrEmpty(session.AccessToken))
                {
                    tcs.TrySetResult("Invalid sign-in response.");
                    return;
                }

                Interlocked.Increment(ref _sessionGeneration);
                SaveSession(session);
                try { await RpcAsync("users:register", new { }); } catch { }
                tcs.TrySetResult(null);
            }
            catch (Exception ex)
            {
                tcs.TrySetResult(ex.Message);
            }
        }

        private long _sessionGeneration;

        public void SignOut()
        {
            Interlocked.Increment(ref _sessionGeneration);
            SaveSession(null);
        }

        public async Task<string> GetValidAccessTokenAsync()
        {
            if (_session == null) return null;
            if (!IsTokenExpiring(_session.AccessToken)) return _session.AccessToken;

            await _refreshLock.WaitAsync();
            try
            {
                if (_session == null) return null;
                if (!IsTokenExpiring(_session.AccessToken)) return _session.AccessToken;
                if (string.IsNullOrEmpty(_session.RefreshToken)) return _session.AccessToken;

                var gen = Interlocked.Read(ref _sessionGeneration);
                var body = JsonSerializer.Serialize(new { refreshToken = _session.RefreshToken });
                var resp = await Http.PostAsync(
                    Routes.ApiBaseUrl + "/v1/auth/refresh",
                    new StringContent(body, Encoding.UTF8, "application/json"));
                var text = await resp.Content.ReadAsStringAsync();
                if (Interlocked.Read(ref _sessionGeneration) != gen)
                {
                    return _session?.AccessToken;
                }
                if (resp.StatusCode == HttpStatusCode.Unauthorized)
                {
                    SaveSession(null);
                    return null;
                }
                if (!resp.IsSuccessStatusCode) return _session.AccessToken;

                var refreshed = JsonSerializer.Deserialize<StoredSession>(text, JsonOpts);
                if (refreshed != null && !string.IsNullOrEmpty(refreshed.AccessToken))
                {
                    if (Interlocked.Read(ref _sessionGeneration) != gen) return _session?.AccessToken;
                    SaveSession(refreshed);
                    return refreshed.AccessToken;
                }
                return _session.AccessToken;
            }
            catch
            {
                return _session?.AccessToken;
            }
            finally
            {
                _refreshLock.Release();
            }
        }

        public async Task<JsonElement> RpcAsync(string fn, object args)
        {
            var token = await GetValidAccessTokenAsync();
            if (string.IsNullOrEmpty(token)) throw new InvalidOperationException("Not signed in.");

            var payload = JsonSerializer.Serialize(new { fn, args = args ?? new { } });
            using var req = new HttpRequestMessage(HttpMethod.Post, Routes.ApiBaseUrl + "/v1/rpc");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            req.Content = new StringContent(payload, Encoding.UTF8, "application/json");

            using var resp = await Http.SendAsync(req);
            var text = await resp.Content.ReadAsStringAsync();
            if (!resp.IsSuccessStatusCode)
            {
                string msg = "Request failed (" + (int)resp.StatusCode + ").";
                try
                {
                    using var errDoc = JsonDocument.Parse(text);
                    if (errDoc.RootElement.TryGetProperty("error", out var eProp) && eProp.ValueKind == JsonValueKind.String)
                        msg = eProp.GetString();
                }
                catch { }
                throw new InvalidOperationException(msg);
            }

            using var doc = JsonDocument.Parse(string.IsNullOrWhiteSpace(text) ? "null" : text);
            if (doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("value", out var val))
            {
                return val.Clone();
            }
            return doc.RootElement.Clone();
        }

        public async Task<List<Dictionary<string, object>>> FetchIceServersAsync()
        {
            var servers = new List<Dictionary<string, object>>();
            try
            {
                var res = await RpcAsync("watchParty:getIceServers", new { });
                if (res.ValueKind == JsonValueKind.Object && res.TryGetProperty("iceServers", out var arr) && arr.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in arr.EnumerateArray())
                    {
                        var dict = JsonSerializer.Deserialize<Dictionary<string, object>>(item.GetRawText());
                        if (dict != null) servers.Add(dict);
                    }
                }
            }
            catch { }
            if (servers.Count == 0)
            {
                servers.Add(new Dictionary<string, object> { ["urls"] = "stun:stun.l.google.com:19302" });
                servers.Add(new Dictionary<string, object> { ["urls"] = "stun:stun1.l.google.com:19302" });
            }
            return servers;
        }

        public async Task<List<CatalogItem>> FetchTmdbListAsync(string path)
        {
            var list = new List<CatalogItem>();
            try
            {
                var url = Routes.ApiBaseUrl + "/tmdb/3/" + path.TrimStart('/');
                var json = await Http.GetStringAsync(url);
                using var doc = JsonDocument.Parse(json);
                if (!doc.RootElement.TryGetProperty("results", out var results) || results.ValueKind != JsonValueKind.Array)
                    return list;

                foreach (var item in results.EnumerateArray())
                {
                    var mediaType = GetStr(item, "media_type");
                    if (mediaType == "person") continue;
                    if (string.IsNullOrEmpty(mediaType))
                        mediaType = path.IndexOf("/tv", StringComparison.OrdinalIgnoreCase) >= 0 || path.StartsWith("tv", StringComparison.OrdinalIgnoreCase) ? "tv" : "movie";

                    var title = GetStr(item, "title") ?? GetStr(item, "name");
                    if (string.IsNullOrEmpty(title)) continue;

                    var posterPath = GetStr(item, "poster_path");
                    if (string.IsNullOrEmpty(posterPath)) continue;

                    var date = GetStr(item, "release_date") ?? GetStr(item, "first_air_date") ?? string.Empty;
                    var year = date.Length >= 4 ? date.Substring(0, 4) : string.Empty;

                    list.Add(new CatalogItem
                    {
                        TmdbId = item.TryGetProperty("id", out var idProp) && idProp.TryGetInt32(out var idVal) ? idVal : 0,
                        MediaType = mediaType,
                        Title = title,
                        Overview = GetStr(item, "overview") ?? string.Empty,
                        Year = year,
                        PosterUrl = "https://image.tmdb.org/t/p/w342" + posterPath,
                        BackdropUrl = GetStr(item, "backdrop_path") is string bp ? "https://image.tmdb.org/t/p/w780" + bp : null,
                        Rating = item.TryGetProperty("vote_average", out var rProp) && rProp.TryGetDouble(out var rVal) ? Math.Round(rVal, 1) : 0,
                    });
                    if (list.Count >= 24) break;
                }
            }
            catch { }
            return list;
        }

        public async Task<List<WatchProviderLink>> FetchWatchLinksAsync(string mediaType, int tmdbId, string region)
        {
            var links = new List<WatchProviderLink>();
            if (!IsSignedIn) return links;
            try
            {
                var token = await GetValidAccessTokenAsync();
                if (string.IsNullOrEmpty(token)) return links;
                var motnType = mediaType == "tv" ? "tv" : "movie";
                var url = Routes.ApiBaseUrl + "/motn/shows/" + Uri.EscapeDataString(motnType + "/" + tmdbId) + "?country=" + Uri.EscapeDataString((region ?? "in").ToLowerInvariant());
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var resp = await Http.SendAsync(req);
                if (resp.IsSuccessStatusCode)
                {
                    var json = await resp.Content.ReadAsStringAsync();
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.TryGetProperty("streamingOptions", out var opts) && opts.ValueKind == JsonValueKind.Object)
                    {
                        var countryKey = (region ?? "in").ToLowerInvariant();
                        if (opts.TryGetProperty(countryKey, out var countryArr) && countryArr.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var entry in countryArr.EnumerateArray())
                            {
                                var link = GetStr(entry, "link");
                                var src = Routes.FindSource(link);
                                if (Uri.TryCreate(link, UriKind.Absolute, out var exactUri) && exactUri.Scheme == "https")
                                {
                                    var kind = GetStr(entry, "type");
                                    var priority = Array.IndexOf(new[] { "subscription", "free", "addon", "rent", "buy" }, kind);
                                    var serviceId = src?.Id;
                                    var serviceName = src?.Name;
                                    if (entry.TryGetProperty("service", out var service) && service.ValueKind == JsonValueKind.Object)
                                    {
                                        serviceId = serviceId ?? GetStr(service, "id");
                                        serviceName = serviceName ?? GetStr(service, "name");
                                    }
                                    links.Add(new WatchProviderLink { ServiceId = serviceId, Name = serviceName ?? exactUri.Host, Url = link, Priority = priority < 0 ? 5 : priority });
                                }
                            }
                        }
                    }
                }
            }
            catch { }
            return links.OrderBy(link => link.Priority).ToList();
        }

        public async Task<List<SourceDefinition>> FetchAvailableServicesAsync(CatalogItem title, string region)
        {
            var services = new List<SourceDefinition>();
            try
            {
                var url = Routes.ApiBaseUrl + "/tmdb/3/" + title.MediaType + "/" + title.TmdbId + "/watch/providers";
                using var document = JsonDocument.Parse(await Http.GetStringAsync(url));
                if (!document.RootElement.TryGetProperty("results", out var results)
                    || !results.TryGetProperty((region ?? "IN").ToUpperInvariant(), out var country)) return services;
                foreach (var bucket in new[] { "flatrate", "free", "ads", "rent", "buy" })
                {
                    if (!country.TryGetProperty(bucket, out var providers) || providers.ValueKind != JsonValueKind.Array) continue;
                    foreach (var provider in providers.EnumerateArray())
                    {
                        var name = (GetStr(provider, "provider_name") ?? "").ToLowerInvariant();
                        var source = Routes.BuiltInSources.FirstOrDefault(item =>
                            name.Contains(item.Name.ToLowerInvariant())
                            || (item.Id == "primevideo" && name.Contains("amazon"))
                            || (item.Id == "jiohotstar" && name.Contains("hotstar")));
                        if (source != null && !services.Contains(source)) services.Add(source);
                    }
                }
            }
            catch { }
            return services;
        }

        private static bool IsTokenExpiring(string jwt)
        {
            try
            {
                if (string.IsNullOrEmpty(jwt)) return true;
                var parts = jwt.Split('.');
                if (parts.Length < 2) return false;
                var b64 = parts[1].Replace('-', '+').Replace('_', '/');
                while (b64.Length % 4 != 0) b64 += "=";
                var json = Encoding.UTF8.GetString(Convert.FromBase64String(b64));
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("exp", out var expProp) && expProp.TryGetInt64(out var exp))
                {
                    var expiresAt = DateTimeOffset.FromUnixTimeSeconds(exp);
                    return expiresAt <= DateTimeOffset.UtcNow.AddSeconds(60);
                }
            }
            catch { }
            return false;
        }

        private static string RandomBase64Url(int bytes)
        {
            var buf = new byte[bytes];
            using var rng = RandomNumberGenerator.Create();
            rng.GetBytes(buf);
            return ToBase64Url(buf);
        }

        private static string Sha256Base64Url(string input)
        {
            using var sha = SHA256.Create();
            return ToBase64Url(sha.ComputeHash(Encoding.UTF8.GetBytes(input)));
        }

        private static string ToBase64Url(byte[] data)
        {
            return Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        }

        private static string GetStr(JsonElement el, string prop)
        {
            return el.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
        }
    }
}

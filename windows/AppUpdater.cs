using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading.Tasks;

namespace Streamy
{
    internal sealed class UpdateCheckResult
    {
        public bool IsUpdateAvailable { get; set; }
        public string CurrentVersion { get; set; }
        public string LatestVersion { get; set; }
        public string DownloadUrl { get; set; }
        public string Sha256 { get; set; }
        public string Notes { get; set; }
        public string Error { get; set; }
    }

    internal static class AppUpdater
    {
        private const string ManifestUrl = Routes.StreamyOrigin + "/windows-latest.json";

        private static readonly HttpClient Http = new HttpClient(new HttpClientHandler
        {
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
        })
        {
            Timeout = TimeSpan.FromSeconds(30),
        };

        public static Version CurrentAssemblyVersion
        {
            get
            {
                var v = typeof(MainWindow).Assembly.GetName().Version;
                return new Version(v.Major, v.Minor, Math.Max(0, v.Build));
            }
        }

        public static string CurrentVersionString
        {
            get
            {
                var v = CurrentAssemblyVersion;
                return v.Major + "." + v.Minor + "." + v.Build;
            }
        }

        public static async Task<UpdateCheckResult> CheckForUpdatesAsync()
        {
            var current = CurrentAssemblyVersion;
            var currentStr = CurrentVersionString;
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, ManifestUrl + "?t=" + DateTimeOffset.UtcNow.ToUnixTimeSeconds());
                req.Headers.UserAgent.ParseAdd("Streamy-Windows/" + currentStr);
                req.Headers.TryAddWithoutValidation("Cache-Control", "no-cache");

                using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode)
                {
                    return new UpdateCheckResult
                    {
                        CurrentVersion = currentStr,
                        Error = "Update server returned HTTP " + (int)resp.StatusCode + ".",
                    };
                }

                var json = await resp.Content.ReadAsStringAsync().ConfigureAwait(false);
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;

                var latestStr = root.TryGetProperty("version", out var vp) && vp.ValueKind == JsonValueKind.String ? vp.GetString().Trim() : null;
                var url = root.TryGetProperty("url", out var up) && up.ValueKind == JsonValueKind.String ? up.GetString().Trim() : null;
                var sha = root.TryGetProperty("sha256", out var sp) && sp.ValueKind == JsonValueKind.String ? sp.GetString().Trim().ToLowerInvariant() : null;
                var notes = root.TryGetProperty("notes", out var np) && np.ValueKind == JsonValueKind.String ? np.GetString().Trim() : null;

                if (string.IsNullOrEmpty(latestStr) || !Version.TryParse(latestStr, out var latest))
                {
                    return new UpdateCheckResult
                    {
                        CurrentVersion = currentStr,
                        Error = "Invalid update manifest.",
                    };
                }

                var normalizedLatest = new Version(latest.Major, latest.Minor, Math.Max(0, latest.Build));
                return new UpdateCheckResult
                {
                    IsUpdateAvailable = normalizedLatest > current,
                    CurrentVersion = currentStr,
                    LatestVersion = normalizedLatest.Major + "." + normalizedLatest.Minor + "." + normalizedLatest.Build,
                    DownloadUrl = url,
                    Sha256 = sha,
                    Notes = notes,
                };
            }
            catch (Exception ex)
            {
                return new UpdateCheckResult
                {
                    CurrentVersion = currentStr,
                    Error = ex.Message,
                };
            }
        }

        public static async Task<string> DownloadAndVerifyInstallerAsync(UpdateCheckResult info, IProgress<int> progress)
        {
            if (info == null || string.IsNullOrWhiteSpace(info.DownloadUrl))
                throw new InvalidOperationException("Missing update download URL.");

            if (!IsTrustedDownloadUrl(info.DownloadUrl))
                throw new InvalidOperationException("Untrusted update download URL.");

            var safeVersion = string.IsNullOrEmpty(info.LatestVersion) ? "latest" : info.LatestVersion;
            var targetPath = Path.Combine(Path.GetTempPath(), "Streamy-Setup-" + safeVersion + ".exe");
            var tempPath = targetPath + ".part";

            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, info.DownloadUrl);
                req.Headers.UserAgent.ParseAdd("Streamy-Windows/" + CurrentVersionString);

                using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead).ConfigureAwait(false);
                resp.EnsureSuccessStatusCode();

                var totalBytes = resp.Content.Headers.ContentLength ?? -1L;
                using (var src = await resp.Content.ReadAsStreamAsync().ConfigureAwait(false))
                using (var dst = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536, true))
                {
                    var buffer = new byte[65536];
                    long readTotal = 0;
                    int lastPercent = -1;
                    int n;
                    while ((n = await src.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) > 0)
                    {
                        await dst.WriteAsync(buffer, 0, n).ConfigureAwait(false);
                        readTotal += n;
                        if (totalBytes > 0 && progress != null)
                        {
                            int pct = (int)Math.Min(100, (readTotal * 100) / totalBytes);
                            if (pct != lastPercent)
                            {
                                lastPercent = pct;
                                progress.Report(pct);
                            }
                        }
                    }
                }

                if (!string.IsNullOrEmpty(info.Sha256))
                {
                    var actual = ComputeSha256Hex(tempPath);
                    if (!string.Equals(actual, info.Sha256, StringComparison.OrdinalIgnoreCase))
                    {
                        try { File.Delete(tempPath); } catch { }
                        throw new InvalidOperationException("Installer integrity check failed (SHA-256 mismatch).");
                    }
                }

                if (File.Exists(targetPath)) File.Delete(targetPath);
                File.Move(tempPath, targetPath);
                return targetPath;
            }
            catch
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
                throw;
            }
        }

        public static void LaunchInstaller(string installerPath)
        {
            // Brief delay lets Streamy.exe exit cleanly so NSIS can replace it without file-in-use prompts.
            var psi = new ProcessStartInfo
            {
                FileName = "cmd.exe",
                Arguments = "/c ping -n 2 127.0.0.1 >nul & start \"\" \"" + installerPath.Replace("\"", string.Empty) + "\"",
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            Process.Start(psi);
        }

        private static bool IsTrustedDownloadUrl(string url)
        {
            if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return false;
            if (!string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return false;
            var host = uri.Host.ToLowerInvariant();
            return host == "streamy.adityakinjawadekar.com"
                || host == "github.com"
                || host == "objects.githubusercontent.com"
                || host == "release-assets.githubusercontent.com";
        }

        private static string ComputeSha256Hex(string path)
        {
            using var sha = SHA256.Create();
            using var fs = File.OpenRead(path);
            var hash = sha.ComputeHash(fs);
            return BitConverter.ToString(hash).Replace("-", string.Empty).ToLowerInvariant();
        }
    }
}

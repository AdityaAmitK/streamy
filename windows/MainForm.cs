using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace Streamy
{
    internal sealed class MainForm : Form
    {
        private readonly WebView2 _webView;
        private readonly PlayerController _player;
        private CoreWebView2Environment _environment;
        private Uri _pendingLink;

        public MainForm(string[] args)
        {
            Text = "Streamy";
            Width = 1260;
            Height = 820;
            MinimumSize = new Size(820, 560);
            BackColor = Color.FromArgb(0x11, 0x11, 0x14);
            StartPosition = FormStartPosition.CenterScreen;
            Icon = Program.AppIcon;
            Program.EnableDarkTitleBar(this);

            _player = new PlayerController(PostToMainWebView);
            _webView = new WebView2
            {
                Dock = DockStyle.Fill,
                DefaultBackgroundColor = Color.FromArgb(0x11, 0x11, 0x14),
            };
            Controls.Add(_webView);

            foreach (var arg in args)
            {
                var link = Routes.DeepLink(arg);
                if (link != null)
                {
                    _pendingLink = link;
                    break;
                }
            }

            FormClosed += (s, e) => _player.Close();
            Shown += async (s, e) => await InitializeWebViewAsync();
        }

        public void HandleIncomingArgs(string[] args)
        {
            if (InvokeRequired)
            {
                BeginInvoke(new Action<string[]>(HandleIncomingArgs), new object[] { args });
                return;
            }

            Uri target = null;
            foreach (var arg in args)
            {
                var link = Routes.DeepLink(arg);
                if (link != null)
                {
                    target = link;
                    break;
                }
            }

            if (target != null)
            {
                if (_webView.CoreWebView2 != null) _webView.CoreWebView2.Navigate(target.AbsoluteUri);
                else _pendingLink = target;
            }

            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            Show();
            Activate();
        }

        private void PostToMainWebView(object message)
        {
            if (IsDisposed || _webView.IsDisposed || _webView.CoreWebView2 == null) return;
            if (InvokeRequired)
            {
                BeginInvoke(new Action<object>(PostToMainWebView), message);
                return;
            }
            var json = JsonSerializer.Serialize(message);
            _webView.CoreWebView2.PostWebMessageAsJson(json);
        }

        private async Task InitializeWebViewAsync()
        {
            try
            {
                var profileDir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "Streamy",
                    "web-profile");
                _environment = await CoreWebView2Environment.CreateAsync(null, profileDir);
                await _webView.EnsureCoreWebView2Async(_environment);

                var core = _webView.CoreWebView2;
                core.Settings.IsStatusBarEnabled = false;
                core.Settings.AreDevToolsEnabled = true;

                await core.AddScriptToExecuteOnDocumentCreatedAsync(Scripts.MainBridgeScript);

                core.PermissionRequested += (s, e) =>
                {
                    if (Routes.IsStreamyUrl(e.Uri) && (
                        e.PermissionKind == CoreWebView2PermissionKind.Microphone
                        || e.PermissionKind == CoreWebView2PermissionKind.ClipboardRead
                        || e.PermissionKind == CoreWebView2PermissionKind.Autoplay))
                    {
                        e.State = CoreWebView2PermissionState.Allow;
                    }
                };

                core.NewWindowRequested += (s, e) =>
                {
                    if (Routes.IsAuthUrl(e.Uri) || Routes.IsStreamyUrl(e.Uri) || e.Uri == "about:blank")
                    {
                        var deferral = e.GetDeferral();
                        OpenAuthPopup(e, deferral);
                        return;
                    }
                    e.Handled = true;
                    RouteExternalOrStreaming(e.Uri);
                };

                core.NavigationStarting += (s, e) =>
                {
                    if (Routes.IsStreamyUrl(e.Uri) || Routes.IsAuthUrl(e.Uri))
                    {
                        _player.LeaveParty();
                        return;
                    }
                    e.Cancel = true;
                    RouteExternalOrStreaming(e.Uri);
                };

                core.WebMessageReceived += (s, e) =>
                {
                    if (!Routes.IsStreamyUrl(core.Source)) return;
                    try
                    {
                        using var doc = JsonDocument.Parse(e.WebMessageAsJson);
                        _player.ReceivePartyMessage(doc.RootElement);
                    }
                    catch { }
                };

                var destination = _pendingLink != null ? _pendingLink.AbsoluteUri : Routes.StreamyOrigin;
                _pendingLink = null;
                core.Navigate(destination);
            }
            catch (WebView2RuntimeNotFoundException)
            {
                var answer = MessageBox.Show(
                    "Streamy needs the Microsoft Edge WebView2 Runtime.\n\nOpen Microsoft's download page now?",
                    "Streamy",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Information);
                if (answer == DialogResult.Yes)
                {
                    try
                    {
                        Process.Start(new ProcessStartInfo("https://go.microsoft.com/fwlink/p/?LinkId=2124703") { UseShellExecute = true });
                    }
                    catch { }
                }
                Close();
            }
            catch (Exception ex)
            {
                MessageBox.Show("Streamy could not start: " + ex.Message, "Streamy", MessageBoxButtons.OK, MessageBoxIcon.Error);
                Close();
            }
        }

        private async void OpenAuthPopup(CoreWebView2NewWindowRequestedEventArgs args, CoreWebView2Deferral deferral)
        {
            var popup = new Form
            {
                Text = "Sign in to Streamy",
                Width = 520,
                Height = 720,
                StartPosition = FormStartPosition.CenterParent,
                BackColor = Color.FromArgb(0x11, 0x11, 0x14),
                Icon = Program.AppIcon,
            };
            Program.EnableDarkTitleBar(popup);

            var popupWebView = new WebView2 { Dock = DockStyle.Fill };
            popup.Controls.Add(popupWebView);
            popup.Show(this);

            try
            {
                await popupWebView.EnsureCoreWebView2Async(_environment);
                popupWebView.CoreWebView2.WindowCloseRequested += (s, e) =>
                {
                    if (!popup.IsDisposed) popup.Close();
                };
                popupWebView.CoreWebView2.NavigationStarting += (s, e) =>
                {
                    if (Routes.IsAuthUrl(e.Uri) || Routes.IsStreamyUrl(e.Uri) || e.Uri == "about:blank") return;
                    e.Cancel = true;
                    RouteExternalOrStreaming(e.Uri);
                };
                args.NewWindow = popupWebView.CoreWebView2;
                args.Handled = true;
            }
            catch
            {
                args.Handled = true;
                if (!popup.IsDisposed) popup.Close();
            }
            finally
            {
                deferral.Complete();
            }
        }

        private void RouteExternalOrStreaming(string url)
        {
            if (Routes.DeepLink(url) != null)
            {
                HandleIncomingArgs(new[] { url });
            }
            else if (Routes.StreamingUrl(url) != null)
            {
                _player.Open(url);
            }
            else
            {
                var uri = Routes.TryParseUri(url);
                if (uri != null && string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
                {
                    try { Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true }); } catch { }
                }
            }
        }
    }
}

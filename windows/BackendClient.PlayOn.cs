using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Streamy
{
    internal sealed class StreamyDevice
    {
        public string DeviceId { get; set; }
        public string Name { get; set; }
        public string Model { get; set; }
        public string Platform { get; set; }
    }

    internal sealed partial class BackendClient
    {
        private CancellationTokenSource _playOnCancellation;
        private string _playOnAccount;
        private List<StreamyDevice> _otherDevices = new List<StreamyDevice>();
        public IReadOnlyList<StreamyDevice> OtherDevices => _otherDevices;
        public event Action DevicesChanged;
        public Func<string, Task> OpenPlayOnUrlAsync { get; set; }

        public void StartPlayOn()
        {
            var account = IsSignedIn ? CurrentUser?.Id : null;
            if (account == _playOnAccount && _playOnCancellation != null) return;
            StopPlayOn();
            if (account == null) return;
            _playOnAccount = account;
            _playOnCancellation = new CancellationTokenSource();
            _ = RunPlayOnAsync(_playOnCancellation.Token);
        }

        public void StopPlayOn()
        {
            _playOnCancellation?.Cancel();
            _playOnCancellation?.Dispose();
            _playOnCancellation = null;
            _playOnAccount = null;
            _otherDevices = new List<StreamyDevice>();
            DevicesChanged?.Invoke();
        }

        public Task SendPlayOnAsync(string title, string url, StreamyDevice target)
            => RpcAsync("play:send", new { targetDeviceId = target.DeviceId, fromDeviceId = DeviceId, title, url });

        private static async Task SendDeviceFrameAsync(ClientWebSocket socket, object frame, CancellationToken token)
        {
            var bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(frame));
            await socket.SendAsync(new ArraySegment<byte>(bytes), WebSocketMessageType.Text, true, token);
        }

        private async Task RunPlayOnAsync(CancellationToken token)
        {
            var opened = new HashSet<string>();
            while (!token.IsCancellationRequested)
            {
                try
                {
                    var accessToken = await GetValidAccessTokenAsync();
                    token.ThrowIfCancellationRequested();
                    if (string.IsNullOrEmpty(accessToken)) return;
                    await RpcAsync("devices:register", new { deviceId = DeviceId, name = Environment.MachineName, model = "PC", platform = "windows" });
                    using var socket = new ClientWebSocket();
                    var address = Routes.ApiBaseUrl.Replace("https://", "wss://").Replace("http://", "ws://") + "/v1/ws";
                    await socket.ConnectAsync(new Uri(address), token);
                    await SendDeviceFrameAsync(socket, new { type = "auth", token = accessToken }, token);
                    var buffer = new byte[16384];
                    while (!token.IsCancellationRequested && socket.State == WebSocketState.Open)
                    {
                        using var message = new MemoryStream();
                        WebSocketReceiveResult received;
                        do
                        {
                            received = await socket.ReceiveAsync(new ArraySegment<byte>(buffer), token);
                            if (received.MessageType == WebSocketMessageType.Close) break;
                            message.Write(buffer, 0, received.Count);
                        } while (!received.EndOfMessage);
                        if (received.MessageType == WebSocketMessageType.Close) break;
                        using var document = JsonDocument.Parse(Encoding.UTF8.GetString(message.ToArray()));
                        var root = document.RootElement;
                        var type = GetStr(root, "type");
                        if (type == "auth_ok")
                        {
                            await SendDeviceFrameAsync(socket, new { type = "subscribe", id = "devices", fn = "devices:list", args = new { } }, token);
                            await SendDeviceFrameAsync(socket, new { type = "subscribe", id = "play", fn = "play:pending", args = new { deviceId = DeviceId } }, token);
                        }
                        else if (type == "auth_error" || type == "error" || type == "subscription_error")
                            throw new InvalidOperationException("Device subscription disconnected.");
                        else if (type == "update" && root.TryGetProperty("value", out var value) && value.ValueKind == JsonValueKind.Array)
                        {
                            token.ThrowIfCancellationRequested();
                            if (GetStr(root, "id") == "devices")
                            {
                                _otherDevices = (JsonSerializer.Deserialize<List<StreamyDevice>>(value.GetRawText(), JsonOpts) ?? new List<StreamyDevice>())
                                    .Where(device => device.DeviceId != DeviceId).ToList();
                                DevicesChanged?.Invoke();
                            }
                            else if (GetStr(root, "id") == "play")
                            {
                                foreach (var request in value.EnumerateArray())
                                {
                                    token.ThrowIfCancellationRequested();
                                    var id = GetStr(request, "id");
                                    var url = GetStr(request, "url");
                                    if (string.IsNullOrEmpty(id) || OpenPlayOnUrlAsync == null) continue;
                                    if (!opened.Contains(id))
                                    {
                                        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != "https") continue;
                                        await OpenPlayOnUrlAsync(url);
                                        opened.Add(id);
                                    }
                                    token.ThrowIfCancellationRequested();
                                    await RpcAsync("play:done", new { id });
                                }
                            }
                        }
                    }
                }
                catch (OperationCanceledException) { return; }
                catch { /* Reconnect with fresh authentication and retry unacknowledged requests. */ }
                if (token.IsCancellationRequested) return;
                _otherDevices = new List<StreamyDevice>();
                DevicesChanged?.Invoke();
                try { await Task.Delay(3000, token); }
                catch (OperationCanceledException) { return; }
            }
        }
    }
}

using System;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Interop;
using Microsoft.Win32;

namespace Streamy
{
    public partial class App : Application
    {
        private const string MutexName = "Local\\StreamyWindowsSingleInstanceMutex";
        private const string PipeName = "StreamyWindowsSingleInstancePipe";

        private Mutex _mutex;
        private CancellationTokenSource _pipeCts;
        private MainWindow _mainWindow;

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        internal static void EnableDarkTitleBar(Window window)
        {
            window.SourceInitialized += (s, e) =>
            {
                var hwnd = new WindowInteropHelper(window).Handle;
                if (hwnd == IntPtr.Zero) return;
                int dark = 1;
                if (DwmSetWindowAttribute(hwnd, 20, ref dark, sizeof(int)) != 0)
                {
                    DwmSetWindowAttribute(hwnd, 19, ref dark, sizeof(int));
                }
            };
        }

        protected override void OnStartup(StartupEventArgs e)
        {
            base.OnStartup(e);

            bool createdNew;
            _mutex = new Mutex(true, MutexName, out createdNew);
            if (!createdNew)
            {
                ForwardArgsToPrimaryInstance(e.Args);
                Shutdown();
                return;
            }

            RegisterProtocol();

            _mainWindow = new MainWindow(e.Args);
            MainWindow = _mainWindow;
            _mainWindow.Show();

            _pipeCts = new CancellationTokenSource();
            _ = ListenForSecondaryInstancesAsync(_pipeCts.Token);
        }

        protected override void OnExit(ExitEventArgs e)
        {
            try { _pipeCts?.Cancel(); } catch { }
            try { _mutex?.ReleaseMutex(); _mutex?.Dispose(); } catch { }
            base.OnExit(e);
        }

        private static void RegisterProtocol()
        {
            try
            {
                var exe = System.Reflection.Assembly.GetExecutingAssembly().Location;
                using var root = Registry.CurrentUser.CreateSubKey(@"Software\Classes\streamy");
                if (root == null) return;
                root.SetValue(string.Empty, "URL:Streamy");
                root.SetValue("URL Protocol", string.Empty);
                using (var iconKey = root.CreateSubKey("DefaultIcon"))
                {
                    iconKey?.SetValue(string.Empty, "\"" + exe + "\",0");
                }
                using (var cmdKey = root.CreateSubKey(@"shell\open\command"))
                {
                    cmdKey?.SetValue(string.Empty, "\"" + exe + "\" \"%1\"");
                }
            }
            catch { }
        }

        private static void ForwardArgsToPrimaryInstance(string[] args)
        {
            try
            {
                using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
                client.Connect(1500);
                var payload = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(args ?? Array.Empty<string>()));
                client.Write(payload, 0, payload.Length);
                client.Flush();
            }
            catch { }
        }

        private async Task ListenForSecondaryInstancesAsync(CancellationToken token)
        {
            while (!token.IsCancellationRequested)
            {
                try
                {
                    using var server = new NamedPipeServerStream(PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
                    await server.WaitForConnectionAsync(token);
                    using var reader = new StreamReader(server, Encoding.UTF8);
                    var json = await reader.ReadToEndAsync();
                    var args = JsonSerializer.Deserialize<string[]>(json) ?? Array.Empty<string>();
                    Dispatcher.Invoke(() => _mainWindow?.HandleIncomingArgs(args));
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    try { await Task.Delay(250, token); } catch { break; }
                }
            }
        }
    }
}

using System;
using System.Drawing;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Win32;

namespace Streamy
{
    internal static class Program
    {
        private const string MutexName = "Local\\StreamyWindowsSingleInstanceMutex";
        private const string PipeName = "StreamyWindowsSingleInstancePipe";

        public static Icon AppIcon { get; private set; }

        [DllImport("dwmapi.dll")]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        public static void EnableDarkTitleBar(Form form)
        {
            form.HandleCreated += (s, e) =>
            {
                int dark = 1;
                // 20 = DWMWA_USE_IMMERSIVE_DARK_MODE (Win 10 2004+ / Win 11), 19 = older Win 10 builds.
                if (DwmSetWindowAttribute(form.Handle, 20, ref dark, sizeof(int)) != 0)
                {
                    DwmSetWindowAttribute(form.Handle, 19, ref dark, sizeof(int));
                }
            };
        }

        [STAThread]
        private static void Main(string[] args)
        {
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            bool createdNew;
            using var mutex = new Mutex(true, MutexName, out createdNew);
            if (!createdNew)
            {
                ForwardArgsToPrimaryInstance(args);
                return;
            }

            try
            {
                AppIcon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            }
            catch { }

            RegisterProtocol();

            var mainForm = new MainForm(args);
            using var cts = new CancellationTokenSource();
            _ = ListenForSecondaryInstancesAsync(mainForm, cts.Token);

            Application.Run(mainForm);
            cts.Cancel();
        }

        private static void RegisterProtocol()
        {
            try
            {
                var exe = Application.ExecutablePath;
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
            catch
            {
                // Ignore registry errors in restricted environments.
            }
        }

        private static void ForwardArgsToPrimaryInstance(string[] args)
        {
            try
            {
                using var client = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
                client.Connect(1500);
                var payload = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(args));
                client.Write(payload, 0, payload.Length);
                client.Flush();
            }
            catch { }
        }

        private static async Task ListenForSecondaryInstancesAsync(MainForm form, CancellationToken token)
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
                    form.HandleIncomingArgs(args);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch
                {
                    await Task.Delay(250, token);
                }
            }
        }
    }
}

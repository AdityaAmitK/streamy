using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;

namespace Streamy
{
    public partial class MainWindow
    {
        private void AttachPlayOn(FrameworkElement element, string title, string url)
            => AttachPlayOn(element, device => SendPlayOnAsync(title, url, device));

        private void AttachPlayOn(FrameworkElement element, Func<StreamyDevice, Task> send)
        {
            var menu = element.ContextMenu ?? new ContextMenu();
            element.ContextMenu = menu;
            var playOn = new MenuItem { Header = "Play On", Visibility = Visibility.Collapsed };
            menu.Items.Add(playOn);
            menu.Opened += (s, e) => PopulatePlayOn(playOn, send);
        }

        private void PopulatePlayOn(MenuItem menu, Func<StreamyDevice, Task> send)
        {
            menu.Items.Clear();
            var devices = _backend.OtherDevices;
            menu.Visibility = devices.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
            foreach (var device in devices)
            {
                var choice = new MenuItem { Header = device.Name + " (" + device.Platform + ")" };
                choice.Click += async (s, e) =>
                {
                    try { await send(device); }
                    catch (Exception error) { MessageBox.Show(this, error.Message, "Play On"); }
                };
                menu.Items.Add(choice);
            }
        }

        private Button MakePlayOnButton(Func<StreamyDevice, Task> send)
        {
            var button = new Button
            {
                Content = "Play On",
                Style = (Style)FindResource("SecondaryButton"),
                MinHeight = 36,
                Margin = new Thickness(0, 0, 8, 8),
                Visibility = _backend.OtherDevices.Count == 0 ? Visibility.Collapsed : Visibility.Visible,
            };
            // Keep visible detail actions current without retaining closed detail views.
            Action changed = () => Dispatcher.BeginInvoke(new Action(() =>
                button.Visibility = _backend.OtherDevices.Count == 0 ? Visibility.Collapsed : Visibility.Visible));
            button.Loaded += (s, e) => { _backend.DevicesChanged += changed; changed(); };
            button.Unloaded += (s, e) => _backend.DevicesChanged -= changed;
            button.Click += (s, e) =>
            {
                var root = new MenuItem();
                PopulatePlayOn(root, send);
                var menu = new ContextMenu { PlacementTarget = button };
                while (root.Items.Count > 0)
                {
                    var item = root.Items[0];
                    root.Items.RemoveAt(0);
                    menu.Items.Add(item);
                }
                button.ContextMenu = menu;
                menu.IsOpen = menu.Items.Count > 0;
            };
            return button;
        }

        internal Task SendPlayOnAsync(string title, string url, StreamyDevice target)
            => _backend.SendPlayOnAsync(title, url, target);

        internal async Task ResolveAndPlayOnAsync(CatalogItem title, StreamyDevice target, string preferredService = null)
        {
            var links = await _backend.FetchWatchLinksAsync(title.MediaType, title.TmdbId, _region);
            var link = links.OrderBy(x => preferredService == null || x.ServiceId == preferredService ? 0 : 1)
                .ThenBy(x => x.Priority).FirstOrDefault();
            var url = link?.Url;
            if (string.IsNullOrEmpty(url))
            {
                var available = await _backend.FetchAvailableServicesAsync(title, _region);
                var service = Routes.FindSourceById(preferredService ?? title.ServiceId) ?? available.FirstOrDefault()
                    ?? VisibleSources().FirstOrDefault();
                if (service == null) throw new InvalidOperationException("No streaming service available.");
                url = ServiceSearchUrl(service.Id, title.Title);
            }
            await SendPlayOnAsync(title.Title, url, target);
        }

        private static string ServiceSearchUrl(string service, string title)
        {
            var query = Uri.EscapeDataString(title ?? string.Empty);
            switch (service)
            {
                case "netflix": return "https://www.netflix.com/search?q=" + query;
                case "primevideo": return "https://www.primevideo.com/search/ref=atv_nb_sug?phrase=" + query;
                case "jiohotstar": return "https://www.hotstar.com/in/search?q=" + query;
                case "sonyliv": return "https://www.sonyliv.com/search?q=" + query;
                case "zee5": return "https://www.zee5.com/search?q=" + query;
                case "fancode": return "https://www.fancode.com/search?q=" + query;
                default: return "https://www.youtube.com/results?search_query=" + query;
            }
        }
    }
}

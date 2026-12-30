using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace MyDrive;

internal sealed record IrohNearbyDevice(string Id, string Name, string Network);
internal sealed record IrohPairRequest(string Id, string Peer, string Name, bool Incoming, string Status)
{
    public string DeviceId => Peer.Replace("-", "").Replace(":", "");
    public string Detail => Incoming ? $"Verify Iroh ID ending in {DeviceId[^6..]}" : Status switch
    {
        "Pending" => "Waiting for approval",
        "Declined" => "Request declined",
        "Cancelling" => "Cancelling request",
        _ => "Sending when device is reachable"
    };
}

internal sealed class IrohClient
{
    private readonly SemaphoreSlim gate = new(1, 1);
    private Process? engine;
    private string folder = "";
    internal string Username { get; private set; } = "";
    internal string UsernameName { get; private set; } = "";
    internal IrohNearbyDevice[] Nearby { get; private set; } = [];
    internal IrohPairRequest[] PairRequests { get; private set; } = [];
    internal string Id { get; private set; } = "";
    internal bool Hosting { get; private set; }
    internal int Holding { get; private set; }
    internal int RecoveryCount { get; private set; }
    internal string[] Relays { get; private set; } = [];

    private void Close()
    {
        var child = engine;
        engine = null;
        if (child == null) return;
        try { child.StandardInput.Close(); } catch (IOException) { }
        if (!child.WaitForExit(3000)) child.Kill();
        child.Dispose();
    }

    internal async Task Stop()
    {
        await gate.WaitAsync().ConfigureAwait(false);
        try { await Task.Run(Close).ConfigureAwait(false); }
        finally { gate.Release(); }
    }

    internal async Task<JsonElement> Call(string downloads, object command, CancellationToken token = default)
    {
        await gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            if (engine is not { HasExited: false } || folder != downloads)
            {
                await Task.Run(Close).ConfigureAwait(false);
                var start = new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "mydrive-core.exe"))
                {
                    CreateNoWindow = true, UseShellExecute = false, RedirectStandardInput = true,
                    RedirectStandardOutput = true, StandardInputEncoding = new UTF8Encoding(false),
                    StandardOutputEncoding = Encoding.UTF8
                };
                start.ArgumentList.Add("--iroh-engine");
                start.ArgumentList.Add(Path.Combine(CoreBridge.DataDir, "Iroh"));
                start.ArgumentList.Add(downloads);
                engine = Process.Start(start) ?? throw new IOException("Could not start Iroh.");
                folder = downloads;
            }
            JsonElement reply;
            try
            {
                await engine.StandardInput.WriteLineAsync(JsonSerializer.Serialize(command)).ConfigureAwait(false);
                var line = await engine.StandardOutput.ReadLineAsync(token).ConfigureAwait(false);
                reply = JsonSerializer.Deserialize<JsonElement>(line ?? throw new IOException("Iroh stopped unexpectedly."));
            }
            catch { Close(); throw; }
            if (!reply.GetProperty("ok").GetBoolean()) throw new IOException(reply.GetProperty("error").GetString());
            if (reply.TryGetProperty("pair_requests", out var pairing))
            {
                PairRequests = pairing.EnumerateArray().Select(item => new IrohPairRequest(
                    item.GetProperty("id").GetString()!, item.GetProperty("peer").GetString()!,
                    item.GetProperty("name").GetString()!, item.GetProperty("direction").GetString() == "Incoming",
                    item.GetProperty("status").GetString()!)).ToArray();
            }
            return reply;
        }
        finally { gate.Release(); }
    }

    internal async Task<BlipSnapshot> Poll(string downloads, CancellationToken token)
    {
        var data = await Call(downloads, new { action = "poll" }, token).ConfigureAwait(false);
        Id = data.GetProperty("status").GetProperty("iroh_id").GetString()!;
        Hosting = data.GetProperty("host").GetBoolean();
        Username = data.GetProperty("username").GetString() ?? "";
        UsernameName = data.TryGetProperty("username_name", out var name) ? name.GetString() ?? "" : "";
        Nearby = data.TryGetProperty("nearby", out var devices)
            ? devices.EnumerateArray().Select(item => new IrohNearbyDevice(item.GetProperty("id").GetString()!,
                item.GetProperty("name").GetString()!, item.GetProperty("network").GetString()!)).ToArray()
            : [];
        Holding = data.GetProperty("holding").GetInt32();
        RecoveryCount = data.TryGetProperty("recovery_count", out var count) ? count.GetInt32() : 0;
        Relays = data.GetProperty("relays").Deserialize<string[]>() ?? [];
        return new(data.GetProperty("status").Deserialize<BlipStatus>()!,
            data.GetProperty("devices").Deserialize<List<BlipDevice>>()!,
            data.GetProperty("transfers").Deserialize<List<BlipTransfer>>()!, []);
    }
}

public sealed partial class MainWindow
{
    private readonly IrohClient iroh = new();
    // Each transport keeps its own receiver and approval history even when the other tab is visible.
    private sealed class TransferSession(bool isIroh)
    {
        public readonly bool IsIroh = isIroh;
        public string Tab => IsIroh ? "iroh" : "transfers";
        public Preferences Policy => IsIroh ? Preferences.Current.IrohPermissions ??= new() : Preferences.Current;
        public BlipSnapshot? Snapshot;
        public string Failure = "", Signature = "", NamingOwner = "";
        public int Refreshing;
        public readonly BlipNoticeTracker Notices = new();
        public readonly Dictionary<string, string> ClipboardPending = new(StringComparer.OrdinalIgnoreCase);
        public readonly System.Collections.Concurrent.ConcurrentDictionary<string, byte> Accepted = new();
        private BlipLinkOpener? links;
        public BlipLinkOpener Links => System.Threading.LazyInitializer.EnsureInitialized(ref links,
            () => new(Path.Combine(CoreBridge.DataDir, IsIroh ? "Iroh" : "Blip", "opened-links.json")));
    }

    private readonly TransferSession blipSession = new(false), irohSession = new(true);
    private volatile bool IrohMode = true;
    private TransferSession SelectedSession => IrohMode ? irohSession : blipSession;
    private bool IsTransferView => currentView is "iroh" or "transfers";
    private Preferences TransferPolicy => SelectedSession.Policy;
    private Task<JsonElement> IrohCall(object command, CancellationToken token = default) =>
        iroh.Call(blip.DownloadsDirectory, command, token);

    private async Task<bool> AcceptTransfer(TransferSession session, string id, CancellationToken token, bool manual = false)
    {
        if (!session.IsIroh) return await blip.AcceptAsync(id, token, manual: manual).ConfigureAwait(false);
        var status = session.Snapshot?.Status ?? throw new IOException("Iroh is not ready.");
        await IrohCall(new { action = "accept", id, owner = status.UserId + ":" + status.DeviceId }, token).ConfigureAwait(false);
        return true;
    }

    private async Task ManageIrohUsername(bool managing = false)
    {
        if (!IrohMode || blipSnapshot?.Status.Authenticated != true) return;
        var owner = BlipOwner;
        var panel = new StackPanel { Spacing = 8 };
        var handle = new TextBox { Header = "Username", PlaceholderText = "@username", MaxLength = 25 };
        var label = new TextBox { Header = "Device name", PlaceholderText = Environment.MachineName, MaxLength = 70 };
        var result = QuickText("", 12);
        result.TextWrapping = TextWrapping.Wrap;
        var devices = new StackPanel { Spacing = 4 };
        handle.TextChanged += (_, _) =>
        {
            result.Text = "";
            devices.Children.Clear();
        };
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var publishing = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var dialog = new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = managing ? "Manage username" : "Add device", CloseButtonText = "Done",
            Content = new ScrollViewer { Content = panel, MaxHeight = compact ? 235 : 425 }
        };
        string published = iroh.Username;
        handle.Text = published.Length == 0 ? "" : "@" + published;
        label.Text = iroh.UsernameName.Length == 0 ? Environment.MachineName : iroh.UsernameName;
        if (published.Length > 0) result.Text = "Published as @" + published;

        bool working = false;
        async Task Change(Func<Task> operation)
        {
            if (!IrohMode || owner != BlipOwner || working) return;
            var previous = result.Text;
            working = true;
            panel.IsHitTestVisible = false;
            result.Text = "Working...";
            try
            {
                await operation();
                if (result.Text == "Working...") result.Text = previous;
            }
            catch (Exception error) { result.Text = error.Message; }
            finally { working = false; panel.IsHitTestVisible = true; }
        }

        Task<JsonElement> Command(string action, string? id = null) =>
            IrohCall(new { action, owner,
                handle = action is "username.allow" or "username.revoke" or "username.hide" ? published : handle.Text,
                name = label.Text, id });
        controls.Children.Add(QuickButton("Find", () => _ = Change(async () =>
        {
            var query = handle.Text;
            var reply = await Command("username.lookup");
            if (query != handle.Text) return;
            devices.Children.Clear();
            foreach (var entry in reply.GetProperty("devices").EnumerateArray())
            {
                var id = entry.GetProperty("id").GetString()!;
                var name = entry.GetProperty("name").GetString()!;
                var button = QuickButton($"{name} \u00B7 {id[^6..]}", () => _ = Change(async () =>
                {
                    var request = await IrohCall(new { action = "pair.request", owner, name, id });
                    result.Text = request.TryGetProperty("paired", out var paired) && paired.GetBoolean()
                        ? "Already paired." : "Pairing request queued.";
                }));
                devices.Children.Add(button);
            }
            bool ownPublication = reply.TryGetProperty("published_here", out var here) && here.GetBoolean();
            result.Text = devices.Children.Count == 0
                ? (ownPublication ? "Only this device is published." : "No devices found.")
                : "";
        })));
        Button? hide = null;
        var publish = QuickButton("Publish this device", () => _ = Change(async () =>
        {
            var reply = await Command("username.publish");
            published = reply.GetProperty("handle").GetString()!;
            handle.Text = "@" + published;
            label.Text = reply.GetProperty("name").GetString() ?? label.Text;
            if (hide != null) hide.IsEnabled = true;
            result.Text = "Published as " + handle.Text;
        }));
        ToolTipService.SetToolTip(publish, "People who know this username can see the published device name.");
        publishing.Children.Add(publish);
        hide = QuickButton("Hide", () => _ = Change(async () =>
        {
            await Command("username.hide");
            published = "";
            if (hide != null) hide.IsEnabled = false;
            result.Text = "Hidden.";
        }));
        hide.IsEnabled = published.Length > 0;
        publishing.Children.Add(hide);
        var paired = new ComboBox { Header = "Share username with", PlaceholderText = "Choose device" };
        foreach (var device in blipSnapshot?.Devices ?? [])
            paired.Items.Add(new ComboBoxItem { Content = device.Name, Tag = device.Peer.Replace("-", "").Replace(":", "") });
        var grants = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        void Grant(string action) => _ = Change(async () =>
        {
            if (paired.SelectedItem is not ComboBoxItem { Tag: string id }) throw new IOException("Choose a paired device.");
            await Command(action, id);
            result.Text = action == "username.allow" ? "Allowed. Publish from that device." : "Removed from this username.";
        });
        grants.Children.Add(QuickButton("Allow", () => Grant("username.allow")));
        grants.Children.Add(QuickButton("Remove", () => Grant("username.revoke")));
        panel.Children.Add(handle);
        panel.Children.Add(controls);
        panel.Children.Add(result);
        panel.Children.Add(devices);
        var settings = new StackPanel { Spacing = 6 };
        settings.Children.Add(label);
        settings.Children.Add(publishing);
        if (managing && paired.Items.Count > 0)
        {
            settings.Children.Add(paired);
            settings.Children.Add(grants);
        }
        panel.Children.Add(settings);
        bool byId = false;
        if (!managing) panel.Children.Add(QuickButton("Pair by ID instead", () => { byId = true; dialog.Hide(); }));
        await ShowDialog(dialog);
        if (byId && IrohMode && owner == BlipOwner) { await ManageIroh(); return; }
        await RefreshBlip();
        Render();
    }

    private void RenderIrohNearby()
    {
        var queued = iroh.PairRequests.Where(request => !request.Incoming).Select(request => request.DeviceId).ToHashSet();
        var nearby = iroh.Nearby.Where(device => !queued.Contains(device.Id)).ToArray();
        if (nearby.Length == 0) return;
        page.Children.Add(QuickText("Nearby", 12, true));
        foreach (var device in nearby)
        {
            var row = new Grid { ColumnSpacing = 5 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var name = QuickText($"{device.Name} ({device.Network})", 12);
            name.VerticalAlignment = VerticalAlignment.Center;
            ToolTipService.SetToolTip(name, device.Name);
            row.Children.Add(name);
            var pair = QuickButton("Pair", () => _ = PairNearbyIroh(device));
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(pair, "Pair " + device.Name);
            Grid.SetColumn(pair, 1);
            row.Children.Add(pair);
            page.Children.Add(row);
        }
    }

    private async Task PairNearbyIroh(IrohNearbyDevice device)
    {
        if (!IrohMode || modalDepth > 0 || busy) return;
        var owner = BlipOwner;
        var confirm = new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = "Pair with " + device.Name, PrimaryButtonText = "Send request",
            CloseButtonText = "Cancel", Content = Text($"Verify ID ending in {device.Id[^6..]} on the other device.", 12)
        };
        if (await ShowDialog(confirm) != ContentDialogResult.Primary || !IrohMode || owner != BlipOwner) return;
        try
        {
            await IrohCall(new { action = "pair.request", owner, id = device.Id, name = device.Name });
            await RefreshBlip();
            if (IrohMode && owner == BlipOwner) Render();
        }
        catch (Exception error) { Error(error); }
    }

    private HashSet<string> notifiedIrohRequests = new(StringComparer.Ordinal);

    private void NotifyIrohPairRequests()
    {
        var incoming = iroh.PairRequests.Where(request => request.Incoming).Select(request => request.Id).ToHashSet();
        var hasNew = notifiedIrohRequests.Count == 0 && incoming.Count > 0;
        notifiedIrohRequests = incoming;
        if (!hasNew || quitting || (IrohMode && AppWindow.IsVisible && currentView == "iroh")) return;
        tray?.ShowBalloon("myDrive: Iroh pairing request", "Review the request in myDrive.", () =>
        {
            if (quitting || busy || modalDepth != 0) return;
            NavigateQuick("iroh");
            if (!AppWindow.IsVisible) SetMode(true);
        });
    }

    private void RenderIrohPairRequests()
    {
        if (iroh.PairRequests.Length == 0) return;
        page.Children.Add(QuickText("Pairing requests", 12, true));
        foreach (var request in iroh.PairRequests)
        {
            var card = new StackPanel { Spacing = 3 };
            card.Children.Add(QuickText(request.Name, 12, true));
            var detail = QuickText(request.Detail, 11);
            ToolTipService.SetToolTip(detail, request.DeviceId);
            card.Children.Add(detail);
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            if (request.Incoming)
            {
                buttons.Children.Add(QuickButton("Decline", () => _ = AnswerIrohPair(request, "decline")));
                buttons.Children.Add(QuickButton("Accept", () => _ = AnswerIrohPair(request, "accept")));
            }
            else if (request.Status != "Cancelling")
            {
                buttons.Children.Add(QuickButton(request.Status == "Declined" ? "Dismiss" : "Cancel",
                    () => _ = AnswerIrohPair(request, "cancel")));
            }
            card.Children.Add(buttons);
            page.Children.Add(card);
        }
    }

    private async Task AnswerIrohPair(IrohPairRequest request, string action)
    {
        if (busy || !IrohMode) return;
        var owner = BlipOwner;
        await Run("Pairing request", async token =>
        {
            await IrohCall(new { action = "pair." + action, id = request.Id, peer = request.Peer, owner }, token);
            await RefreshBlip();
        });
        if (IrohMode && owner == BlipOwner) Render();
    }

    private async Task ManageIroh()
    {
        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(QuickText("Exchange IDs on both devices. Verify them before pairing.", 12));
        var code = new TextBox { Header = "This device", Text = iroh.Id, IsReadOnly = true, TextWrapping = TextWrapping.Wrap };
        panel.Children.Add(code);
        panel.Children.Add(QuickButton("Copy ID", () => {
            var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
            data.SetText(code.Text);
            Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
        }));
        var name = new TextBox { Header = "Device name for manual pairing", MaxLength = 70 };
        var id = new TextBox { Header = "Other device ID", MaxLength = 128 };
        panel.Children.Add(name);
        panel.Children.Add(id);
        var host = new CheckBox { Content = "Store offline transfers for paired devices", IsChecked = iroh.Hosting };
        panel.Children.Add(host);
        panel.Children.Add(QuickText("Trusted relays can read stored files. Pair all three devices and trust the same relay at both ends. Relays are tried in the order enabled.", 12));
        var choices = new List<(BlipDevice device, CheckBox relay, CheckBox forget)>();
        foreach (var device in blipSnapshot?.Devices ?? [])
        {
            var key = device.Peer.Replace("-", "").Replace(":", "");
            panel.Children.Add(QuickText(device.Name + "  " + key[..8] + "..." + key[^8..], 12, true));
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
            int priority = Array.IndexOf(iroh.Relays, device.Peer);
            var relay = new CheckBox { Content = priority < 0 ? "Trust as relay" : $"Relay {priority + 1}", IsChecked = priority >= 0 };
            var forget = new CheckBox { Content = "Forget" };
            row.Children.Add(relay); row.Children.Add(forget); panel.Children.Add(row);
            choices.Add((device, relay, forget));
        }
        var dialog = new ContentDialog { XamlRoot = root.XamlRoot, Title = "Iroh devices", Content = new ScrollViewer { Content = panel, MaxHeight = compact ? 235 : 420 },
            PrimaryButtonText = "Save", CloseButtonText = "Cancel" };
        if (await ShowDialog(dialog) != ContentDialogResult.Primary || !IrohMode) return;
        try
        {
            if (name.Text.Length + id.Text.Length > 0)
                await IrohCall(new { action = "pair", name = name.Text, id = id.Text });
            if (host.IsChecked != iroh.Hosting)
                await IrohCall(new { action = "host", enabled = host.IsChecked == true });
            foreach (var (device, relay, forget) in choices)
            {
                var key = device.Peer.Replace("-", "").Replace(":", "");
                if (forget.IsChecked == true)
                {
                    await IrohCall(new { action = "forget", id = key });
                    recentRecipients.RemoveAll(r => r.peer == device.Peer);
                    lock (blipPolicyGate)
                    {
                        TransferPolicy.BlipAutoReceivePeers.Remove(device.Peer);
                        TransferPolicy.BlipAutoOpenPeers.Remove(device.Peer);
                        TransferPolicy.BlipAutoClipboardPeers.Remove(device.Peer);
                        Preferences.Save();
                    }
                }
                else if (relay.IsChecked != iroh.Relays.Contains(device.Peer))
                    await IrohCall(new { action = "relay", id = key, enabled = relay.IsChecked == true });
            }
            await RefreshBlip();
            Render();
        }
        catch (Exception error) { Error(error); }
    }
}

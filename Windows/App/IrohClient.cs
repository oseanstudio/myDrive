using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace MyDrive;

internal sealed class IrohClient
{
    private readonly SemaphoreSlim gate = new(1, 1);
    private Process? engine;
    private string folder = "";
    internal string Id { get; private set; } = "";
    internal bool Hosting { get; private set; }
    internal int Holding { get; private set; }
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
            return reply;
        }
        finally { gate.Release(); }
    }

    internal async Task<BlipSnapshot> Poll(string downloads, CancellationToken token)
    {
        var data = await Call(downloads, new { action = "poll" }, token).ConfigureAwait(false);
        Id = data.GetProperty("status").GetProperty("iroh_id").GetString()!;
        Hosting = data.GetProperty("host").GetBoolean();
        Holding = data.GetProperty("holding").GetInt32();
        Relays = data.GetProperty("relays").Deserialize<string[]>() ?? [];
        return new(data.GetProperty("status").Deserialize<BlipStatus>()!,
            data.GetProperty("devices").Deserialize<List<BlipDevice>>()!,
            data.GetProperty("transfers").Deserialize<List<BlipTransfer>>()!, []);
    }
}

public sealed partial class MainWindow
{
    private readonly IrohClient iroh = new();
    private bool IrohMode => !diagnosticMode && Preferences.Current.UseIroh;
    private Preferences TransferPolicy => IrohMode ? Preferences.Current.IrohPermissions ??= new() : Preferences.Current;
    private Task<JsonElement> IrohCall(object command, CancellationToken token = default) =>
        iroh.Call(blip.DownloadsDirectory, command, token);

    private async Task<bool> AcceptTransfer(string id, CancellationToken token, bool manual = false)
    {
        if (!IrohMode) return await blip.AcceptAsync(id, token, manual: manual).ConfigureAwait(false);
        await IrohCall(new { action = "accept", id, owner = BlipOwner }, token).ConfigureAwait(false);
        return true;
    }

    private bool switchingTransport;
    private async Task SwitchTransport()
    {
        if (busy || diagnosticMode || switchingTransport) return;
        if (blipSnapshot?.Transfers.Any(t => t.Status == "Active") == true)
        {
            Info("Transfer in progress", "Finish the current transfer before switching.");
            return;
        }
        switchingTransport = true;
        recipientLookup?.Cancel();
        while (Interlocked.CompareExchange(ref blipRefreshing, 1, 0) != 0) await Task.Delay(50);
        try
        {
            if (IrohMode) await iroh.Stop();
            else await Task.WhenAll(blip.StopAsync(), standby.StopAsync());
            Preferences.Current.UseIroh = !IrohMode;
            Preferences.Save();
            if (incomingBlipTransfer != null) ResolveIncomingNotice(incomingBlipTransfer.Id);
            blipSnapshot = null;
            blipRelayQueued = [];
            waitingPhoneLinks = standbyWaiting = 0;
            blipFailure = "";
            nextDesktopBlipAttempt = 0;
            LinkOpener.ResetSession();
        }
        catch (Exception error) { Error(error); }
        finally { switchingTransport = false; Volatile.Write(ref blipRefreshing, 0); }
        await RefreshBlip();
        Render();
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
        var name = new TextBox { Header = "Device name", MaxLength = 70 };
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

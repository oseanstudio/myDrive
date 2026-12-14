using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using System.Diagnostics;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace MyDrive;
public sealed partial class MainWindow
{
    private readonly BlipService blip = new(BlipService.BundleDirectory, BlipService.DefaultRuntimeDirectory,
        Preferences.Current.BlipAlternateProfile ? Path.Combine(CoreBridge.DataDir, "Blip", "alternate") : Path.Combine(CoreBridge.DataDir, "Blip"));
    private System.Threading.Timer? blipTimer;
    private readonly BlipPhoneHandoff phoneHandoff = new(Path.Combine(CoreBridge.DataDir, "Blip", "phone-links"));
    private int waitingPhoneLinks;
    private int standbyWaiting;
    private long retryStandby;
    private readonly BlipService standby = new(BlipService.BundleDirectory, BlipService.DefaultRuntimeDirectory,
        Path.Combine(CoreBridge.DataDir, "Blip", "standby"));

    private async Task UpdateStandby(BlipStatus status)
    {
        var prefs = Preferences.Current;
        if (!status.Authenticated || !prefs.BlipRelayEnabled ||
            !status.UserId.Equals(prefs.BlipAutoOpenAccount, StringComparison.OrdinalIgnoreCase) ||
            !File.Exists(Path.Combine(standby.ProfileDirectory, "route.json")))
        {
            if (standby.IsRunning && !managingRelay) await standby.StopAsync().ConfigureAwait(false);
            standbyWaiting = 0;
            return;
        }
        if (Environment.TickCount64 < retryStandby) return;
        try
        {
            if (!standby.IsRunning) await standby.StartAsync().ConfigureAwait(false);
            string input = System.Text.Json.JsonSerializer.Serialize(new {
                primary = status.UserId + ":" + status.DeviceId, approved = prefs.BlipAutoReceivePeers
            });
            var result = await standby.CommandAsync("standby", input: input).ConfigureAwait(false);
            standbyWaiting = result.GetProperty("waiting").GetInt32();
        }
        catch (Exception)
        {
            blipFailure = "The standby receiver is unavailable. Queued transfers are kept.";
            retryStandby = Environment.TickCount64 + 15000;
        }
    }
    private BlipLinkOpener? blipLinks;
    private BlipLinkOpener LinkOpener => System.Threading.LazyInitializer.EnsureInitialized(ref blipLinks, () => new(Path.Combine(CoreBridge.DataDir, "Blip", "opened-links.json")));
    private BlipSnapshot? blipSnapshot;
    private string blipFailure = "", blipSignature = "";
    private int blipRefreshing;
    private volatile bool blipViewVisible;
    private long nextDesktopBlipAttempt;
    private long nextBlipNamePublish;
    private string blipNamingOwner = "";
    private readonly HashSet<string> cancellingBlipSends = new();
    private BlipSendingItem? preparingBlipSend;
    private readonly BlipNoticeTracker blipNotices=new();
    private readonly Dictionary<string, string> blipClipboardPending = new(StringComparer.OrdinalIgnoreCase);

    private bool CanAutoCopy(BlipStatus status, BlipTransfer transfer)
    {
        lock (blipPolicyGate)
            return BlipTrustPolicy.Allowed(status, Preferences.Current.BlipAutoOpenAccount,
                Preferences.Current.BlipAutoClipboardPeers, transfer);
    }
    private BlipSenderCatalog? blipSenderCatalog;
    private BlipSenderCatalog SenderCatalog=>System.Threading.LazyInitializer.EnsureInitialized(ref blipSenderCatalog,()=>new(Path.Combine(CoreBridge.DataDir,"Blip","sender-catalog.json")));
    private BlipIncomingWindow? blipIncomingWindow;
    private readonly object blipPolicyGate=new();
    private readonly System.Collections.Concurrent.ConcurrentDictionary<string,byte> blipAutoAccepted = new();
    private BlipReceiveLedger? blipReceiveLedger;
    private BlipReceiveLedger ReceiveLedger => System.Threading.LazyInitializer.EnsureInitialized(ref blipReceiveLedger,()=>new(Path.Combine(CoreBridge.DataDir,"Blip","auto-receive-claims.json")));
    private bool AllowedLinkSender(BlipTransfer transfer) {lock(blipPolicyGate){return blipSnapshot != null && BlipTrustPolicy.Allowed(blipSnapshot.Status,Preferences.Current.BlipAutoOpenAccount,Preferences.Current.BlipAutoOpenPeers,transfer);}}
    private bool ShouldAutoReceive(BlipStatus status,BlipTransfer transfer) {lock(blipPolicyGate){return BlipTrustPolicy.AutoReceive(status,Preferences.Current.BlipAutoOpenAccount,Preferences.Current.BlipAutoOpenPeers,Preferences.Current.BlipAutoReceivePeers,transfer,Preferences.Current.BlipAutoOpenLinks);}}
    private bool? blipFixtureRunning;
    private readonly Dictionary<string, string> blipSentNames = new();
    private bool BlipRunning => blipFixtureRunning ?? blip.IsRunning;
    private bool BlipDesktop => diagnosticMode ? blipSnapshot?.Status.DesktopSession == true : blip.UsesDesktopSession;
    private void UpdateBlipView() => blipViewVisible = currentView == "transfers" && AppWindow.IsVisible;
    private void StartBlipRefresh()
    {
        if (File.Exists(Path.Combine(CoreBridge.DataDir, "blip-download-settings.json")))
            _ = LoadBlipDownloadSettings();
        // Network polling and browser dispatch must not depend on a visible XAML window.
        blipTimer = new System.Threading.Timer(async _ =>
        {
            if (diagnosticMode || quitting) return;
            await RefreshBlip(false).ConfigureAwait(false);
        }, null, TimeSpan.Zero, TimeSpan.FromSeconds(2));
        Closed += (_, _) => {blipTimer?.Dispose();blipIncomingWindow?.Stop(); _ = standby.StopAsync();};
    }
    private async Task RefreshBlip(bool fullSnapshot = true)
    {
        if (!fullSnapshot && !blip.IsRunning &&
            (!Preferences.Current.BlipAutoConnectDesktop || Environment.TickCount64 < Interlocked.Read(ref nextDesktopBlipAttempt))) return;
        if (diagnosticMode || quitting || Interlocked.CompareExchange(ref blipRefreshing, 1, 0) != 0) return;
        try
        {
            // Attach to the already running app through local IPC; never sign in or start it here.
            if (!blip.IsRunning && Preferences.Current.BlipAutoConnectDesktop && !busy && modalDepth == 0
                && Environment.TickCount64 >= Interlocked.Read(ref nextDesktopBlipAttempt) && blip.DesktopAvailable)
            {
                Interlocked.Exchange(ref nextDesktopBlipAttempt, Environment.TickCount64 + 30_000);
                using var attachTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                if (Preferences.Current.BlipSeparateProfile)
                    await blip.StartAsync(attachTimeout.Token).ConfigureAwait(false);
                else
                    await blip.UseDesktopAsync(attachTimeout.Token).ConfigureAwait(false);
                blipSnapshot = null; LinkOpener.ResetSession();
            }
            if (blip.IsRunning)
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                var freshSnapshot=await blip.PollAsync(timeout.Token).ConfigureAwait(false);
                blipFailure="";
                var owner = freshSnapshot.Status.UserId + ":" + freshSnapshot.Status.DeviceId;
                if (blipNamingOwner != owner) { blipNamingOwner = owner; nextBlipNamePublish = 0; blipClipboardPending.Clear(); }
                if (freshSnapshot.Status.Authenticated && freshSnapshot.Status.CurrentDeviceNamed != true &&
                    Environment.TickCount64 >= nextBlipNamePublish)
                {
                    nextBlipNamePublish = Environment.TickCount64 + 300_000;
                    using var nameTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
                    try
                    {
                        await blip.PublishNameAsync(owner, nameTimeout.Token).ConfigureAwait(false);
                        if (freshSnapshot.Status.CurrentDeviceNamed is null) nextBlipNamePublish = long.MaxValue;
                    }
                    catch (Exception error) when (error is IOException or OperationCanceledException or System.Text.Json.JsonException) { }
                }
                try { await UpdateRelay(freshSnapshot, timeout.Token).ConfigureAwait(false); }
                catch (Exception) { blipFailure = "A relay action needs attention. Stored files are kept."; }
                freshSnapshot = freshSnapshot with { Transfers = freshSnapshot.Transfers
                    .Where(t => !IsRelayPacket(t) || !SameBlipAccount(t.Peer, freshSnapshot.Status.UserId))
                    .Concat(relayReceived.Values).ToList() };
                if (blipSnapshot is { } prior && prior.Status.UserId == freshSnapshot.Status.UserId &&
                    prior.Status.DeviceId == freshSnapshot.Status.DeviceId)
                {
                    ILookup<string, BlipTransfer>? known = null;
                    foreach (var transfer in freshSnapshot.Transfers.Where(t => t.Direction == "Incoming" && t.HasError && (!t.HasByteTotal || t.ItemNames.Count == 0)))
                    {
                        known ??= prior.Transfers.Where(t => t.Direction == "Incoming").ToLookup(t => t.Id);
                        if (known[transfer.Id].FirstOrDefault(t => t.Peer == transfer.Peer) is not { } before) continue;
                        if (!transfer.HasByteTotal) transfer.TotalBytes = before.TotalBytes;
                        if (transfer.ItemNames.Count == 0) transfer.ItemNames = before.ItemNames;
                    }
                }
                var approved=Preferences.Current.BlipAutoOpenAccount.Equals(freshSnapshot.Status.UserId,StringComparison.OrdinalIgnoreCase)?Preferences.Current.BlipAutoOpenPeers.Concat(Preferences.Current.BlipAutoReceivePeers).Concat(Preferences.Current.BlipAutoClipboardPeers):Array.Empty<string>();
                blipSnapshot=freshSnapshot with {Devices=SenderCatalog.Merge(freshSnapshot.Status,freshSnapshot.Devices,freshSnapshot.Transfers,approved)};
                var snapshot=blipSnapshot;
                var notices=blipNotices.Update(snapshot.Status,snapshot.Transfers);
                if (notices.Count > 0 || Volatile.Read(ref incomingBlipTransfer) != null) DispatcherQueue.TryEnqueue(()=>{
                    foreach(var transfer in notices)UpdateIncomingBlip(transfer,true);
                    if(snapshot.Transfers.FirstOrDefault(t=>t.Id==incomingBlipTransfer?.Id) is {} current)UpdateIncomingBlip(current,false);
                });
                foreach (var transfer in snapshot.Transfers)
                {
                    if (!blipClipboardPending.TryGetValue(transfer.Id, out var acceptedPeer) ||
                        !acceptedPeer.Equals(transfer.Peer, StringComparison.OrdinalIgnoreCase)) continue;
                    if (transfer.HasError || transfer.Status == "Cancelled" || !CanAutoCopy(snapshot.Status, transfer))
                    {
                        blipClipboardPending.Remove(transfer.Id);
                        continue;
                    }
                    if (transfer.Direction != "Incoming" || !transfer.ConfirmedComplete || transfer.ReceivedItems.Count == 0) continue;
                    blipClipboardPending.Remove(transfer.Id);
                    DispatcherQueue.TryEnqueue(async () =>
                    {
                        try
                        {
                            await BlipReceivedActions.CopyAutomatically(transfer, () => !quitting &&
                                owner.Equals(BlipOwner, StringComparison.OrdinalIgnoreCase) && CanAutoCopy(snapshot.Status, transfer));
                        }
                        catch (Exception error) { ShowIncomingFailure(transfer.Id, "Could not copy to clipboard. " + error.Message); }
                    });
                }
                var pending = snapshot.Transfers.Where(t=>t.AwaitingAcceptance).ToList();
                foreach(var id in blipAutoAccepted.Keys.Where(id=>!pending.Any(t=>t.Id==id)))blipAutoAccepted.TryRemove(id,out _);
                foreach(var request in pending)
                    if ((snapshot.Status.DesktopSession || snapshot.Status.NativeAutoAcceptDisabled) &&
                        ShouldAutoReceive(snapshot.Status,request) && !blipAutoAccepted.ContainsKey(request.Id) && ReceiveLedger.TryClaim(snapshot.Status.UserId,request.Id) && blipAutoAccepted.TryAdd(request.Id,0)) {

                        try
                        {
                            if (await blip.AcceptAsync(request.Id,timeout.Token).ConfigureAwait(false) && CanAutoCopy(snapshot.Status, request))
                                blipClipboardPending[request.Id] = request.Peer;
                        }
                        catch(Exception error){
                            blipAutoAccepted.TryRemove(request.Id,out _);
                            blipFailure=error.Message;
                            DispatcherQueue.TryEnqueue(()=>{UpdateIncomingBlip(request,true);ShowIncomingFailure(request.Id,error.Message);});
                        }
                    }
                var prefs = Preferences.Current;
                var route = prefs.BlipPhoneRoute;
                bool forwarding = prefs.BlipPhoneHandoffEnabled && route?.Approved(snapshot.Status, prefs) == true;
                await LinkOpener.ProcessAsync(snapshot.Status, snapshot.Transfers, prefs.BlipAutoOpenLinks,
                    AllowedLinkSender, forwarding ? route : null, phoneHandoff, DismissOpenedLink).ConfigureAwait(false);
                waitingPhoneLinks = 0;
                if (route != null && route.Owner.Equals(owner, StringComparison.OrdinalIgnoreCase))
                {
                    try
                    {
                        waitingPhoneLinks = await phoneHandoff.Tick(freshSnapshot, route, forwarding, async (id, path) =>
                        {
                            if (prefs.BlipPhoneRoute == route && prefs.BlipPhoneHandoffEnabled && route.Approved(snapshot.Status, prefs))
                                await blip.SendAsync(route.Target, [path], timeout.Token, id, owner).ConfigureAwait(false);
                        }).ConfigureAwait(false);
                    }
                    catch (Exception) { blipFailure = "Link handoff is waiting. Check Blip and the destination device."; }
                }
                await UpdateStandby(snapshot.Status).ConfigureAwait(false);
                if(LinkOpener.LastError.Length>0)blipFailure=LinkOpener.LastError;
            }
            else blipFailure = blip.LastError;
        }
        catch (Exception e)
        {
            blipFailure = e.Message;
            if (blip.UsesDesktopSession)
            {
                // Drop only our IPC attachment. A later attachment gets a fresh history baseline.
                await blip.StopAsync().ConfigureAwait(false); blipSnapshot = null; LinkOpener.ResetSession();
                Interlocked.Exchange(ref nextDesktopBlipAttempt, Environment.TickCount64 + 30_000);
            }
        }
        finally
        {
            Volatile.Write(ref blipRefreshing, 0);
            if (blipViewVisible)
            {
                var snapshot = blipSnapshot;
                string signature = System.Text.Json.JsonSerializer.Serialize(new {
                    running = BlipRunning, blipFailure, status = snapshot?.Status, devices = snapshot?.Devices, people = snapshot?.People,
                    transfers = snapshot?.Transfers.Where(t => t.IsLive || t.Direction == "Incoming" && t.HasError), blipRelayWaiting, blipRelayQueued, waitingPhoneLinks, standbyWaiting,
                });
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (quitting || !blipViewVisible || modalDepth != 0 || signature == blipSignature) return;
                    // A live roster update must not replace the field during email entry.
                    // The next background check redraws once the field loses focus.
                    if (recentOwner == BlipOwner && recipientInput?.FocusState is FocusState.Keyboard or FocusState.Pointer)
                        return;
                    blipSignature = signature;
                    Render();
                });
            }
        }
    }
    private async Task ReceiveFromBlipNotice(BlipTransfer transfer) {
        if(diagnosticMode||!transfer.AwaitingAcceptance||!blipAutoAccepted.TryAdd(transfer.Id,0))return;
        var account = blipSnapshot?.Status.UserId ?? "";
        ShowIncomingFailure(transfer.Id, null);
        UpdateIncomingBlip(transfer,false);
        try{using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(15));await blip.AcceptAsync(transfer.Id,timeout.Token,manual:true);ReceiveLedger.TryClaim(account,transfer.Id);}
        catch(Exception error){blipAutoAccepted.TryRemove(transfer.Id,out _);ShowIncomingFailure(transfer.Id, error.Message);}
        await RefreshBlip();
    }
    private void RenderBlip()
    {
        if (!compact) Heading(SendViewName, "");
        bool running = BlipRunning, signedIn = blipSnapshot?.Status.Authenticated == true;
        var label = running ? signedIn ? "Checking automatic receiving" : "Sign in to send or receive" : Preferences.Current.BlipAutoConnectDesktop ? "Preparing background Blip" : "Blip is disconnected";
        if (!running || !signedIn || (!BlipDesktop && blipSnapshot?.Status.NativeAutoAcceptDisabled != true))
            page.Children.Add(QuickText(label, compact ? 12 : 16));
        if (!running) page.Children.Add(QuickButton("Connect…", () => _ = ChooseBlipConnection(), true));
        else if (!signedIn && !BlipDesktop)
            page.Children.Add(QuickButton(blipSnapshot?.Status.Registration == "CODE_SENT" ? "Enter code…" : "Connect Blip…", () => _ = ConnectBlip()));
        if (signedIn && standbyWaiting > 0)
            page.Children.Add(QuickText($"Transfers waiting for handoff: {standbyWaiting}", 12));
        if (signedIn && waitingPhoneLinks > 0)
            page.Children.Add(QuickText($"Links waiting for handoff: {waitingPhoneLinks}", 12));
        RenderBlipRecipients();
        if (!blip.RuntimeAvailable && !diagnosticMode) page.Children.Add(Card(Text("The myDrive Blip helper is missing. Reinstall myDrive.", 12)));
        string failure = blipFailure.Length > 0 ? blipFailure : blip.LastError;
        if (failure.Length > 0) page.Children.Add(Card(Text(failure, 12)));
        if (!running) page.Children.Add(Text(Preferences.Current.BlipSeparateProfile
            ? "Connect your Blip account directly in myDrive. The desktop Blip app is optional."
            : "Connect directly in myDrive or reuse the account in desktop Blip.", 12));
        if (running && BlipDesktop && !signedIn) page.Children.Add(Text("Sign in in the Blip desktop app, then refresh here.", 12));
        if (running && !signedIn && !BlipDesktop) page.Children.Add(Text("Use your Blip account to connect this computer as a separate device. Sign-in starts only when you choose Connect Blip.", 12));
        AddLiveBlipTransfers("Incoming");
    }

    private sealed record BlipSendingItem(BlipTransfer Transfer, bool Relay, bool Preparing = false);

    private List<BlipSendingItem> LiveBlipSends()
    {
        var live = (blipSnapshot?.Transfers ?? [])
            .Where(transfer => transfer.Direction == "Outgoing" && transfer.IsLive && !IsRelayPacket(transfer))
            .Select(transfer => new BlipSendingItem(transfer, false));
        if (preparingBlipSend is { } preparing) live = live.Append(preparing);
        return live.Concat(blipRelayQueued.Select(item => new BlipSendingItem(new BlipTransfer
        {
            Id = item.id, Peer = item.peer, ItemNames = [item.label], Direction = "Outgoing", Status = "QueuedForRelay",
        }, true))).DistinctBy(item => item.Transfer.Id).ToList();
    }

    private Button CancelBlipSendingItems(string name, IReadOnlyList<BlipSendingItem> items)
    {
        void Stop(BlipSendingItem item)
        {
            if (item.Preparing) operation?.Cancel();
            else _ = CancelBlipSend(item.Transfer, item.Relay);
        }

        if (items.Count == 1)
        {
            var item = items[0];
            var cancel = QuickIcon("\uE711", "Cancel sending to " + name,
                () => Stop(item));
            cancel.IsEnabled = !cancellingBlipSends.Contains(item.Transfer.Id);
            return cancel;
        }
        var multiple = QuickIcon("\uE711", "Cancel sends to " + name, () => { });
        var menu = new MenuFlyout();
        foreach (var item in items)
        {
            var entry = new MenuFlyoutItem
            {
                Text = "Cancel " + (item.Transfer.ItemNames.FirstOrDefault() ?? "transfer"),
                IsEnabled = !cancellingBlipSends.Contains(item.Transfer.Id),
            };
            entry.Click += (_, _) => Stop(item);
            menu.Items.Add(entry);
        }
        multiple.Flyout = menu;
        return multiple;
    }

    private void AddLiveBlipTransfers(string direction)
    {
        var incoming = blipSnapshot?.Transfers.Where(t => t.Direction == direction && t.Id != incomingBlipTransfer?.Id &&
            (t.IsLive || !t.Dismissed && t.HasError)).ToList() ?? [];
        var transfers = incoming.Where(t => t.IsLive).Concat(incoming.Where(t => !t.IsLive)
            .OrderByDescending(t => t.UpdatedAt).Take(3)).ToList();
        if (transfers is { Count: > 0 })
        {
            // ListView virtualizes rows and keeps the compact window at the existing fixed size.
            var list = new ListView { SelectionMode = ListViewSelectionMode.None, MaxHeight = compact ? 215 : 480, HorizontalAlignment = HorizontalAlignment.Stretch };
            foreach (var transfer in transfers) list.Items.Add(BlipTransferRow(transfer));
            page.Children.Add(list);
        }
    }
    private void RenderBlipSettings()
    {
        var settings = new StackPanel { Spacing = 4 };
        settings.Children.Add(QuickText("Blip", 13, true));
        AddBlipDownloadSetting(settings);
        var autoOpen = new CheckBox { Content = "Open approved senders’ links automatically",
            IsChecked = Preferences.Current.BlipAutoOpenLinks };
        autoOpen.Click += (_, _) =>
        {
            if (diagnosticMode) return;
            Preferences.Current.BlipAutoOpenLinks = autoOpen.IsChecked == true;
            Preferences.Save();
            LinkOpener.ResetSession();
        };
        settings.Children.Add(autoOpen);
        var background = new CheckBox { Content = "Keep Blip available in the background",
            IsChecked = Preferences.Current.BlipAutoConnectDesktop };
        background.Click += (_, _) =>
        {
            if (diagnosticMode) return;
            Preferences.Current.BlipAutoConnectDesktop = background.IsChecked == true;
            Preferences.Save();
            Interlocked.Exchange(ref nextDesktopBlipAttempt, 0);
            if (background.IsChecked == true) _ = RefreshBlip();
        };
        settings.Children.Add(background);
        var senders = QuickButton("Sender permissions…", () => _ = ChooseLinkSenders());
        senders.IsEnabled = blipSnapshot?.Status.Authenticated == true;
        settings.Children.Add(senders);
        var manage = QuickButton(File.Exists(Path.Combine(standby.ProfileDirectory,"route.json")) ? "Manage handoff…" : "Set up handoff…", () => _ = RelayManager());
        manage.IsEnabled=senders.IsEnabled;
        settings.Children.Add(manage);
        if (BlipRunning)
            settings.Children.Add(QuickButton(BlipDesktop ? "Disconnect Blip" : "Stop Blip", () => _ = StopBlip()));
        else
            settings.Children.Add(QuickButton("Add Blip engine…", () => _ = ImportBlipEngine()));
        page.Children.Add(settings);
    }

    private UIElement BlipTransferRow(BlipTransfer transfer, bool queuedRelay = false)
    {
        var row = new Grid { ColumnSpacing = 6, MinHeight = 44, Padding = new Thickness(0, 3, 0, 3) };
        row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) }); row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        string peer = BlipPeerCaption(transfer.Peer);
        bool outgoing = transfer.Direction == "Outgoing";
        string title = outgoing ? blipSentNames.GetValueOrDefault(transfer.Id,
            transfer.ItemNames.FirstOrDefault() ?? "Outgoing transfer") : peer;
        var detail = new StackPanel { Spacing = 2 };
        detail.Children.Add(QuickText(title, 13, true));
        detail.Children.Add(QuickText((outgoing ? peer + " · " : "") + (queuedRelay ? "Queued for relay" : transfer.ProgressLabel) +
            (BlipRunning ? "" : " · last known"), 12));
        if (!outgoing)
        {
            var progress = new ProgressBar { Height = 5 };
            AutomationProperties.SetName(progress, "Incoming transfer progress");
            var bytes = new TextBlock { FontSize = 11, TextWrapping = TextWrapping.Wrap };
            BlipIncomingCard.ConfigureProgress(transfer, progress, bytes, blipAutoAccepted.ContainsKey(transfer.Id) && transfer.AwaitingAcceptance);
            detail.Children.Add(progress);
            detail.Children.Add(bytes);
            if (transfer.HasError)
                detail.Children.Add(new TextBlock { Text = transfer.FailureLabel, FontSize = 11, TextWrapping = TextWrapping.Wrap });
        }
        row.Children.Add(detail);
        ToolTipService.SetToolTip(row, title + "\n" + transfer.Id + "\n" + transfer.Peer); AutomationProperties.SetName(row, title + ", " + transfer.StateLabel);
        if (transfer.AwaitingAcceptance && blipAutoAccepted.ContainsKey(transfer.Id))
        {
            var receiving=QuickText("Receiving…",12);Grid.SetColumn(receiving,1);row.Children.Add(receiving);
        }
        else if (transfer.AwaitingAcceptance)
        {
            var accept = QuickButton("Receive", () => _ = AcceptBlip(transfer)); accept.IsEnabled = BlipRunning && blipSnapshot?.Status.Authenticated == true && !busy; Grid.SetColumn(accept, 1); row.Children.Add(accept);
        }
        else if (outgoing)
        {
            bool cancelling = cancellingBlipSends.Contains(transfer.Id);
            var stop = QuickButton(cancelling ? "Cancelling…" : "Cancel", () => _ = CancelBlipSend(transfer, queuedRelay));
            stop.IsEnabled = !cancelling && BlipRunning && BlipOwner.Length > 0;
            AutomationProperties.SetName(stop, "Cancel send of " + title);
            Grid.SetColumn(stop, 1);
            row.Children.Add(stop);
        }
        return row;
    }

    private async Task CancelBlipSend(BlipTransfer transfer, bool queuedRelay)
    {
        var owner = BlipOwner;
        if (diagnosticMode || owner.Length == 0 || !cancellingBlipSends.Add(transfer.Id)) return;
        Render();
        try
        {
            if (queuedRelay)
            {
                await CoreBridge.Call(new { action = "relay.cancel", data_dir = CoreBridge.DataDir,
                    payload = new { @self = owner, id = transfer.Id } });
                if (BlipOwner == owner)
                    blipRelayQueued = blipRelayQueued.Where(item => item.id != transfer.Id).ToList();
                Interlocked.Exchange(ref nextRelayDiscovery, 0);
            }
            else await blip.CancelSendAsync(owner, transfer.Id);
        }
        catch (Exception error) { if (owner == BlipOwner) Error(error); }
        finally
        {
            cancellingBlipSends.Remove(transfer.Id);
            await RefreshBlip();
            if (currentView == "transfers") Render();
        }
    }
    private (ContentDialog Dialog, RadioButton Desktop) BlipConnectionDialog()
    {
        var desktop = new RadioButton { Content = "Use this computer's Blip account", IsChecked = true, GroupName = "BlipConnection" };
        var separate = new RadioButton { Content = "Sign in directly in myDrive", GroupName = "BlipConnection" };
        var content = new StackPanel { Spacing = 6 };
        content.Children.Add(desktop); content.Children.Add(Text("Reuse your existing sign-in and device. myDrive keeps receiving available when Blip is closed.", 12));
        content.Children.Add(separate); content.Children.Add(Text("Use an email code to connect without opening the Blip desktop app.", 12));
        return (new ContentDialog { XamlRoot = root.XamlRoot, Title = "Connect Blip", Content = new ScrollViewer { Content = content, MaxHeight = compact ? 220 : 400 }, PrimaryButtonText = "Connect", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close }, desktop);
    }
    private async Task ChooseBlipConnection()
    {
        if (busy || diagnosticMode) return;
        var (dialog, desktop) = BlipConnectionDialog();
        if (await ShowDialog(dialog) != ContentDialogResult.Primary) return;
        if (desktop.IsChecked == true)
        { await Run("Connect to existing Blip device", async token => { blipSnapshot = null; LinkOpener.ResetSession(); await blip.UseDesktopAsync(token); Preferences.Current.BlipSeparateProfile = false; Preferences.Current.BlipAutoConnectDesktop = true; Preferences.Save(); await RefreshBlip(); }); Render(); }
        else await StartBlip();
    }
    private async Task ImportBlipEngine()
    {
        if (busy || diagnosticMode || blip.IsRunning) return;
        var picker = new FileOpenPicker { CommitButtonText = "Add engine" };
        InitializeWithWindow.Initialize(picker, hwnd);
        picker.FileTypeFilter.Add(".dll");
        var selected = await Modal(async () => await picker.PickSingleFileAsync());
        if (selected is null) return;
        await Run("Add Blip engine", async token =>
        {
            await blip.ImportEngineAsync(selected.Path, token);
            Interlocked.Exchange(ref nextDesktopBlipAttempt, 0);
        });
        await RefreshBlip();
    }
    private async Task ChooseLinkSenders(BlipDevice? sender = null)
    {
        if(busy||blipSnapshot?.Status.Authenticated!=true)return;
        if(!diagnosticMode)await RefreshBlip();
        var snapshot=blipSnapshot;if(snapshot?.Status.Authenticated!=true)return;
        var account=snapshot.Status.UserId;bool same=Preferences.Current.BlipAutoOpenAccount.Equals(account,StringComparison.OrdinalIgnoreCase);
        var content=new StackPanel{Spacing=7,MaxWidth=compact?274:460};
        var handoff = new ToggleSwitch { Header = "Automatic handoff", IsOn = same && Preferences.Current.BlipRelayEnabled };
        if (sender == null)
        {
            content.Children.Add(handoff);
            content.Children.Add(Text(File.Exists(Path.Combine(standby.ProfileDirectory, "route.json"))
                ? "Hold approved transfers for the other computer while it is offline. Turn off to pause forwarding."
                : "Relay myDrive sends between your devices with Receive files enabled. Turning this off pauses forwarding.", 11));
        }
        var choices=new List<(string Peer,ToggleMenuFlyoutItem Files,ToggleMenuFlyoutItem Links,ToggleMenuFlyoutItem Copy,TextBox Name,string Initial)>();
        var approvedPeers = same ? Preferences.Current.BlipAutoOpenPeers.Concat(Preferences.Current.BlipAutoReceivePeers)
            .Concat(Preferences.Current.BlipAutoClipboardPeers).ToHashSet(StringComparer.OrdinalIgnoreCase) : new HashSet<string>();
        var candidates = BlipTrustPolicy.ExactPeer(sender?.Peer) ? snapshot.Devices.Append(sender!) : snapshot.Devices;
        var devices = candidates.Where(d => BlipTrustPolicy.ExactPeer(d.Peer) &&
                !d.Peer.Equals(account + ":" + snapshot.Status.DeviceId, StringComparison.OrdinalIgnoreCase) &&
                (sender != null || (!d.History && !IsRecipientArchived(BlipOwner, d.Peer)) || approvedPeers.Contains(d.Peer)
                    || snapshot.Transfers.Any(t => t.Direction == "Incoming" && t.IsLive && t.Peer.Equals(d.Peer, StringComparison.OrdinalIgnoreCase))) &&
                (sender == null || (sender.IsPerson
                    ? d.Account.Equals(sender.Account, StringComparison.OrdinalIgnoreCase)
                    : d.Peer.Equals(sender.Peer, StringComparison.OrdinalIgnoreCase))))
            .DistinctBy(d => d.Peer, StringComparer.OrdinalIgnoreCase).ToList();
        var savedRoute = Preferences.Current.BlipPhoneRoute;
        if (savedRoute?.Owner != BlipOwner) savedRoute = null;
        ComboBox DevicePicker(string prompt, string? selected, Func<BlipDevice, bool> eligible)
        {
            var picker = new ComboBox { PlaceholderText = prompt, HorizontalAlignment = HorizontalAlignment.Stretch };
            AutomationProperties.SetName(picker, prompt);
            foreach (var device in devices.Where(d => eligible(d) || d.Peer == selected))
            {
                var item = new ComboBoxItem { Content = BlipDeviceName(device) + " (" + device.Peer[^6..] + ")", Tag = device.Peer };
                picker.Items.Add(item);
                if (device.Peer == selected) picker.SelectedItem = item;
            }
            return picker;
        }
        var source = DevicePicker("From phone", savedRoute?.Source, d => d.Kind is "Phone" or "Tablet");
        var target = DevicePicker("To computer", savedRoute?.Target, d => d.CanRelay);
        var forward = new CheckBox { Content = "Forward phone links", IsChecked = savedRoute != null && Preferences.Current.BlipPhoneHandoffEnabled };
        if (sender == null)
        {
            var fields = new StackPanel { Spacing = 4 };
            fields.Children.Add(forward);
            fields.Children.Add(source);
            fields.Children.Add(target);
            fields.Children.Add(Text("Send links to this PC in Blip. Enable Receive files for both devices. Files and mixed transfers stay here.", 11));
            content.Children.Add(new Expander { Header = "Phone link handoff", Content = fields,
                HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch });
        }
        foreach (var device in devices.OrderBy(d => d.History).ThenBy(d => d.ContactName).ThenBy(BlipDeviceName))
        {
            string name = BlipDeviceName(device);
            if (name is "Desktop" or "Laptop" or "Phone" or "Tablet" or "Device" or "Previous device" or "")
                name = device.HasRegisteredName && device.Name != name ? device.Name : "Unnamed " + device.Peer[^6..];
            var person = BlipPersonName(device, device.Account);
            string Caption(string value) => string.IsNullOrWhiteSpace(person) || person.Equals(value, StringComparison.OrdinalIgnoreCase)
                ? value : person + " \u00b7 " + value;
            var row = new Grid { ColumnSpacing = 3 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var title = QuickText(Caption(name), 12, true);
            title.VerticalAlignment = VerticalAlignment.Center;
            title.TextTrimming = TextTrimming.CharacterEllipsis;
            ToolTipService.SetToolTip(title, Caption(name) + "\n" + BlipDeviceDetail(device) + " \u00b7 " + device.Peer[^6..]);
            row.Children.Add(title);
            var label = new TextBox { Text = name, FontSize = 12, MinWidth = 0, MinHeight = 28,
                Padding = new Thickness(4), MaxLength = 80, Visibility = Visibility.Collapsed };
            AutomationProperties.SetName(label, "Device name for " + name);
            row.Children.Add(label);
            var rename = QuickIcon("\uE70F", "Rename " + name, () =>
            {
                title.Visibility = Visibility.Collapsed;
                label.Visibility = Visibility.Visible;
                label.Focus(FocusState.Programmatic);
                label.SelectAll();
            });
            Grid.SetColumn(rename, 1);
            row.Children.Add(rename);
            var menu = new MenuFlyout();
            ToggleMenuFlyoutItem Rule(string text, List<string> peers)
            {
                var item = new ToggleMenuFlyoutItem { Text = text, IsChecked = same && peers.Contains(device.Peer, StringComparer.OrdinalIgnoreCase) };
                menu.Items.Add(item);
                return item;
            }
            var files = Rule("Receive files", Preferences.Current.BlipAutoReceivePeers);
            var links = Rule("Open links", Preferences.Current.BlipAutoOpenPeers);
            var copy = Rule("Copy to clipboard", Preferences.Current.BlipAutoClipboardPeers);
            var actions = new Button { Flyout = menu, FontSize = 11, Padding = new Thickness(6, 3, 6, 3), MinWidth = 0 };
            void Summary()
            {
                var count = menu.Items.OfType<ToggleMenuFlyoutItem>().Count(item => item.IsChecked);
                actions.Content = count == 0 ? "Ask \u25be" : $"{count} on \u25be";
                AutomationProperties.SetName(actions, $"Permissions for {Caption(name)}, {count} enabled");
            }
            Summary();
            menu.Closed += (_, _) => Summary();
            Grid.SetColumn(actions, 2);
            row.Children.Add(actions);
            content.Children.Add(row);
            choices.Add((device.Peer, files, links, copy, label, name));
        }
        if(choices.Count==0)content.Children.Add(Text("No senders available yet.",12));
        var dialog=new ContentDialog{XamlRoot=root.XamlRoot,Title=sender == null ? "Sender permissions" : BlipDeviceCaption(sender),Content=new ScrollViewer{Content=content,MaxHeight=compact?235:440},PrimaryButtonText="Save",CloseButtonText="Cancel",DefaultButton=ContentDialogButton.Close};
        if(await ShowDialog(dialog)!=ContentDialogResult.Primary||diagnosticMode||BlipOwner !=
            (account + ":" + snapshot.Status.DeviceId).ToLowerInvariant())return;
        lock(blipPolicyGate) {
            var reviewed = choices.Select(choice => choice.Peer).ToHashSet(StringComparer.OrdinalIgnoreCase);
            List<string> Merge(IEnumerable<string> previous, IEnumerable<string> selected) =>
                (same ? previous.Where(peer => !reviewed.Contains(peer)) : Enumerable.Empty<string>()).Concat(selected).ToList();
            if (sender == null)
            {
                if (source.SelectedItem is ComboBoxItem { Tag: string from } && target.SelectedItem is ComboBoxItem { Tag: string to })
                    Preferences.Current.BlipPhoneRoute = new(BlipOwner, from, to);
                Preferences.Current.BlipPhoneHandoffEnabled = forward.IsChecked == true && source.SelectedItem != null && target.SelectedItem != null;
            }
            Preferences.Current.BlipRelayEnabled = handoff.IsOn;
            Interlocked.Exchange(ref nextRelayDiscovery, 0);
            Preferences.Current.BlipAutoOpenAccount=account;
            Preferences.Current.BlipAutoOpenPeers=Merge(Preferences.Current.BlipAutoOpenPeers, choices.Where(c=>c.Links.IsChecked==true).Select(c=>c.Peer));
            Preferences.Current.BlipAutoReceivePeers=Merge(Preferences.Current.BlipAutoReceivePeers, choices.Where(c=>c.Files.IsChecked==true).Select(c=>c.Peer));
            Preferences.Current.BlipAutoClipboardPeers=Merge(Preferences.Current.BlipAutoClipboardPeers, choices.Where(c=>c.Copy.IsChecked==true).Select(c=>c.Peer));
            Preferences.Save();
        }
        foreach (var choice in choices.Where(c => c.Name.Text != c.Initial))
            if (devices.Find(d => d.Peer == choice.Peer) is { } device)
                SaveBlipDeviceName(account, device, choice.Name.Text);
        await RefreshBlip();
    }
    private async Task StartBlip()
    {
        if (busy || diagnosticMode) return;
        await Run("Start Blip engine", async token => { blipSnapshot = null; LinkOpener.ResetSession(); await blip.StartAsync(token); Preferences.Current.BlipSeparateProfile = true; Preferences.Current.BlipAutoConnectDesktop = true; Preferences.Save(); await RefreshBlip(); }); Render();
    }
    private async Task StopBlip()
    {
        await standby.StopAsync();
        if (busy || diagnosticMode) return;
        if (BlipDesktop) { Preferences.Current.BlipAutoConnectDesktop = false; Preferences.Save(); LinkOpener.ResetSession(); await Run("Disconnect desktop Blip", async _ => { await blip.StopAsync(); blipSnapshot = null; }); Render(); return; }
        var dialog = new ContentDialog { XamlRoot = root.XamlRoot, Title = "Stop Blip?", Content = Text("Ongoing transfers may pause. Received files stay on this computer. Syncthing and the separate Blip desktop app keep running."), PrimaryButtonText = "Stop Blip", CloseButtonText = "Keep running", DefaultButton = ContentDialogButton.Close };
        if (await ShowDialog(dialog) != ContentDialogResult.Primary) return;
        Preferences.Current.BlipAutoConnectDesktop = false;
        Preferences.Save();
        LinkOpener.ResetSession(); await Run("Stop Blip engine", async _ => await blip.StopAsync()); Render();
    }
    private void OpenBlipDownloads()
    {
        if (Directory.Exists(blip.DownloadsDirectory)) OpenPath(blip.DownloadsDirectory);
        else Info("No received files", "Start Blip to create a separate downloads folder for this computer.");
    }
    private async Task ConnectBlip()
    {
        if (busy || diagnosticMode) return;
        if (blipSnapshot?.Status.Registration != "CODE_SENT")
        {
            var email = new TextBox { Header = "Blip account email", PlaceholderText = "you@example.com" };
            var content = new StackPanel { Spacing = 10 }; content.Children.Add(email); content.Children.Add(Text("Request a Blip sign-in code for this computer. Your existing Blip devices remain separate.", 12));
            var dialog = new ContentDialog { XamlRoot = root.XamlRoot, Title = "Connect Blip", Content = content, PrimaryButtonText = "Send sign-in code", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
            dialog.Opened += (_, _) => email.Focus(FocusState.Programmatic);
            if (await ShowDialog(dialog) != ContentDialogResult.Primary) return;
            bool sent = false; await Run("Request Blip sign-in code", async token => { await blip.LoginAsync(email.Text.Trim(), token); sent = true; });
            if (!sent) return;
        }
        var code = new PasswordBox { Header = "Sign-in code", PlaceholderText = "Code from your email" };
        var verify = new ContentDialog { XamlRoot = root.XamlRoot, Title = "Verify Blip", Content = code, PrimaryButtonText = "Connect", CloseButtonText = "Later", DefaultButton = ContentDialogButton.Close };
        verify.Opened += (_, _) => code.Focus(FocusState.Programmatic);
        if (await ShowDialog(verify) != ContentDialogResult.Primary) { await RefreshBlip(); return; }
        string value = code.Password.Trim(); code.Password = "";
        await Run("Verify Blip account", async token => { await blip.VerifyAsync(value, token); await RefreshBlip(); }); Render();
    }
    private async Task PasteAndSendBlip() {
        if(busy||modalDepth>0||diagnosticMode)return;
        if(blipSnapshot?.Status.Authenticated!=true){currentView="transfers";SetMode(true);Info("Connect Blip first","Open desktop Blip, then try Paste and send again.");return;}
        BlipClipboardPayload? payload=null;bool attempted=false;
        try {payload=await BlipClipboard.ReadAsync();await ShowBlipSend(payload.Paths,payload.Description,()=>attempted=true);}
        catch(Exception error){Error(error);}
        finally {if(!attempted)payload?.Discard();}
    }
    private async Task ShowBlipSend(List<string>? initialPaths=null,string? initialDescription=null,Action? sendingStarted=null)
    {
        if (busy || modalDepth > 0 || blipSnapshot?.Status.Authenticated != true) return;
        var content = new StackPanel { Spacing = 4 };
        string localPeer = blipSnapshot.Status.UserId + ":" + blipSnapshot.Status.DeviceId;
        var devices = blipSnapshot.Devices.Where(d => !d.History && !d.Peer.Equals(localPeer, StringComparison.OrdinalIgnoreCase)
                && !IsRecipientArchived(BlipOwner, d.Peer))
            .OrderBy(d => d.ContactName, StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(d => d.DisplayName, StringComparer.CurrentCultureIgnoreCase).ToList();
        var paths = initialPaths ?? new List<string>();
        var recipients = new ListView { SelectionMode = ListViewSelectionMode.None, MaxHeight = compact ? 172 : 280 };
        AutomationProperties.SetName(recipients, "Recipient devices");
        var selected = QuickText(initialDescription ?? "", 12);
        selected.Visibility = paths.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        content.Children.Add(selected);
        var dialog = new ContentDialog { XamlRoot = root.XamlRoot, Title = "Send with Blip", Content = content,
            CloseButtonText = "Cancel" };
        BlipDevice? clickedPeer = null;
        bool pasteClipboard = false;
        void SelectDevice(BlipDevice device, bool paste)
        {
            if (clickedPeer != null || nativePickerDepth > 0) return;
            clickedPeer = device;
            pasteClipboard = paste;
            dialog.Hide();
        }
        Grid DestinationRow(BlipDevice device, bool grouped)
        {
            var title = QuickText(BlipGroupDeviceCaption(device, grouped), 13);
            var send = FlatBlipButton(QuickButton("", () => SelectDevice(device, paste: false)));
            var detail = BlipDeviceDetail(device, title.Text);
            send.Content = BlipDestinationLabel(title, detail);
            send.MinHeight = 36;
            send.HorizontalAlignment = HorizontalAlignment.Stretch;
            send.HorizontalContentAlignment = HorizontalAlignment.Left;
            send.Tag = device;
            var paste = FlatBlipButton(BlipPasteButton(title.Text + ", " + detail,
                () => SelectDevice(device, paste: true)));
            var rename = BlipRecipientOptions(BlipDeviceName(device) + ", " + detail, edit: () =>
                EditRecipientName(dialog, content, localPeer, device, title, send, paste, grouped));
            var row = new Grid { ColumnSpacing = 4 };
            row.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            row.Children.Add(send);
            Grid.SetColumn(paste, 1);
            row.Children.Add(paste);
            Grid.SetColumn(rename, 2);
            row.Children.Add(rename);
            AutomationProperties.SetName(send, "Send to " + title.Text + ", " + detail);
            ToolTipService.SetToolTip(send, title.Text + " · " + detail);
            return row;
        }
        void AddDestination(UIElement row)
        {
            recipients.Items.Add(new ListViewItem { Content = row, MinHeight = 30, Padding = new Thickness(1, 0, 1, 0),
                HorizontalContentAlignment = HorizontalAlignment.Stretch, IsTabStop = false });
        }
        foreach (var group in BlipDevice.GroupDestinations(devices, blipSnapshot.Status.UserId))
        {
            var first = group.First();
            var contact = group.Skip(1).Any() ? BlipPersonName(first, first.Account) : null;
            if (contact != null) AddDestination(QuickText(contact, 13, true));
            foreach (var device in group.OrderByDescending(d => d.Online == true))
                AddDestination(DestinationRow(device, grouped: contact != null));
        }
        if (devices.Count > 0) content.Children.Add(recipients);
        else content.Children.Add(Text("No other Blip devices are available.", 12));

        void SetPayload(List<string> value, string description)
        {
            paths = value;
            selected.Text = description;
            ToolTipService.SetToolTip(selected, description);
            selected.Visibility = Visibility.Visible;
        }
        if (devices.Count > 0 && initialPaths == null)
        {
            var choices = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            choices.Children.Add(QuickButton("Choose folder…", async () =>
            {
                var picker = new FolderPicker();
                InitializeWithWindow.Initialize(picker, detachedDialog == null ? hwnd : WindowNative.GetWindowHandle(detachedDialog));
                picker.FileTypeFilter.Add("*");
                var folder = await Modal(async () => await picker.PickSingleFolderAsync());
                if (folder != null) SetPayload(new() { folder.Path }, folder.Name);
            }));
            content.Children.Add(choices);
        }
        await ShowDialog(dialog, dismissMenu: true);
        if (clickedPeer is not { } peer || diagnosticMode) return;
        if (pasteClipboard) { await SendToBlipRecipient(localPeer.ToLowerInvariant(), peer, paste: true); return; }
        if (paths.Count == 0) { await SendToBlipRecipient(localPeer.ToLowerInvariant(), peer); return; }
        await DispatchBlipSend(peer, paths, localPeer, sendingStarted);
    }

    private async Task DispatchBlipSend(BlipDevice peer, List<string> paths, string localPeer, Action? sendingStarted = null)
    {
        if (blipSnapshot?.Status.Authenticated != true ||
            !string.Equals(localPeer, blipSnapshot.Status.UserId + ":" + blipSnapshot.Status.DeviceId, StringComparison.OrdinalIgnoreCase))
        {
            Info("Blip connection changed", "Open the device list again before sending.");
            return;
        }
        if (busy) return;
        sendingStarted?.Invoke();
        string label = paths.Count == 1 ? Path.GetFileName(paths[0]) : paths.Count + " files";
        preparingBlipSend = new(new BlipTransfer { Id = Guid.NewGuid().ToString(), Peer = peer.Peer, ItemNames = [label] },
            Relay: false, Preparing: true);
        try
        {
            await Run("Queue Blip transfer", async token =>
            {
                if (currentView == "transfers") RenderRecipientRows();
                if (!await TryQueueRelay(peer, paths, token))
                {
                    string id = await blip.SendAsync(peer.Peer, paths, token);
                    blipSentNames[id] = label;
                }
                preparingBlipSend = null;
                await UpdateRecentRecipients("remember", localPeer, peer);
                await RefreshBlip();
            });
        }
        finally
        {
            preparingBlipSend = null;
            Render();
        }
    }

    private void EditRecipientName(ContentDialog dialog, StackPanel recipients, string owner,
                                   BlipDevice device, TextBlock name, Button send, Button paste, bool grouped)
    {
        var input = new TextBox { Header = "Device name", Text = recentRecipients.Find(r =>
            r.peer.Equals(device.Peer, StringComparison.OrdinalIgnoreCase))?.nickname ?? device.Nickname,
            PlaceholderText = BlipDeviceName(device),
            MaxLength = 80 };
        var form = new StackPanel { Spacing = 8 };
        form.Children.Add(input);
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        controls.Children.Add(QuickButton("Save name", () =>
        {
            var status = blipSnapshot?.Status;
            if (status?.Authenticated != true || !owner.Equals(status.UserId + ":" + status.DeviceId, StringComparison.OrdinalIgnoreCase))
            {
                dialog.Hide();
                return;
            }
            try { SaveBlipDeviceName(status.UserId, device, input.Text); }
            catch (IOException error) { Error(error); return; }
            name.Text = BlipGroupDeviceCaption(device, grouped);
            if (send.Content is StackPanel label && label.Children[1] is TextBlock details)
                details.Text = BlipDeviceDetail(device, name.Text);
            AutomationProperties.SetName(send, "Send to " + name.Text);
            ToolTipService.SetToolTip(send, name.Text);
            AutomationProperties.SetName(paste, "Paste and send to " + name.Text);
            ToolTipService.SetToolTip(paste, "Paste and send to " + name.Text);
            dialog.Content = recipients;
        }, true));
        controls.Children.Add(QuickButton("Back", () => dialog.Content = recipients));
        form.Children.Add(controls);
        dialog.Content = form;
        input.Focus(FocusState.Programmatic);
    }

    private void SaveBlipDeviceName(string account, BlipDevice device, string name)
    {
        if (!diagnosticMode) SenderCatalog.SetNicknames(account, new[] { (device.Peer, name) });
        device.Nickname = new string(name.Trim().Where(c => !char.IsControl(c)).Take(80).ToArray());
        var index = recentOwner == BlipOwner ? recentRecipients.FindIndex(r =>
            r.peer.Equals(device.Peer, StringComparison.OrdinalIgnoreCase)) : -1;
        if (index >= 0)
        {
            recentRecipients[index] = recentRecipients[index] with { nickname = device.Nickname };
            _ = UpdateRecentRecipients("rename", BlipOwner, target: device.Peer, name: device.Nickname);
        }
    }

    private Task AcceptBlip(BlipTransfer transfer)=>ReceiveFromBlipNotice(transfer);
}

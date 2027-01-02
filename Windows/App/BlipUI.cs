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
            blipSession.Failure = "The standby receiver is unavailable. Queued transfers are kept.";
            retryStandby = Environment.TickCount64 + 15000;
        }
    }
    private BlipLinkOpener LinkOpener => SelectedSession.Links;
    private BlipSnapshot? blipSnapshot { get => SelectedSession.Snapshot; set => SelectedSession.Snapshot = value; }
    private string blipFailure { get => SelectedSession.Failure; set => SelectedSession.Failure = value; }
    private volatile bool blipViewVisible;
    private long nextDesktopBlipAttempt;
    private long nextBlipNamePublish;
    private readonly HashSet<string> cancellingBlipSends = new();
    private BlipSendingItem? preparingBlipSend;
    private bool CanAutoCopy(TransferSession session, BlipStatus status, BlipTransfer transfer)
    {
        lock (blipPolicyGate)
            return BlipTrustPolicy.Allowed(status, session.Policy.BlipAutoOpenAccount,
                session.Policy.BlipAutoClipboardPeers, transfer);
    }
    private BlipSenderCatalog? blipSenderCatalog;
    private BlipSenderCatalog SenderCatalog=>System.Threading.LazyInitializer.EnsureInitialized(ref blipSenderCatalog,()=>new(Path.Combine(CoreBridge.DataDir,"Blip","sender-catalog.json")));
    private BlipIncomingWindow? blipIncomingWindow;
    private readonly object blipPolicyGate=new();
    private System.Collections.Concurrent.ConcurrentDictionary<string,byte> blipAutoAccepted => SelectedSession.Accepted;
    private BlipReceiveLedger? blipReceiveLedger;
    private BlipReceiveLedger ReceiveLedger => System.Threading.LazyInitializer.EnsureInitialized(ref blipReceiveLedger,()=>new(Path.Combine(CoreBridge.DataDir,"Blip","auto-receive-claims.json")));
    private bool AllowedLinkSender(TransferSession session, BlipStatus status, BlipTransfer transfer) {lock(blipPolicyGate){return BlipTrustPolicy.Allowed(status,session.Policy.BlipAutoOpenAccount,session.Policy.BlipAutoOpenPeers,transfer);}}
    private bool ShouldAutoReceive(TransferSession session, BlipStatus status,BlipTransfer transfer) {lock(blipPolicyGate){return BlipTrustPolicy.AutoReceive(status,session.Policy.BlipAutoOpenAccount,session.Policy.BlipAutoOpenPeers,session.Policy.BlipAutoReceivePeers,transfer,session.Policy.BlipAutoOpenLinks);}}
    private bool? blipFixtureRunning;
    private readonly Dictionary<string, string> blipSentNames = new();
    private bool BlipRunning => blipFixtureRunning ?? (IrohMode ? blipSnapshot != null : blip.IsRunning);
    private bool BlipDesktop => diagnosticMode ? blipSnapshot?.Status.DesktopSession == true : blip.UsesDesktopSession;
    private void UpdateBlipView() => blipViewVisible = IsTransferView && AppWindow.IsVisible;
    private void StartBlipRefresh()
    {
        if (!diagnosticMode) _ = LoadBlipDownloadSettings();
        // Network polling and browser dispatch must not depend on a visible XAML window.
        int ticks = 0;
        blipTimer = new System.Threading.Timer(async _ =>
        {
            if (diagnosticMode || quitting) return;
            if (Interlocked.Increment(ref ticks) % 5 == 1)
                await Task.WhenAll(RefreshTransport(irohSession, false), RefreshTransport(blipSession, false)).ConfigureAwait(false);
            else if (irohSession.Snapshot?.Transfers.Any(t => t.Status is "Active" or "Pending") == true)
                await RefreshTransport(irohSession, false).ConfigureAwait(false);
        }, null, TimeSpan.Zero, TimeSpan.FromMilliseconds(400));
        Closed += (_, _) => {blipTimer?.Dispose();blipIncomingWindow?.Stop(); _ = standby.StopAsync(); _ = iroh.Stop();};
    }
    private Task RefreshBlip(bool fullSnapshot = true) => RefreshTransport(SelectedSession, fullSnapshot);
    private async Task RefreshTransport(TransferSession session, bool fullSnapshot)
    {
        if (!fullSnapshot && !session.IsIroh && !blip.IsRunning &&
            (!Preferences.Current.BlipAutoConnectDesktop || Environment.TickCount64 < Interlocked.Read(ref nextDesktopBlipAttempt))) return;
        if (diagnosticMode || quitting || Interlocked.CompareExchange(ref session.Refreshing, 1, 0) != 0) return;
        try
        {
            // Attach to the already running app through local IPC; never sign in or start it here.
            if (!session.IsIroh && !blip.IsRunning && Preferences.Current.BlipAutoConnectDesktop && !busy && modalDepth == 0
                && Environment.TickCount64 >= Interlocked.Read(ref nextDesktopBlipAttempt) && blip.DesktopAvailable)
            {
                Interlocked.Exchange(ref nextDesktopBlipAttempt, Environment.TickCount64 + 30_000);
                using var attachTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                if (Preferences.Current.BlipSeparateProfile)
                    await blip.StartAsync(attachTimeout.Token).ConfigureAwait(false);
                else
                    await blip.UseDesktopAsync(attachTimeout.Token).ConfigureAwait(false);
                session.Snapshot = null; session.Links.ResetSession();
            }
            if (session.IsIroh || blip.IsRunning)
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
                var freshSnapshot=session.IsIroh ? await iroh.Poll(blip.DownloadsDirectory, timeout.Token).ConfigureAwait(false) : await blip.PollAsync(timeout.Token).ConfigureAwait(false);
                session.Failure="";
                var owner = freshSnapshot.Status.UserId + ":" + freshSnapshot.Status.DeviceId;
                if (session.NamingOwner != owner) { session.NamingOwner = owner; nextBlipNamePublish = 0; session.ClipboardPending.Clear(); }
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
                if (!session.IsIroh)
                {
                    try { await UpdateRelay(freshSnapshot, timeout.Token).ConfigureAwait(false); }
                    catch (Exception) { session.Failure = "A relay action needs attention. Stored files are kept."; }
                    freshSnapshot = freshSnapshot with { Transfers = freshSnapshot.Transfers
                        .Where(t => !IsRelayPacket(t) || !SameBlipAccount(t.Peer, freshSnapshot.Status.UserId))
                        .Concat(relayReceived.Values).ToList() };
                }
                if (session.Snapshot is { } prior && prior.Status.UserId == freshSnapshot.Status.UserId &&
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
                var approved=session.Policy.BlipAutoOpenAccount.Equals(freshSnapshot.Status.UserId,StringComparison.OrdinalIgnoreCase)?session.Policy.BlipAutoOpenPeers.Concat(session.Policy.BlipAutoReceivePeers).Concat(session.Policy.BlipAutoClipboardPeers):Array.Empty<string>();
                session.Snapshot=session.IsIroh ? freshSnapshot : freshSnapshot with {Devices=SenderCatalog.Merge(freshSnapshot.Status,freshSnapshot.Devices,freshSnapshot.Transfers,approved)};
                var snapshot=session.Snapshot;
                if (session.IsIroh) DispatcherQueue.TryEnqueue(NotifyIrohPairRequests);
                var notices=session.Notices.Update(snapshot.Status,snapshot.Transfers);
                if (notices.Count > 0 || Volatile.Read(ref incomingBlipTransfer) != null) DispatcherQueue.TryEnqueue(()=>{
                    foreach(var transfer in notices)UpdateIncomingBlip(transfer,true,session);
                    if(snapshot.Transfers.FirstOrDefault(t=>t.Id==incomingBlipTransfer?.Id) is {} current)
                    {
                        if (session.IsIroh && current.Status == "Cancelled") ResolveIncomingNotice(current.Id);
                        else UpdateIncomingBlip(current,false,session);
                    }
                });
                foreach (var transfer in snapshot.Transfers)
                {
                    if (!session.ClipboardPending.TryGetValue(transfer.Id, out var acceptedPeer) ||
                        !acceptedPeer.Equals(transfer.Peer, StringComparison.OrdinalIgnoreCase)) continue;
                    if (transfer.HasError || transfer.Status == "Cancelled" || !CanAutoCopy(session, snapshot.Status, transfer))
                    {
                        session.ClipboardPending.Remove(transfer.Id);
                        continue;
                    }
                    if (transfer.Direction != "Incoming" || !transfer.ConfirmedComplete || transfer.ReceivedItems.Count == 0) continue;
                    session.ClipboardPending.Remove(transfer.Id);
                    DispatcherQueue.TryEnqueue(async () =>
                    {
                        try
                        {
                            await BlipReceivedActions.CopyAutomatically(transfer, () => !quitting &&
                                session.Snapshot?.Status is { } active && owner.Equals(active.UserId + ":" + active.DeviceId, StringComparison.OrdinalIgnoreCase) && CanAutoCopy(session, snapshot.Status, transfer), ResolveIncomingNotice);
                        }
                        catch (Exception error) { ShowIncomingFailure(transfer.Id, "Could not copy to clipboard. " + error.Message); }
                    });
                }
                var pending = snapshot.Transfers.Where(t=>t.AwaitingAcceptance).ToList();
                foreach(var id in session.Accepted.Keys.Where(id=>!pending.Any(t=>t.Id==id)))session.Accepted.TryRemove(id,out _);
                foreach(var request in pending)
                    if ((snapshot.Status.DesktopSession || snapshot.Status.NativeAutoAcceptDisabled) &&
                        ShouldAutoReceive(session, snapshot.Status,request) && !session.Accepted.ContainsKey(request.Id) && ReceiveLedger.TryClaim(snapshot.Status.UserId,request.Id) && session.Accepted.TryAdd(request.Id,0)) {

                        try
                        {
                            if (await AcceptTransfer(session, request.Id,timeout.Token).ConfigureAwait(false) && CanAutoCopy(session, snapshot.Status, request))
                                session.ClipboardPending[request.Id] = request.Peer;
                        }
                        catch(Exception error){
                            session.Accepted.TryRemove(request.Id,out _);
                            session.Failure=error.Message;
                            DispatcherQueue.TryEnqueue(()=>{UpdateIncomingBlip(request,true,session);ShowIncomingFailure(request.Id,error.Message);});
                        }
                    }
                var prefs = Preferences.Current;
                var route = session.IsIroh ? null : prefs.BlipPhoneRoute;
                bool forwarding = prefs.BlipPhoneHandoffEnabled && route?.Approved(snapshot.Status, prefs) == true;
                await session.Links.ProcessAsync(snapshot.Status, snapshot.Transfers, prefs.BlipAutoOpenLinks,
                    t => AllowedLinkSender(session, snapshot.Status, t), forwarding ? route : null, phoneHandoff, ResolveIncomingNotice, blip.DownloadsDirectory).ConfigureAwait(false);
                if (!session.IsIroh) waitingPhoneLinks = 0;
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
                    catch (Exception) { session.Failure = "Link handoff is waiting. Check Blip and the destination device."; }
                }
                if (!session.IsIroh) await UpdateStandby(snapshot.Status).ConfigureAwait(false);
                if(session.Links.LastError.Length>0)session.Failure=session.Links.LastError;
            }
            else session.Failure = blip.LastError;
        }
        catch (Exception e)
        {
            session.Failure = e.Message;
            if (!session.IsIroh && blip.UsesDesktopSession)
            {
                // Drop only our IPC attachment. A later attachment gets a fresh history baseline.
                await blip.StopAsync().ConfigureAwait(false); session.Snapshot = null; session.Links.ResetSession();
                Interlocked.Exchange(ref nextDesktopBlipAttempt, Environment.TickCount64 + 30_000);
            }
        }
        finally
        {
            Volatile.Write(ref session.Refreshing, 0);
            if (blipViewVisible && session == SelectedSession)
            {
                var snapshot = session.Snapshot;
                string signature = System.Text.Json.JsonSerializer.Serialize(new {
                    running = BlipRunning, session.Failure, status = snapshot?.Status, devices = snapshot?.Devices, people = snapshot?.People,
                    nearby = session.IsIroh ? iroh.Nearby : null,
                    pairing = session.IsIroh ? iroh.PairRequests : null,
                    transfers = snapshot?.Transfers.Where(t => t.IsLive || t.Direction == "Incoming" && t.HasError), blipRelayWaiting, blipRelayQueued, waitingPhoneLinks, standbyWaiting,
                });
                DispatcherQueue.TryEnqueue(() =>
                {
                    if (quitting || session != SelectedSession || !blipViewVisible || modalDepth != 0 || signature == session.Signature) return;
                    // A live roster update must not replace the field during email entry.
                    // The next background check redraws once the field loses focus.
                    if (recentOwner == BlipOwner && recipientInput?.FocusState is FocusState.Keyboard or FocusState.Pointer)
                        return;
                    session.Signature = signature;
                    Render();
                });
            }
        }
    }
    private async Task ReceiveFromBlipNotice(BlipTransfer transfer, TransferSession? source = null) {
        var session = source ?? SelectedSession;
        if(diagnosticMode||!transfer.AwaitingAcceptance||!session.Accepted.TryAdd(transfer.Id,0))return;
        var account = session.Snapshot?.Status.UserId ?? "";
        ShowIncomingFailure(transfer.Id, null);
        UpdateIncomingBlip(transfer,false,session);
        try{using var timeout=new CancellationTokenSource(TimeSpan.FromSeconds(15));await AcceptTransfer(session, transfer.Id,timeout.Token,manual:true);ReceiveLedger.TryClaim(account,transfer.Id);}
        catch(Exception error){session.Accepted.TryRemove(transfer.Id,out _);ShowIncomingFailure(transfer.Id, error.Message);}
        await RefreshTransport(session, true);
    }
    private void RenderBlip()
    {
        if (!compact) Heading(IrohMode ? "Iroh" : SendViewName, "");
        if (IrohMode)
        {
            var toolbar = new Grid { ColumnSpacing = 6 };
            toolbar.ColumnDefinitions.Add(new() { Width = new GridLength(1, GridUnitType.Star) });
            toolbar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            toolbar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var downloads = QuickIcon("\uE8B7", "Received files", OpenBlipDownloads);
            downloads.HorizontalAlignment = HorizontalAlignment.Left;
            toolbar.Children.Add(downloads);
            var add = QuickButton("Add device", () => _ = ManageIrohUsername());
            add.IsEnabled = blipSnapshot?.Status.Authenticated == true;
            Grid.SetColumn(add, 1);
            toolbar.Children.Add(add);
            var more = QuickIcon("\uE712", "Device options", () => {});
            more.IsEnabled = add.IsEnabled;
            var options = new MenuFlyout();
            MenuAction(options, "Devices and relays", () => _ = ManageIroh());
            MenuAction(options, "Manage username", () => _ = ManageIrohUsername(managing: true));
            more.Flyout = options;
            Grid.SetColumn(more, 2);
            toolbar.Children.Add(more);
            page.Children.Add(toolbar);
            if (iroh.Holding > 0) page.Children.Add(QuickText($"Holding for delivery: {iroh.Holding}", 12));
            if (iroh.RecoveryCount > 0) page.Children.Add(QuickText("Some Iroh records could not be read. Restore them from backup and restart myDrive.", 12));
            if (blipFailure.Length > 0) page.Children.Add(QuickText(blipFailure, 12));
            else if (blipSnapshot == null) page.Children.Add(QuickText("Starting Iroh...", 12));
            else if (blipSnapshot.Devices.Count == 0 && iroh.Nearby.Length == 0) page.Children.Add(QuickText("Add a device to send files and links.", 12));
            RenderIrohPairRequests();
            AddLiveBlipTransfers();
            RenderBlipRecipients();
            RenderIrohNearby();
            return;
        }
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
        AddLiveBlipTransfers();
    }

    private sealed record BlipSendingItem(BlipTransfer Transfer, bool Relay, bool Preparing = false);

    private List<BlipSendingItem> LiveBlipSends()
    {
        var live = (blipSnapshot?.Transfers ?? [])
            .Where(transfer => transfer.Direction == "Outgoing" && transfer.IsLive && !IsRelayPacket(transfer))
            .Select(transfer => new BlipSendingItem(transfer, false));
        if (preparingBlipSend is { } preparing) live = live.Append(preparing);
        if (IrohMode) return live.Where(item => item.Preparing).ToList();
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

    private void AddLiveBlipTransfers()
    {
        var visible = blipSnapshot?.Transfers.Where(t => (t.Direction == "Incoming" || IrohMode && t.IsLive) && t.Id != incomingBlipTransfer?.Id &&
            (t.IsLive || !t.Dismissed && t.HasError)).ToList() ?? [];
        var transfers = visible.Where(t => t.IsLive).Concat(visible.Where(t => !t.IsLive)
            .OrderByDescending(t => t.UpdatedAt).Take(3)).ToList();
        if (transfers is { Count: > 0 })
        {
            // ListView virtualizes rows and keeps the compact window at the existing fixed size.
            var list = new ListView { SelectionMode = ListViewSelectionMode.None, MaxHeight = compact ? 215 : 480, HorizontalAlignment = HorizontalAlignment.Stretch };
            if (IrohMode)
            {
                list.ItemContainerStyle = new Style(typeof(ListViewItem));
                list.ItemContainerStyle.Setters.Add(new Setter(Control.HorizontalContentAlignmentProperty, HorizontalAlignment.Stretch));
                list.ItemContainerStyle.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(2, 0, 2, 0)));
            }
            foreach (var transfer in transfers) list.Items.Add(BlipTransferRow(transfer));
            page.Children.Add(list);
        }
    }
    private void RenderBlipSettings()
    {
        var settings = new StackPanel { Spacing = 4 };
        settings.Children.Add(QuickText(IrohMode ? "Iroh" : "Blip", 13, true));
        AddBlipDownloadSetting(settings);
        if (IrohMode)
        {
            settings.Children.Add(QuickButton("Iroh devices", () => _ = ManageIroh()));
            settings.Children.Add(QuickButton("Sender permissions...", () => _ = ChooseLinkSenders()));
            page.Children.Add(settings);
            return;
        }
        var senders = QuickButton("Sender permissions…", () => _ = ChooseLinkSenders());
        senders.IsEnabled = blipSnapshot?.Status.Authenticated == true;
        settings.Children.Add(senders);
        var manage = QuickButton(File.Exists(Path.Combine(standby.ProfileDirectory,"route.json")) ? "Manage handoff…" : "Set up handoff…", () => _ = RelayManager());
        manage.IsEnabled=senders.IsEnabled;
        settings.Children.Add(manage);
        if (!BlipRunning)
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
        detail.Children.Add(QuickText((outgoing ? peer + " · " : "") + (queuedRelay ? "Queued for relay" : IrohMode ? transfer.IrohProgressLabel : transfer.ProgressLabel) +
            (BlipRunning ? "" : " · last known"), 12));
        if (IrohMode && !outgoing) detail.Children.Add(QuickText(transfer.ItemLabel, 11));
        if (!outgoing || IrohMode && transfer.CanCancelIroh)
        {
            var progress = new ProgressBar { Height = 5 };
            AutomationProperties.SetName(progress, outgoing ? "Outgoing transfer progress" : "Incoming transfer progress");
            var bytes = IrohMode ? null : new TextBlock { FontSize = 11, TextWrapping = TextWrapping.Wrap };
            BlipIncomingCard.ConfigureProgress(transfer, progress, bytes, outgoing || blipAutoAccepted.ContainsKey(transfer.Id) && transfer.AwaitingAcceptance);
            detail.Children.Add(progress);
            if (bytes != null) detail.Children.Add(bytes);
            if (transfer.HasError)
                detail.Children.Add(new TextBlock { Text = transfer.FailureLabel, FontSize = 11, TextWrapping = TextWrapping.Wrap });
        }
        row.Children.Add(detail);
        ToolTipService.SetToolTip(row, title + "\n" + transfer.Id + "\n" + transfer.Peer); AutomationProperties.SetName(row, title + ", " + transfer.StateLabel);
        if (IrohMode && transfer.CanCancelIroh)
        {
            var controls = new StackPanel { Spacing = 3 };
            if (transfer.AwaitingAcceptance && !blipAutoAccepted.ContainsKey(transfer.Id))
                controls.Children.Add(QuickButton("Receive", () => _ = AcceptBlip(transfer)));
            var cancel = QuickButton("Cancel", () => _ = CancelIrohTransfer(transfer));
            cancel.IsEnabled = !cancellingBlipSends.Contains(transfer.Id);
            controls.Children.Add(cancel);
            Grid.SetColumn(controls, 1);
            row.Children.Add(controls);
        }
        else if (transfer.AwaitingAcceptance && blipAutoAccepted.ContainsKey(transfer.Id))
        {
            var receiving=QuickText("Receiving…",12);Grid.SetColumn(receiving,1);row.Children.Add(receiving);
        }
        else if (transfer.AwaitingAcceptance)
        {
            var accept = QuickButton("Receive", () => _ = AcceptBlip(transfer)); accept.IsEnabled = BlipRunning && blipSnapshot?.Status.Authenticated == true && !busy; Grid.SetColumn(accept, 1); row.Children.Add(accept);
        }
        else if (outgoing && !IrohMode)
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

    private async Task CancelIrohTransfer(BlipTransfer transfer)
    {
        if (diagnosticMode || !transfer.CanCancelIroh || irohSession.Snapshot?.Status is not { Authenticated: true } status ||
            !cancellingBlipSends.Add(transfer.Id)) return;
        try
        {
            await IrohCall(new { action = "cancel", owner = status.UserId + ":" + status.DeviceId, id = transfer.Id });
            ResolveIncomingNotice(transfer.Id);
        }
        catch (Exception error) { ShowIncomingFailure(transfer.Id, error.Message); Error(error); }
        finally
        {
            cancellingBlipSends.Remove(transfer.Id);
            await RefreshTransport(irohSession, true);
        }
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
            else if (IrohMode) await IrohCall(new { action = "cancel", owner, id = transfer.Id });
            else await blip.CancelSendAsync(owner, transfer.Id);
        }
        catch (Exception error) { if (owner == BlipOwner) Error(error); }
        finally
        {
            cancellingBlipSends.Remove(transfer.Id);
            await RefreshBlip();
            if (IsTransferView) Render();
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
        var account=snapshot.Status.UserId;bool same=TransferPolicy.BlipAutoOpenAccount.Equals(account,StringComparison.OrdinalIgnoreCase);
        var content=new StackPanel{Spacing=7,MaxWidth=compact?274:460};
        var handoff = new ToggleSwitch { Header = "Automatic handoff", IsOn = same && TransferPolicy.BlipRelayEnabled };
        if (!IrohMode && sender == null)
        {
            content.Children.Add(handoff);
            content.Children.Add(Text(File.Exists(Path.Combine(standby.ProfileDirectory, "route.json"))
                ? "Hold approved transfers for the other computer while it is offline. Turn off to pause forwarding."
                : "Relay myDrive sends between your devices with Receive files enabled. Turning this off pauses forwarding.", 11));
        }
        var choices=new List<(string Peer,ToggleMenuFlyoutItem Files,ToggleMenuFlyoutItem Links,ToggleMenuFlyoutItem Copy,TextBox Name,string Initial)>();
        var approvedPeers = same ? TransferPolicy.BlipAutoOpenPeers.Concat(TransferPolicy.BlipAutoReceivePeers)
            .Concat(TransferPolicy.BlipAutoClipboardPeers).ToHashSet(StringComparer.OrdinalIgnoreCase) : new HashSet<string>();
        var candidates = BlipTrustPolicy.ExactPeer(sender?.Peer) ? snapshot.Devices.Append(sender!) : snapshot.Devices;
        var devices = candidates.Where(d => BlipTrustPolicy.ExactPeer(d.Peer) &&
                !d.Peer.Equals(account + ":" + snapshot.Status.DeviceId, StringComparison.OrdinalIgnoreCase) &&
                (sender != null || (!d.History && !IsRecipientArchived(BlipOwner, d.Peer)) || approvedPeers.Contains(d.Peer)
                    || snapshot.Transfers.Any(t => t.Direction == "Incoming" && t.IsLive && t.Peer.Equals(d.Peer, StringComparison.OrdinalIgnoreCase))) &&
                (sender == null || (sender.IsPerson
                    ? d.Account.Equals(sender.Account, StringComparison.OrdinalIgnoreCase)
                    : d.Peer.Equals(sender.Peer, StringComparison.OrdinalIgnoreCase))))
            .DistinctBy(d => d.Peer, StringComparer.OrdinalIgnoreCase).ToList();
        var savedRoute = TransferPolicy.BlipPhoneRoute;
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
        var forward = new CheckBox { Content = "Forward phone links", IsChecked = savedRoute != null && TransferPolicy.BlipPhoneHandoffEnabled };
        if (!IrohMode && sender == null)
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
            var files = Rule("Receive files", TransferPolicy.BlipAutoReceivePeers);
            var links = Rule("Open links", TransferPolicy.BlipAutoOpenPeers);
            var copy = Rule("Copy to clipboard", TransferPolicy.BlipAutoClipboardPeers);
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
            if (!IrohMode && sender == null)
            {
                if (source.SelectedItem is ComboBoxItem { Tag: string from } && target.SelectedItem is ComboBoxItem { Tag: string to })
                    TransferPolicy.BlipPhoneRoute = new(BlipOwner, from, to);
                TransferPolicy.BlipPhoneHandoffEnabled = forward.IsChecked == true && source.SelectedItem != null && target.SelectedItem != null;
            }
            TransferPolicy.BlipRelayEnabled = handoff.IsOn;
            Interlocked.Exchange(ref nextRelayDiscovery, 0);
            TransferPolicy.BlipAutoOpenAccount=account;
            TransferPolicy.BlipAutoOpenPeers=Merge(TransferPolicy.BlipAutoOpenPeers, choices.Where(c=>c.Links.IsChecked==true).Select(c=>c.Peer));
            TransferPolicy.BlipAutoReceivePeers=Merge(TransferPolicy.BlipAutoReceivePeers, choices.Where(c=>c.Files.IsChecked==true).Select(c=>c.Peer));
            TransferPolicy.BlipAutoClipboardPeers=Merge(TransferPolicy.BlipAutoClipboardPeers, choices.Where(c=>c.Copy.IsChecked==true).Select(c=>c.Peer));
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
        if(blipSnapshot?.Status.Authenticated!=true){NavigateQuick(SelectedSession.Tab);SetMode(true);if(IrohMode)Info("Iroh is starting","Try again when Iroh is ready.");else Info("Connect Blip first","Open desktop Blip, then try Paste and send again.");return;}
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
        var dialog = new ContentDialog { XamlRoot = root.XamlRoot, Title = IrohMode ? "Send with Iroh" : "Send with Blip", Content = content,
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
        else content.Children.Add(Text(IrohMode ? "Pair a device in Iroh devices first." : "No other Blip devices are available.", 12));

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
            Info("Connection changed", "Open the device list again before sending.");
            return;
        }
        if (busy) return;
        sendingStarted?.Invoke();
        string label = paths.Count == 1 ? Path.GetFileName(paths[0]) : paths.Count + " files";
        preparingBlipSend = new(new BlipTransfer { Id = Guid.NewGuid().ToString(), Peer = peer.Peer, ItemNames = [label] },
            Relay: false, Preparing: true);
        try
        {
            await Run(IrohMode ? "Queue Iroh transfer" : "Queue Blip transfer", async token =>
            {
                if (IsTransferView) RenderRecipientRows();
                if (IrohMode || !await TryQueueRelay(peer, paths, token))
                {
                    string id = IrohMode
                        ? (await IrohCall(new { action = "send", owner = localPeer, peer = peer.Peer, paths })).GetProperty("transfer_id").GetString()!
                        : await blip.SendAsync(peer.Peer, paths, token);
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

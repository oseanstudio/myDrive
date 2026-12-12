using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace MyDrive;

public sealed partial class MainWindow
{
    private sealed record SyncFolderOffer(string Folder, string Device, string Label, bool Encrypted);
    private SyncFolderOffer[] syncFolderOffers = [];
    private Button? syncOfferButton;
    private bool checkingSyncOffers;
    private int syncOffersRevision;

    private async Task RefreshSyncFolderOffers()
    {
        if (checkingSyncOffers || quitting) return;
        checkingSyncOffers = true;
        int revision = syncOffersRevision;
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(45));
            var pending = await SyncthingService.Call("pending_folders", token: timeout.Token);
            var offers = pending.EnumerateArray().Select(item =>
            {
                string id = S(item, "folder_id");
                string label = S(item, "label").Trim();
                return new SyncFolderOffer(id, S(item, "device_id"), label.Length == 0 ? id : label, B(item, "encrypted"));
            }).OrderBy(offer => offer.Label, StringComparer.CurrentCultureIgnoreCase)
              .ThenBy(offer => offer.Folder).ThenBy(offer => offer.Device).ToArray();
            if (quitting || revision != syncOffersRevision || offers.SequenceEqual(syncFolderOffers)) return;
            var previous = syncFolderOffers.Select(offer => (offer.Folder, offer.Device)).ToHashSet();
            var added = offers.Where(offer => !previous.Contains((offer.Folder, offer.Device))).ToArray();
            syncFolderOffers = offers;
            UpdateSyncOfferButton();
            UpdateProblemColors();
            if (added.Length > 0 && (!AppWindow.IsVisible || currentView != "sync"))
                tray?.ShowFolderOffer(added.Length == 1 ? added[0].Label + " · " + SyncOfferSender(added[0])
                    : $"{added.Length} folders ready to review");
        }
        catch (Exception error) when (error is IOException or JsonException or OperationCanceledException) { }
        finally { checkingSyncOffers = false; }
    }

    private string SyncOfferSender(SyncFolderOffer offer)
    {
        if (syncSnapshot is { } snapshot)
        {
            var device = Items(snapshot, "devices").FirstOrDefault(item => S(item, "deviceID") == offer.Device);
            if (device.ValueKind == JsonValueKind.Object && S(device, "name").Trim() is { Length: > 0 } name) return name;
        }
        return offer.Device[..Math.Min(7, offer.Device.Length)];
    }

    private bool SyncOfferNeedsWebReview(SyncFolderOffer offer) => offer.Encrypted ||
        syncSnapshot is { } snapshot && Items(snapshot, "folders").Any(folder => S(folder, "id") == offer.Folder);

    private Button CreateSyncOfferButton()
    {
        syncOfferButton = QuickButton("Incoming folders", () => _ = ReviewSyncOffers());
        UpdateSyncOfferButton();
        return syncOfferButton;
    }

    private void UpdateSyncOfferButton()
    {
        if (syncOfferButton == null) return;
        syncOfferButton.Content = syncFolderOffers.Length == 1 ? "Incoming folder…" : $"{syncFolderOffers.Length} incoming folders…";
        syncOfferButton.Visibility = syncFolderOffers.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void OpenSyncOfferNotification()
    {
        if (quitting || nativePickerDepth > 0) return;
        if (!AppWindow.IsVisible)
        {
            if (!busy && modalDepth == 0) currentView = "sync";
            SetMode(true);
        }
        else if (!busy && modalDepth == 0) NavigateQuick("sync");
        if (!busy && modalDepth == 0) _ = ReviewSyncOffers();
    }

    private async Task ReviewSyncOffers()
    {
        if (busy || modalDepth > 0 || syncFolderOffers.Length == 0) return;
        var review = new StackPanel { Spacing = 8 };
        var select = new ListView { MaxHeight = 170, SelectionMode = ListViewSelectionMode.Single };
        var offers = syncFolderOffers;
        foreach (var offer in offers)
        {
            var label = QuickText(offer.Label, 13, true);
            ToolTipService.SetToolTip(label, offer.Label);
            var detail = new StackPanel { Spacing = 2 };
            detail.Children.Add(label);
            detail.Children.Add(QuickText("From " + SyncOfferSender(offer), 11));
            select.Items.Add(detail);
        }
        select.SelectedIndex = 0;
        var twoWay = new CheckBox { Content = "Sync changes both ways" };
        review.Children.Add(select);
        review.Children.Add(twoWay);
        var dialog = new ContentDialog { Title = "Incoming folders", XamlRoot = root.XamlRoot, Content = review,
            PrimaryButtonText = "Review", SecondaryButtonText = "Decline", CloseButtonText = "Cancel" };
        void UpdateChoice()
        {
            int index = select.SelectedIndex;
            bool webReview = index >= 0 && SyncOfferNeedsWebReview(offers[index]);
            dialog.IsPrimaryButtonEnabled = index >= 0;
            dialog.IsSecondaryButtonEnabled = index >= 0;
            twoWay.IsEnabled = !webReview;
        }
        select.SelectionChanged += (_, _) => UpdateChoice();
        UpdateChoice();
        var response = await ShowDialog(dialog);
        if (response is not (ContentDialogResult.Primary or ContentDialogResult.Secondary) || select.SelectedIndex < 0) return;
        var selected = offers[select.SelectedIndex];
        if (!syncFolderOffers.Contains(selected)) { Info("Folder offer changed", "Review the current offers again."); return; }
        if (response == ContentDialogResult.Secondary)
        {
            await Run("Decline folder offer", async token =>
            {
                await SyncthingService.Call("decline_folder", new { folder_id = selected.Folder, device_id = selected.Device }, token);
                syncOffersRevision++;
                syncFolderOffers = syncFolderOffers.Where(offer => offer.Folder != selected.Folder || offer.Device != selected.Device).ToArray();
                UpdateSyncOfferButton();
                UpdateProblemColors();
                await RefreshSyncFolderOffers();
            });
            return;
        }
        if (SyncOfferNeedsWebReview(selected)) { OpenSyncthing(); return; }
        var picker = new FolderPicker { CommitButtonText = "Accept and sync here" };
        InitializeWithWindow.Initialize(picker, hwnd);
        picker.FileTypeFilter.Add("*");
        var folder = await Modal(async () => await picker.PickSingleFolderAsync());
        if (folder == null) return;
        await Run("Accept folder", async token =>
        {
            await SyncthingService.Call("accept_folder", new
            {
                folder_id = selected.Folder, device_id = selected.Device,
                local_path = folder.Path, two_way = twoWay.IsChecked == true
            }, token);
            await RefreshSyncFolderOffers();
            await RefreshSyncthing();
        });
    }
}

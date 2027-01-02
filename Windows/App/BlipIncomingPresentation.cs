using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MyDrive;

public sealed partial class MainWindow
{
    private readonly Border inlineBlipSlot = new() { Visibility = Visibility.Collapsed, Margin = new Thickness(8, 4, 8, 5) };
    private readonly HashSet<string> dismissedIncomingBlips = new();
    private BlipIncomingCard? inlineBlipCard;
    private BlipTransfer? incomingBlipTransfer;
    private bool incomingBlipDetail;
    private TransferSession? incomingSession;
    private TransferSession noticeSession => incomingSession ?? SelectedSession;
    private string NoticeCaption(string peer) => noticeSession == SelectedSession ? BlipPeerCaption(peer) :
        BlipDeviceCaption(noticeSession.Snapshot?.Devices.FirstOrDefault(d => d.Peer == peer) ?? new BlipDevice { Peer = peer });

    private void BlipNoticeSettings()
    {
        NavigateQuick(noticeSession.Tab);
        if (AppWindow.IsVisible) NavigateQuick("settings");
        else { currentView = "settings"; SetMode(true); }
        _ = ChooseLinkSenders();
    }

    private void ResolveIncomingNotice(string id)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (quitting) return;
            dismissedIncomingBlips.Add(id);
            if (blipIncomingWindow?.TransferId == id) blipIncomingWindow.Stop();
            if (incomingBlipTransfer?.Id != id) return;
            incomingBlipTransfer = null;
            incomingBlipDetail = false;
            inlineBlipSlot.Visibility = Visibility.Collapsed;
        });
    }

    private void UpdateIncomingBlip(BlipTransfer transfer, bool announce, TransferSession? source = null)
    {
        if (!announce && source != null && source != noticeSession) return;
        if (quitting || dismissedIncomingBlips.Contains(transfer.Id) ||
            !announce && incomingBlipTransfer?.Id != transfer.Id) return;
        if (incomingBlipTransfer?.Id != transfer.Id) incomingBlipDetail = false;
        incomingSession = source ?? SelectedSession;
        incomingBlipTransfer = transfer;
        if (AppWindow.IsVisible)
        {
            UpdateInlineBlipVisibility();
            return;
        }
        if (blipIncomingWindow == null)
        {
            blipIncomingWindow = new BlipIncomingWindow(t => _ = ReceiveFromBlipNotice(t, noticeSession),
                BlipNoticeSettings, TrayPopupAnchor, ShowIncomingInBlip, t => _ = CancelIrohTransfer(t));
            blipIncomingWindow.NoticeDismissed += id =>
            {
                dismissedIncomingBlips.Add(id);
                if (incomingBlipTransfer?.Id == id) incomingBlipTransfer = null;
            };
        }
        blipIncomingWindow.Update(transfer, NoticeCaption(transfer.Peer),
            noticeSession.Accepted.ContainsKey(transfer.Id), announce, noticeSession.IsIroh);
    }

    private void UpdateInlineBlipVisibility()
    {
        if (quitting) return;
        if (!AppWindow.IsVisible || incomingBlipTransfer is not { } transfer)
        {
            inlineBlipSlot.Visibility = Visibility.Collapsed;
            return;
        }
        blipIncomingWindow?.Stop();
        if (inlineBlipCard == null)
        {
            inlineBlipCard = new BlipIncomingCard(() => hwnd, t => _ = ReceiveFromBlipNotice(t, noticeSession),
                ShowIncomingInBlip, BlipNoticeSettings, inline: true, cancelIroh: t => _ = CancelIrohTransfer(t));
            inlineBlipCard.DismissRequested += () =>
            {
                if (incomingBlipTransfer is { } shown) dismissedIncomingBlips.Add(shown.Id);
                incomingBlipTransfer = null;
                incomingBlipDetail = false;
                inlineBlipSlot.Visibility = Visibility.Collapsed;
                if (currentView == noticeSession.Tab) Render();
            };
            inlineBlipSlot.Child = new ScrollViewer { Content = inlineBlipCard,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto, MaxHeight = 276 };
        }
        inlineBlipCard.Update(transfer, NoticeCaption(transfer.Peer), noticeSession.Accepted.ContainsKey(transfer.Id),
            incomingBlipDetail && currentView == noticeSession.Tab, noticeSession.IsIroh);
        inlineBlipSlot.Visibility = Visibility.Visible;
    }

    private void ShowIncomingInBlip(BlipTransfer transfer)
    {
        incomingBlipTransfer = transfer;
        incomingBlipDetail = true;
        NavigateQuick(noticeSession.Tab);
        if (!AppWindow.IsVisible) OpenQuickMenu();
        UpdateInlineBlipVisibility();
    }

    private void ShowIncomingFailure(string id, string? reason)
    {
        if (inlineBlipCard?.Transfer?.Id == id && AppWindow.IsVisible)
            inlineBlipCard.ShowFailure(reason);
        if (blipIncomingWindow?.TransferId == id)
        {
            if (reason == null) blipIncomingWindow.ClearFailure();
            else blipIncomingWindow.ShowFailure(reason);
        }
    }
}

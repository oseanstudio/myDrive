using System.Runtime.InteropServices;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Streams;
using Windows.System;
namespace MyDrive;

internal enum BlipFileAction {Open,OpenWith,Copy,CopyFile,CopyPath,OpenFolder,ShowInFolder,CopyListedFiles,CopyListedPaths}
internal static class BlipReceivedActions {
    private static string Require(BlipTransfer transfer,BlipReceivedItem item)=>BlipReceivedFiles.LocalPath(transfer,item)??throw new IOException("This received file is unavailable or has moved.");
    private static async Task<IStorageItem> StorageItem(BlipReceivedItem item,string path)=>item.IsDirectory?await StorageFolder.GetFolderFromPathAsync(path):await StorageFile.GetFileFromPathAsync(path);
    internal static async Task<DataPackage> CopyData(BlipFileAction action, BlipTransfer transfer, BlipReceivedItem item, string path)
    {
        var data = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        if (action == BlipFileAction.Copy && BlipReceivedFiles.IsText(item, path))
            return await CopyText([item], transfer);

        BlipReceivedItem[] chosen = action == BlipFileAction.CopyListedFiles ? transfer.ReceivedItems.Take(256).ToArray() : [item];
        var items = new List<IStorageItem>();
        foreach (var entry in chosen) items.Add(await StorageItem(entry, Require(transfer, entry)));
        data.SetStorageItems(items);
        if (chosen.Length == 1 && !item.IsDirectory)
        {
            var file = (StorageFile)items[0];
            if (BlipReceivedFiles.IsImage(path)) data.SetBitmap(RandomAccessStreamReference.CreateFromFile(file));
            if (BlipReceivedFiles.IsShortcut(path) && await BlipLinkOpener.ReadShortcutAsync(path) is { } url)
            {
                data.SetText(url.AbsoluteUri);
                data.SetWebLink(url);
            }
        }
        return data;
    }

    private static async Task<DataPackage> CopyText(IEnumerable<BlipReceivedItem> items, BlipTransfer transfer)
    {
        var text = new System.Text.StringBuilder();
        foreach (var item in items)
        {
            var part = await BlipReceivedFiles.ClipboardTextAsync(Require(transfer, item));
            if (part == null || text.Length + part.Length > 16 * 1024 * 1024)
                throw new IOException("This text could not be copied. Use Copy file to keep it as an attachment.");
            if (text.Length > 0) text.AppendLine().AppendLine();
            text.Append(part);
        }
        var data = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
        data.SetText(text.ToString());
        return data;
    }

    internal static Task<DataPackage> AutomaticCopyData(BlipTransfer transfer)
    {
        var items = transfer.ReceivedItems.Take(256).ToArray();
        if (items.Length == 0) throw new IOException("There are no received items to copy.");
        if (items.All(item => BlipReceivedFiles.IsText(item)))
            return CopyText(items, transfer);
        var first = items[0];
        var action = items.Length > 1 ? BlipFileAction.CopyListedFiles : BlipFileAction.Copy;
        return CopyData(action, transfer, first, Require(transfer, first));
    }

    internal static async Task PrepareDrag(DataPackage package, BlipTransfer transfer, BlipReceivedItem item)
    {
        var path = Require(transfer, item);
        var storage = await StorageItem(item, path);
        package.RequestedOperation = DataPackageOperation.Copy;
        package.SetStorageItems([storage], true);
        if (!item.IsDirectory && BlipReceivedFiles.IsImage(path))
            package.SetBitmap(RandomAccessStreamReference.CreateFromFile((StorageFile)storage));
    }

    internal static async Task CopyAutomatically(BlipTransfer transfer, Func<bool> stillAllowed, Action<string> pasted)
    {
        var first = transfer.ReceivedItems.FirstOrDefault();
        if (first == null || !stillAllowed()) return;
        uint clipboardVersion = GetClipboardSequenceNumber();
        var data = await AutomaticCopyData(transfer);
        if (!stillAllowed() || clipboardVersion != GetClipboardSequenceNumber()) return;
        // Keep the live package until the notice expires. Flushing immediately
        // disconnects the source from the paste target's completion report.
        ObservePaste(data, transfer.Id, pasted);
        Clipboard.SetContent(data);
        uint published = GetClipboardSequenceNumber();
        await Task.Delay(TimeSpan.FromSeconds(35));
        if (published != 0 && published == GetClipboardSequenceNumber()) Clipboard.Flush();
    }

    internal static void ObservePaste(DataPackage data, string transferId, Action<string> pasted)
    {
        int reported = 0;
        data.OperationCompleted += (_, args) =>
        {
            if (args.Operation != DataPackageOperation.None && Interlocked.Exchange(ref reported, 1) == 0)
                pasted(transferId);
        };
    }

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    public static async Task Execute(BlipFileAction action,BlipTransfer transfer,BlipReceivedItem item,nint owner) {
        string path=Require(transfer,item);
        if(action==BlipFileAction.CopyPath||action==BlipFileAction.CopyListedPaths) {
            var data=new DataPackage();data.SetText(action==BlipFileAction.CopyPath?path:string.Join(Environment.NewLine,transfer.ReceivedItems.Take(256).Select(i=>Require(transfer,i))));Clipboard.SetContent(data);Clipboard.Flush();return;
        }
        if(action is BlipFileAction.Copy or BlipFileAction.CopyFile or BlipFileAction.CopyListedFiles) {
            Clipboard.SetContent(await CopyData(action,transfer,item,path));Clipboard.Flush();return;
        }
        if(action==BlipFileAction.Open) {
            bool opened;
            if(item.IsDirectory)opened=await Launcher.LaunchFolderAsync(await StorageFolder.GetFolderFromPathAsync(path));
            else if(BlipReceivedFiles.IsShortcut(path)){var url=await BlipLinkOpener.ReadShortcutAsync(path)??throw new IOException("This shortcut does not contain a supported web link.");opened=await Launcher.LaunchUriAsync(url);}
            else opened=await Launcher.LaunchFileAsync(await StorageFile.GetFileFromPathAsync(path));
            if(!opened)throw new IOException("The default app could not open this received item.");return;
        }
        if(action is BlipFileAction.OpenFolder or BlipFileAction.ShowInFolder) {
            string folder=action==BlipFileAction.OpenFolder&&item.IsDirectory?path:Path.GetDirectoryName(path)??path;
            var directory=await StorageFolder.GetFolderFromPathAsync(folder);var options=new FolderLauncherOptions();
            if(action==BlipFileAction.ShowInFolder)options.ItemsToSelect.Add(await StorageItem(item,path));
            if(!await Launcher.LaunchFolderAsync(directory,options))throw new IOException("The received folder could not open.");return;
        }
        if(action==BlipFileAction.OpenWith) {
            if(item.IsDirectory||BlipReceivedFiles.IsShortcut(path))throw new IOException("Choose Open for folders and web links.");
            var info=new OpenAsInfo{File=path,Flags=4};int result=SHOpenWithDialog(owner,ref info);
            if(result<0&&result!=unchecked((int)0x800704C7))Marshal.ThrowExceptionForHR(result);return;
        }
        throw new IOException("The selected file action is unavailable.");
    }
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]private struct OpenAsInfo{[MarshalAs(UnmanagedType.LPWStr)]public string File;[MarshalAs(UnmanagedType.LPWStr)]public string? Class;public uint Flags;}
    [DllImport("shell32.dll",CharSet=CharSet.Unicode)]private static extern int SHOpenWithDialog(nint owner,ref OpenAsInfo info);
}

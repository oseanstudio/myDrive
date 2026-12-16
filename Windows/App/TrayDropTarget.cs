using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace MyDrive;

// Explorer owns the tray. Only our temporary icon-sized window receives OLE
// callbacks. The actual drop still belongs to the popup or a recipient row.
[ComVisible(true), Guid("00000122-0000-0000-C000-000000000046"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ITrayDropTarget
{
    [PreserveSig] int DragEnter([MarshalAs(UnmanagedType.Interface)] IDataObject data, uint keys, long point, ref uint effect);
    [PreserveSig] int DragOver(uint keys, long point, ref uint effect);
    [PreserveSig] int DragLeave();
    [PreserveSig] int Drop([MarshalAs(UnmanagedType.Interface)] IDataObject data, uint keys, long point, ref uint effect);
}

[ComVisible(true), ClassInterface(ClassInterfaceType.None)]
public sealed class TrayDropTarget : ITrayDropTarget
{
    private readonly Action<int, int> reveal;
    internal TrayDropTarget(Action<int, int> reveal) => this.reveal = reveal;

    public int DragEnter(IDataObject data, uint keys, long point, ref uint effect)
    {
        effect = 0; // Never promise a copy or move on the icon itself.
        try
        {
            var files = new FORMATETC { cfFormat = 15, dwAspect = DVASPECT.DVASPECT_CONTENT,
                lindex = -1, tymed = TYMED.TYMED_HGLOBAL }; // CF_HDROP
            if ((keys & 1) != 0 && data.QueryGetData(ref files) == 0)
                reveal(unchecked((int)point), (int)(point >> 32));
        }
        catch (Exception) { /* A drag source can disappear during the query. */ }
        return 0;
    }
    public int DragOver(uint keys, long point, ref uint effect) { effect = 0; return 0; }
    public int DragLeave() => 0;
    public int Drop(IDataObject data, uint keys, long point, ref uint effect) { effect = 0; return 0; }
}

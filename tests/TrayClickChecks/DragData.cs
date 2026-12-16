using MyDrive;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

sealed class DragData(bool files) : IDataObject
{
    public int QueryGetData(ref FORMATETC f) =>
        files && f.cfFormat == 15 && f.lindex == -1 && f.tymed == TYMED.TYMED_HGLOBAL &&
        f.dwAspect == DVASPECT.DVASPECT_CONTENT ? 0 : 1;
    public void GetData(ref FORMATETC f, out STGMEDIUM m) => throw new NotSupportedException();
    public void GetDataHere(ref FORMATETC f, ref STGMEDIUM m) => throw new NotSupportedException();
    public int GetCanonicalFormatEtc(ref FORMATETC a, out FORMATETC b) => throw new NotSupportedException();
    public void SetData(ref FORMATETC f, ref STGMEDIUM m, bool release) => throw new NotSupportedException();
    public IEnumFORMATETC EnumFormatEtc(DATADIR direction) => throw new NotSupportedException();
    public int DAdvise(ref FORMATETC f, ADVF flags, IAdviseSink sink, out int id) => throw new NotSupportedException();
    public void DUnadvise(int id) => throw new NotSupportedException();
    public int EnumDAdvise(out IEnumSTATDATA? stats) => throw new NotSupportedException();
}

static class OleCheck
{
    [DllImport("ole32")] static extern int OleInitialize(IntPtr reserved);
    [DllImport("ole32")] static extern void OleUninitialize();
    [DllImport("ole32")] static extern int RegisterDragDrop(IntPtr hwnd, [MarshalAs(UnmanagedType.Interface)] ITrayDropTarget target);
    [DllImport("ole32")] static extern int RevokeDragDrop(IntPtr hwnd);
    [DllImport("user32", CharSet = CharSet.Unicode)] static extern IntPtr CreateWindowEx(uint ex, string cls, string text, uint style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32")] static extern IntPtr SendMessage(IntPtr hwnd, uint msg, IntPtr wp, IntPtr lp);
    [DllImport("user32")] static extern bool DestroyWindow(IntPtr hwnd);

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    public static void Run(TrayDropTarget target)
    {
        var thread = new Thread(() =>
        {
            Marshal.ThrowExceptionForHR(OleInitialize(IntPtr.Zero));
            var hwnd = CreateWindowEx(0x08080080, "STATIC", "", 0x80000100, 0, 0, 1, 1,
                IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
            try
            {
                if (SendMessage(hwnd, 0x84, IntPtr.Zero, IntPtr.Zero) != (IntPtr)1)
                    throw new Exception("Tray probe failed WM_NCHITTEST");
                Marshal.ThrowExceptionForHR(RegisterDragDrop(hwnd, target));
                Marshal.ThrowExceptionForHR(RevokeDragDrop(hwnd));
            }
            finally { DestroyWindow(hwnd); OleUninitialize(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
    }
}

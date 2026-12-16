namespace MyDrive;

// Explorer can send a release over the icon for a drag that began elsewhere.
// Only a press on this icon arms the next release. Expire lost presses.
internal sealed class TrayClick
{
    private long? pressed;
    public void Reset() => pressed = null;

    public bool Handle(int message, long now)
    {
        switch (message)
        {
            case 0x201: // WM_LBUTTONDOWN
                pressed = now;
                return false;
            case 0x202: // WM_LBUTTONUP
                bool clicked = pressed is long start && now - start is >= 0 and <= 1500;
                Reset();
                return clicked;
            case 0x401: // NIN_KEYSELECT
                Reset();
                return true;
            case 0x200: // WM_MOUSEMOVE
                return false;
            default: // Also consume the second down/up of a double-click.
                Reset();
                return false;
        }
    }
}

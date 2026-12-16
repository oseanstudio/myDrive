using MyDrive;

var click = new TrayClick();
void Check(int message, long time, bool expected = false)
{
    if (click.Handle(message, time) != expected)
        throw new System.Exception($"Unexpected tray action for {message:X} at {time}");
}

for (int i = 0; i < 100; i++) Check(0x200, i * 125);
Check(0x202, 12500); // Drag from another window ends here.
Check(0x201, 13000);
Check(0x200, 13010);
Check(0x202, 13020, true);
Check(0x203, 13040);
Check(0x202, 13060);
Check(0x201, 14000);
Check(0x202, 18000); // Lost release.
Check(0x201, 19000);
click.Reset(); // Taskbar recreated.
Check(0x202, 19010);
Check(0x204, 20000);
Check(0x205, 20010);
Check(0x401, 21000, true);
System.Console.WriteLine("Tray activation checks passed.");

int opens = 0;
var target = new TrayDropTarget((x, y) =>
{
    if (x == -400 && y == 800) opens++;
});
long point = 800L << 32 | unchecked((uint)-400);
uint effect = 3;
target.DragOver(1, point, ref effect);
target.DragEnter(new DragData(false), 1, point, ref effect);
target.DragEnter(new DragData(true), 0, point, ref effect);
if (opens != 0) throw new Exception("Non-file hover opened the popup");
target.DragEnter(new DragData(true), 1, point, ref effect);
target.DragOver(1, point, ref effect);
target.Drop(new DragData(true), 0, point, ref effect);
if (opens != 1 || effect != 0) throw new Exception("Expected one reveal and no file operation");
if (OperatingSystem.IsWindows()) OleCheck.Run(target);
Console.WriteLine("File hover checks passed.");

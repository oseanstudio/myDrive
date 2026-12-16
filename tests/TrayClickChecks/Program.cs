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

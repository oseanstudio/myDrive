namespace MyDrive;
// This test project never reads or writes the real user profile.
internal static class CoreBridge
{
    public static string DataDir { get; set; } = null!;
}

using System.Security.Cryptography;
using System.Text;

namespace MyDrive;

// Only fresh, validated web shortcuts selected by the link ledger enter this queue.
// The source and destination are explicit device identities, even across accounts.
public sealed record BlipPhoneRoute(string Owner, string Source, string Target)
{
    public bool Approved(BlipStatus status, Preferences preferences)
    {
        var approved = preferences.BlipAutoReceivePeers;
        return status.Authenticated && Owner.Equals(status.UserId + ":" + status.DeviceId, StringComparison.OrdinalIgnoreCase)
            && preferences.BlipAutoOpenAccount.Equals(status.UserId, StringComparison.OrdinalIgnoreCase)
            && new[] { Owner, Source, Target }.All(BlipTrustPolicy.ExactPeer)
            && new[] { Owner, Source, Target }.Distinct(StringComparer.OrdinalIgnoreCase).Count() == 3
            && approved.Contains(Source, StringComparer.OrdinalIgnoreCase)
            && approved.Contains(Target, StringComparer.OrdinalIgnoreCase);
    }

    public bool Matches(BlipTransfer transfer) => transfer.Direction == "Incoming" && transfer.ConfirmedComplete
        && transfer.LinkOnly && !transfer.Dismissed && Source.Equals(transfer.Peer, StringComparison.OrdinalIgnoreCase);
}

public sealed class BlipPhoneHandoff(string root)
{
    private long retryAfter;
    private static string Hash(string text) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
    private string Folder(BlipPhoneRoute route) => Path.Combine(root, Hash($"{route.Owner}|{route.Source}|{route.Target}"));

    public void Enqueue(BlipPhoneRoute route, BlipTransfer transfer, Uri url)
    {
        if (!route.Matches(transfer) || url.Scheme is not ("https" or "http") || url.UserInfo.Length != 0)
            throw new InvalidDataException("Invalid link handoff.");
        var folder = Folder(route);
        Directory.CreateDirectory(folder);
        // Reprocessing after a crash uses the same native transfer ID.
        var key = Hash(transfer.Id + "|" + url.AbsoluteUri);
        var id = new Guid(Convert.FromHexString(key[..32]));
        var path = Path.Combine(folder, id + ".url");
        if (File.Exists(path)) return;
        File.WriteAllText(path + ".tmp", "[InternetShortcut]\r\nURL=" + url.AbsoluteUri + "\r\n", Encoding.UTF8);
        File.Move(path + ".tmp", path);
    }

    public async Task<int> Tick(BlipSnapshot snapshot, BlipPhoneRoute route, bool enabled,
        Func<string, string, Task> send)
    {
        var folder = Folder(route);
        if (!Directory.Exists(folder)) return 0;
        var online = snapshot.Devices.Any(d => !d.History && d.Online == true &&
            d.Peer.Equals(route.Target, StringComparison.OrdinalIgnoreCase));
        int waiting = 0;
        foreach (var path in Directory.EnumerateFiles(folder, "*.url"))
        {
            string id = Path.GetFileNameWithoutExtension(path);
            if (!Guid.TryParseExact(id, "D", out _)) continue;
            var outgoing = snapshot.Transfers.FirstOrDefault(t => t.Direction == "Outgoing" &&
                t.Id.Equals(id, StringComparison.OrdinalIgnoreCase) && t.Peer.Equals(route.Target, StringComparison.OrdinalIgnoreCase));
            if (outgoing?.ConfirmedComplete == true)
            {
                File.Delete(path);
                continue;
            }
            waiting++;
            // Blip owns resumptions after dispatch. A timeout before its ID appears
            // can only retry the same ID, which the core rejects if already present.
            if (outgoing != null || !enabled || !online || Environment.TickCount64 < retryAfter) continue;
            retryAfter = Environment.TickCount64 + 15000;
            await send(id, path).ConfigureAwait(false);
        }
        return waiting;
    }
}

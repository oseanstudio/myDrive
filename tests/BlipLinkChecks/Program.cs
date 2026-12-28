using MyDrive;
using System.Text.Json;
if(args.Length!=1)throw new ArgumentException("Expected a scratch directory");
string root=Path.Combine(Path.GetFullPath(args[0]),Guid.NewGuid().ToString("N"));Directory.CreateDirectory(root);
var checks=new List<string>();void Check(bool condition,string name){if(!condition)throw new Exception(name);checks.Add(name);}
CoreBridge.DataDir = root;
File.WriteAllText(Path.Combine(root, "preferences.json"), """
    {"BlipAutoOpenLinks":false,"BlipAutoConnectDesktop":false,"SyncthingConfigPath":"keep-existing","BlipRelayEnabled":true}
    """);
var loaded = Preferences.Current;
Check(loaded.BlipAutoOpenLinks && loaded.BlipAutoConnectDesktop,
    "Windows startup enables approved links and background Blip even with legacy flags off");
Check(loaded.SyncthingConfigPath == "keep-existing" && loaded.BlipRelayEnabled,
    "startup loads existing sync and relay settings from the saved profile");
var migrated=JsonSerializer.Deserialize<Preferences>("{\"Theme\":\"Dark\",\"SyncthingConfigPath\":\"keep-existing\"}")!;
Check(migrated.BlipAutoOpenLinks&&migrated.BlipAutoConnectDesktop&&migrated.SyncthingConfigPath=="keep-existing","older preferences enable desktop watching and browser opening without losing sync settings");
Check(!migrated.BlipRelayEnabled,"upgrading does not opt this computer into automatic handoff");
string file=Path.Combine(root,"Received link.url");await File.WriteAllTextAsync(file,"[InternetShortcut]\r\nURL=https://example.com/?test=blip&literal=a%3Bb\r\nIconFile=ignored.exe");
var browser=new List<string>();string ledger=Path.Combine(root,"opened-links.json");
var opener=new BlipLinkOpener(ledger,url=>{browser.Add(url.AbsoluteUri);return Task.CompletedTask;});
var status=new BlipStatus{Authenticated=true,UserId=Guid.NewGuid().ToString(),DeviceId=Guid.NewGuid().ToString()};
BlipTransfer Transfer(string state="Completed",string direction="Incoming",string? path=null)=>new(){Id=Guid.NewGuid().ToString(),Status=state,Completed=state=="Completed",Direction=direction,LinkFiles=new(){path??file}};
var old=Transfer();await opener.ProcessAsync(status,new[]{old},true,candidate=>true);Check(browser.Count==0,"initial attachment skips old transfer history");
var pending=Transfer("Pending");await opener.ProcessAsync(status,new[]{old,pending},true,candidate=>true);Check(browser.Count==0,"pending links never open before completion");
pending.Status="Completed";pending.Completed=true;await opener.ProcessAsync(status,new[]{old,pending},true,candidate=>true);Check(browser.Count==1&&browser[0].StartsWith("https://example.com/"),"new completed incoming URL launches the browser callback");
await Task.WhenAll(Enumerable.Range(0,5).Select(_=>opener.ProcessAsync(status,new[]{old,pending},true,candidate=>true)));Check(browser.Count==1,"concurrent repeated snapshots open a link once");
var next=Transfer();await opener.ProcessAsync(status,new[]{old,pending,next},true,candidate=>true);Check(browser.Count==2,"a deliberate new transfer of the same URL can open again");
var outgoing=Transfer(direction:"Outgoing");var error=Transfer();error.HasError=true;var mismatch=Transfer();mismatch.Completed=false;
await opener.ProcessAsync(status,new[]{outgoing,error,mismatch},true,candidate=>true);Check(browser.Count==2,"outgoing errors and inconsistent completion never launch");
var disabled=Transfer();await opener.ProcessAsync(status,new[]{disabled},false,candidate=>true);await opener.ProcessAsync(status,new[]{disabled},true,candidate=>true);Check(browser.Count==2,"disabled transfers do not replay when enabled");
var restarted=new BlipLinkOpener(ledger,url=>{browser.Add(url.AbsoluteUri);return Task.CompletedTask;});
await restarted.ProcessAsync(status,Array.Empty<BlipTransfer>(),true,candidate=>true);await restarted.ProcessAsync(status,new[]{pending},true,candidate=>true);Check(browser.Count==2,"persisted claims prevent replay after restart even when history returns late");
Check(!File.ReadAllText(ledger).Contains("example.com")&&!File.ReadAllText(ledger).Contains(pending.Id),"ledger stores hashes without URLs or transfer identifiers");
string late=Path.Combine(root,"late.url");var waiting=Transfer(path:late);await opener.ProcessAsync(status,new[]{waiting},true,candidate=>true);await File.WriteAllTextAsync(late,"[InternetShortcut]\nURL=https://example.org/late");await opener.ProcessAsync(status,new[]{waiting},true,candidate=>true);Check(browser.Count==3,"a completed transfer waits for its shortcut file to become readable");
var invalid=new[]{"file:///C:/Windows/notepad.exe","javascript:alert(1)","ms-settings:privacy","https://user:password@example.com/","https://example.com/\\bad"};
foreach(string url in invalid){await File.WriteAllTextAsync(late,"[InternetShortcut]\nURL="+url);Check(await BlipLinkOpener.ReadShortcutAsync(late)==null,"rejects "+url.Split(':')[0]+" or malformed target");}
await File.WriteAllTextAsync(late,"[Other]\nURL=https://example.com/");Check(await BlipLinkOpener.ReadShortcutAsync(late)==null,"only the InternetShortcut URL field is used");
await File.WriteAllTextAsync(late,"[InternetShortcut]\nURL=https://example.com/\nURL=https://example.org/");Check(await BlipLinkOpener.ReadShortcutAsync(late)==null,"ambiguous shortcut targets are rejected");
string webloc=Path.Combine(root,"Mac.webloc");await File.WriteAllTextAsync(webloc,"<?xml version=\"1.0\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict><key>URL</key><string>https://example.net/mac?a=1&amp;b=2</string></dict></plist>");
Check((await BlipLinkOpener.ReadShortcutAsync(webloc))?.Host=="example.net","Apple web locations parse without fetching their DTD");
Check(await BlipLinkOpener.ReadShortcutAsync(@"\\server\share\link.url")==null,"network shortcut paths are not read");
int attempts=0;var failure=new BlipLinkOpener(Path.Combine(root,"failed.json"),_=>{attempts++;throw new IOException("fixture");});
await failure.ProcessAsync(status,Array.Empty<BlipTransfer>(),true,candidate=>true);await failure.ProcessAsync(status,new[]{next},true,candidate=>true);Check(failure.LastError.Length>0,"browser failure is visible");await failure.ProcessAsync(status,new[]{next},true,candidate=>true);Check(attempts==1,"failed browser dispatch does not loop");
var unapproved=Transfer();int deniedOpens=0;
var deny=new BlipLinkOpener(Path.Combine(root,"deny.json"),_=>{deniedOpens++;return Task.CompletedTask;});
await deny.ProcessAsync(status,Array.Empty<BlipTransfer>(),true);
await deny.ProcessAsync(status,new[]{unapproved},true);
await deny.ProcessAsync(status,new[]{unapproved},true,candidate=>true);
Check(deniedOpens==0,"missing sender policy denies opening and later approval never replays old links");
var remoteAccount = Guid.NewGuid().ToString();
var phone = remoteAccount + ":" + Guid.NewGuid();
var mac = remoteAccount + ":" + Guid.NewGuid();
var route = new BlipPhoneRoute(status.UserId + ":" + status.DeviceId, phone, mac);
var prefs = new Preferences { BlipAutoOpenAccount = status.UserId, BlipAutoReceivePeers = [phone, mac] };
Check(route.Approved(status, prefs), "individually approved phone and Mac on another account");
prefs.BlipAutoReceivePeers.Remove(mac);
Check(!route.Approved(status, prefs), "revoking the destination blocks forwarding");
var spool = Path.Combine(root, "queue");
var queue = new BlipPhoneHandoff(spool);
var relayLedger = new BlipLinkOpener(Path.Combine(root,"relay.json"), _ => throw new Exception("local open"));
var link = Transfer(); link.Peer = phone; link.LinkOnly = true;
var history = Transfer(); history.Peer = phone; history.LinkOnly = true;
var mixed = Transfer(); mixed.Peer = phone;
var other = Transfer(); other.Peer = mac; other.LinkOnly = true;
await relayLedger.ProcessAsync(status,[history],false,null,route,queue);
await relayLedger.ProcessAsync(status,[history,mixed,other],false,null,route,queue);
Check(!Directory.Exists(spool),"no history, mixed transfers or other phones forwarded");
await relayLedger.ProcessAsync(status,[history,link],false,null,route,queue);
await relayLedger.ProcessAsync(status,[link],false,null,route,queue);
var staged = Directory.GetFiles(spool,"*.url",SearchOption.AllDirectories).Single();
Check((await BlipLinkOpener.ReadShortcutAsync(staged))?.Host == "example.com", "valid link queued exactly once");
var destination = new BlipDevice { Peer=mac, Online=false };
var snap = new BlipSnapshot(status,[destination],[]);
int sent = 0;
Task Dispatch(string id,string path) { sent++; snap.Transfers.Add(new() { Peer=mac, Id=id, Direction="Outgoing", Status="Active" }); return Task.CompletedTask; }
await queue.Tick(snap,route,true,Dispatch);
destination.Online = true;
await queue.Tick(snap,route,false,Dispatch);
Check(sent==0 && File.Exists(staged),"offline and paused queues preserve payload");
queue = new BlipPhoneHandoff(spool);
await queue.Tick(snap,route,true,Dispatch);
await new BlipPhoneHandoff(spool).Tick(snap,route,true,Dispatch);
Check(sent==1 && File.Exists(staged),"restart forwards once when online");
snap.Transfers.Single().Status = "Completed";
await queue.Tick(snap,route,true,Dispatch);
Check(File.Exists(staged),"partial completion cannot trigger cleanup");
snap.Transfers.Single().Completed = true;
await queue.Tick(snap,route,true,Dispatch);
Check(!File.Exists(staged) && File.Exists(file),"confirmed delivery cleans only the private copy");
var dismissed = new List<string>();
var notices = new BlipLinkOpener(Path.Combine(root,"notices.json"), _ => Task.CompletedTask);
await notices.ProcessAsync(status,[],true,_=>true,onOpened:dismissed.Add);
var web = Transfer(); web.LinkOnly = true;
await notices.ProcessAsync(status,[web,mixed],true,_=>true,onOpened:dismissed.Add);
await notices.ProcessAsync(status,[web,mixed],true,_=>true,onOpened:dismissed.Add);
Check(dismissed.SequenceEqual(new[] { web.Id }),"only the successfully opened link notice closes once, mixed file notices remain");
var failureNotice = new BlipLinkOpener(Path.Combine(root,"failnotice.json"), _ => throw new IOException());
await failureNotice.ProcessAsync(status,[],true,_=>true,onOpened:dismissed.Add);
await failureNotice.ProcessAsync(status,[web],true,_=>true,onOpened:dismissed.Add);
Check(dismissed.Count == 1, "failed browser launch leaves its notification visible");

int historyOpens = 0;
var cached = new BlipLinkOpener(Path.Combine(root, "history.json"), _ => { historyOpens++; return Task.CompletedTask; });
var baseline = Enumerable.Range(0, 2100).Select(_ => Transfer()).ToArray();
baseline[0].Id = baseline[0].Id.ToUpperInvariant();
await cached.ProcessAsync(status, baseline, true, _ => true);
await cached.ProcessAsync(status, baseline, true, _ => true);
var recent = baseline.Take(100).ToArray();
await cached.ProcessAsync(status, recent, true, _ => true);
long start = GC.GetAllocatedBytesForCurrentThread();
await cached.ProcessAsync(status, recent, true, _ => true);
long allocated = GC.GetAllocatedBytesForCurrentThread() - start;
Check(historyOpens == 0 && cached.LastError == "", "oversized history and mixed-case IDs stay skipped");
Check(allocated < 16 * 1024, "an idle poll of 100 skipped transfers avoids per-transfer hash allocations");

var otherDevice = new BlipStatus { Authenticated = true, UserId = status.UserId, DeviceId = Guid.NewGuid().ToString() };
await cached.ProcessAsync(otherDevice, [], true, _ => true);
await cached.ProcessAsync(otherDevice, [baseline[0]], true, _ => true);
Check(historyOpens == 1, "a different device can receive an ID skipped in the previous session");
await cached.ProcessAsync(status, [], true, _ => true);
await cached.ProcessAsync(status, [baseline[0]], true, _ => true);
cached.ResetSession();
var afterReset = Transfer();
await cached.ProcessAsync(status, [afterReset], true, _ => true);
await cached.ProcessAsync(status, [afterReset], true, _ => true);
Check(historyOpens == 1 && cached.LastError == "", "returning to an earlier device and reconnecting never replays history");
var inbox = Directory.CreateDirectory(Path.Combine(root,"inbox")).FullName;
status.DownloadsDirectory = inbox;
BlipTransfer ReceivedUrl(string path)
{
    File.Copy(file, path);
    var t = Transfer(path:path);
    t.LinkOnly = true;
    t.ReceivedItems.Add(new() { Name="Link.url", Path=path, Size=new FileInfo(path).Length });
    return t;
}
var received = ReceivedUrl(Path.Combine(inbox,"Link (2).URL"));
var denied = ReceivedUrl(Path.Combine(inbox,"denied.url"));
var elsewhere = ReceivedUrl(Path.Combine(root,"outside.url"));
var replaced = ReceivedUrl(Path.Combine(inbox,"replaced.url"));
var failed = ReceivedUrl(Path.Combine(inbox,"failed.url"));
int opens = 0;
var cleanup = new BlipLinkOpener(Path.Combine(root,"cleanup.json"), async url =>
{
    opens++;
    if (opens==3) await File.WriteAllTextAsync(replaced.LinkFiles[0], "replacement");
    if (opens==4) throw new IOException("No browser");
});
await cleanup.ProcessAsync(status,[],true,_=>true);
var batch = new[]{received,denied,elsewhere,replaced,failed};
await cleanup.ProcessAsync(status,batch,true,t=>t!=denied);
Check(!File.Exists(received.LinkFiles[0]),"opened incoming .url does not remain in Downloads");
Check(new[]{denied,elsewhere,replaced,failed}.All(t=>File.Exists(t.LinkFiles[0])) && File.Exists(file),
    "keep denied, outside, replaced and failed links and the original");
File.WriteAllText(received.LinkFiles[0],"replacement");
await cleanup.ProcessAsync(status,batch,true,_=>true);
Check(opens==4 && File.Exists(received.LinkFiles[0]),"repeated snapshots never remove a replacement or reopen a URL");
Console.WriteLine(JsonSerializer.Serialize(new{ok=true,checks},new JsonSerializerOptions{WriteIndented=true}));

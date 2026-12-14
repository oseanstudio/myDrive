using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using System.Text.Json;

namespace MyDrive;

public sealed partial class MainWindow
{
    private volatile bool managingRelay;
    private async Task RelayManager()
    {
        if (diagnosticMode || managingRelay || blipSnapshot?.Status.Authenticated != true) return;
        managingRelay = true;
        var owner = BlipOwner;
        var prefs = Preferences.Current;
        string[] Approved() => owner.StartsWith(prefs.BlipAutoOpenAccount + ":", StringComparison.OrdinalIgnoreCase)
            ? prefs.BlipAutoReceivePeers.ToArray() : [];
        var panel = new StackPanel { Spacing=7, MaxWidth=compact?270:450 };
        var message = Text("Connecting to the relay account…",12);
        panel.Children.Add(message);
        var dialog = new ContentDialog { XamlRoot=root.XamlRoot, Title="Automatic handoff",
            Content=new ScrollViewer { Content=panel, MaxHeight=compact?220:440, HorizontalScrollBarVisibility=ScrollBarVisibility.Disabled }, CloseButtonText="Close" };
        bool closed=false, running=false, editSenders=false;
        var timer = new DispatcherTimer { Interval=TimeSpan.FromSeconds(3) };
        var activity = Text("",12);
        var health = Text("",12);
        async Task<JsonElement> Request(string op="inspect",string text="",string receiver="",string destination="",string preferred="",string[]? sources=null,string label="")
        {
            if (closed || owner != BlipOwner) throw new IOException("Account changed. Reopen handoff settings.");
            if (!standby.IsRunning) await standby.StartAsync();
            if (closed || owner != BlipOwner) throw new IOException("Reopen handoff settings.");
            var input=JsonSerializer.Serialize(new { op,text,primary=owner,approved=Approved(),receiver,destination,preferred,sources,label,
                desktop=blip.UsesDesktopSession,alternate=prefs.BlipAlternateProfile });
            return await standby.CommandAsync("standby-manage",input:input);
        }
        async Task Guard(Func<Task> action)
        {
            if (running || closed) return;
            running=true;
            try { await action(); }
            catch(Exception e) { message.Text=e.Message; if(panel.Children.Count==1) panel.Children.Add(QuickButton("Try again",()=>_=Guard(Load))); }
            finally { running=false; }
        }
        void Update(JsonElement data)
        {
            if (!data.GetProperty("authenticated").GetBoolean()) return;
            var route=data.GetProperty("route");
            var devices=data.GetProperty("devices").Deserialize<List<BlipDevice>>()!;
            string Device(string field)
            {
                var peer=route.GetProperty(field).GetString();
                var item=devices.Find(d=>d.Peer==peer);
                return item==null?"Unavailable":item.Name+" · "+(item.Online==true?"online":item.Online==false?"offline":"unknown");
            }
            health.Text=route.ValueKind!=JsonValueKind.Object?"No destination configured":
                (prefs.BlipRelayEnabled?(data.GetProperty("ready").GetBoolean()?"Enabled":"Check permissions"):"Paused")+
                " · "+Device("destination")+"\n"+(route.GetProperty("preferred").ValueKind==JsonValueKind.String?"Backup after "+Device("preferred"):"First relay");
            var lines=data.GetProperty("activity").EnumerateArray().Take(12).Select(row=>
                $"{DateTimeOffset.FromUnixTimeMilliseconds(row.GetProperty("time").GetInt64()).LocalDateTime:g} · {row.GetProperty("id").GetString()![^6..]}\n{row.GetProperty("stage").GetString()}");
            activity.Text=string.Join("\n",lines);
            if(activity.Text.Length==0) activity.Text="No recent handoffs";
        }
        async Task Load()
        {
            timer.Stop();
            var data=await Request();
            if(closed) return;
            panel.Children.Clear();
            panel.Children.Add(message);
            if(!data.GetProperty("authenticated").GetBoolean())
            {
                message.Text="1 · Connect the destination account\nEnter the other computer's Blip email. Your local account stays signed in.";
                var email=new TextBox { Header="Destination email" };
                var code=new PasswordBox { Header="Verification code" };
                panel.Children.Add(email);
                panel.Children.Add(QuickButton("Send code",()=>_=Guard(async()=>{
                    await Request("login",email.Text.Trim()); message.Text="Enter the code sent to the destination mailbox.";code.Focus(FocusState.Programmatic);
                })));
                panel.Children.Add(code);
                panel.Children.Add(QuickButton("Verify",()=>_=Guard(async()=>{
                    await Request("verify",code.Password.Trim());code.Password="";await Load();
                }),true));
                return;
            }
            var receiver=data.GetProperty("receiver").GetString()!;
            var route=data.GetProperty("route");
            bool saved=route.ValueKind==JsonValueKind.Object;
            message.Text=$"Relay device · {receiver[^6..]}\nOn the destination, approve this device under Sender permissions. On your phone, send to the destination person.";
            panel.Children.Add(health);
            panel.Children.Add(QuickButton("Check connection",()=>_=Guard(async()=>{
                var check=await Request("check");
                Update(check);
                message.Text=check.GetProperty("check").GetString()+" "+DateTime.Now.ToShortTimeString();
            })));
            var devices=data.GetProperty("devices").Deserialize<List<BlipDevice>>()!;
            ComboBox Picker(string caption,string key,bool first)
            {
                var box=new ComboBox { Header=caption,HorizontalAlignment=HorizontalAlignment.Stretch,PlaceholderText="Choose a computer" };
                AutomationProperties.SetName(box,caption);
                if(first){box.Items.Add(new ComboBoxItem{Content="First available relay",Tag=""});box.SelectedIndex=0;}
                foreach(var d in devices)
                {
                    var item=new ComboBoxItem{ Content=d.Name+" · "+d.Peer[^6..],Tag=d.Peer };
                    box.Items.Add(item);
                    if(saved && route.GetProperty(key).GetString()==d.Peer)box.SelectedItem=item;
                }
                panel.Children.Add(box);return box;
            }
            var target=Picker("2 · Destination","destination",false);
            var priority=Picker("Try this relay first","preferred",true);
            var name=new TextBox { Header="Relay name in Blip", Text=saved?data.GetProperty("name").GetString()??"":"", PlaceholderText="Destination via "+Environment.MachineName, MaxLength=100 };
            panel.Children.Add(name);
            panel.Children.Add(Text("3 · Approved senders",13,true));
            var choices=new Dictionary<string,CheckBox>();
            foreach(var peer in Approved().Distinct().Where(BlipTrustPolicy.ExactPeer))
            {
                var device=blipSnapshot?.Devices.Find(d=>d.Peer==peer);
                var label=device==null?"Approved device":BlipDeviceName(device);
                var box=new CheckBox{Content=label+" · "+peer[^6..],IsChecked=saved && route.GetProperty("sources").EnumerateArray().Any(s=>s.GetString()==peer)};
                choices[peer]=box;panel.Children.Add(box);
            }
            panel.Children.Add(QuickButton("Edit sender permissions",()=>{ if(!running){ editSenders=true;dialog.Hide(); }}));
            if(choices.Count==0)panel.Children.Add(Text("Enable Receive files for your phone under Sender permissions, then reopen this panel.",12));
            panel.Children.Add(QuickButton("Save and enable",()=>_=Guard(async()=>{
                if(target.SelectedItem is not ComboBoxItem {Tag:string dest} || priority.SelectedItem is not ComboBoxItem {Tag:string prior} || prior==dest)
                    throw new IOException("Choose a destination different from the preferred relay.");
                var selected=choices.Where(k=>k.Value.IsChecked==true).Select(k=>k.Key).ToArray();
                if(selected.Length==0) throw new IOException("Select an approved sender.");
                var label=name.Text.Trim();
                if(!saved && label.Length==0)label=devices.Single(d=>d.Peer==dest).Name+" via "+Environment.MachineName;
                if(saved && label==data.GetProperty("name").GetString())label="";
                var result=await Request("save",receiver:receiver,destination:dest,preferred:prior,sources:selected,label:label);
                if(owner!=BlipOwner) return;
                prefs.BlipRelayEnabled=true;Preferences.Save();retryStandby=0;
                await Load();
                message.Text="Saved · "+receiver[^6..]+". Approve this device on the destination."+(label.Length>0&&!result.GetProperty("renamed").GetBoolean()?" Name update failed.":"");
            }),true));
            if(saved)panel.Children.Add(QuickButton(prefs.BlipRelayEnabled?"Pause handoff":"Resume handoff",()=>_=Guard(async()=>{
                if(owner!=BlipOwner)return;
                prefs.BlipRelayEnabled=!prefs.BlipRelayEnabled; Preferences.Save();retryStandby=0;
                await Load();
            })));
            if(saved)
            {
                var remove=QuickButton("Remove route",()=>{});
                var confirm=new MenuFlyout();
                var item=new MenuFlyoutItem{Text="Remove route and keep sign-in"};
                item.Click+=(_,_)=>_=Guard(async()=>{await Request("remove",receiver:receiver);await Load();});
                confirm.Items.Add(item);remove.Flyout=confirm;panel.Children.Add(remove);
            }
            panel.Children.Add(Text("Recent handoffs",13,true));panel.Children.Add(activity);
            Update(data);timer.Start();
        }
        timer.Tick+=(_,_)=>_=Guard(async()=>Update(await Request()));
        dialog.Opened+=(_,_)=>_=Guard(Load);
        try { await ShowDialog(dialog); }
        finally {
            closed=true;timer.Stop();managingRelay=false;
            if(!prefs.BlipRelayEnabled || !File.Exists(Path.Combine(standby.ProfileDirectory,"route.json")))await standby.StopAsync();
        }
        if(editSenders && owner==BlipOwner)
        {
            await ChooseLinkSenders();
            if(owner==BlipOwner) await RelayManager();
        }
    }
}

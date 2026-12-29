import Foundation
@main struct BlipPolicySmoke {
    static func main() throws {
        let account="11111111-1111-4111-8111-111111111111", device="22222222-2222-4222-8222-222222222222"
        let peer=account+":"+device
        let policy=BlipPolicy(account:account,peers:[peer])
        let incoming=BlipTransfer(transfer_id:UUID().uuidString,peer:peer,direction:"Incoming",status:"Invited",completed:false,has_error:false,link_files:[],link_only:true)
        precondition(policy.autoReceive(incoming,account:account))
        let invited=BlipTransfer(transfer_id:UUID().uuidString,peer:peer,direction:"Incoming",status:"Invited",completed:false,has_error:false,link_files:[],link_only:true);precondition(policy.autoReceive(invited,account:account))
        precondition(!BlipPolicy().allows(incoming,account:account))
        precondition(!policy.allows(incoming,account:device))
        precondition(!BlipPolicy.exactPeer("Known laptop"))
        let accepted=BlipTransfer(transfer_id:UUID().uuidString,peer:peer,direction:"Incoming",status:"Pending",completed:false,has_error:false,link_files:[],link_only:true);precondition(!policy.autoReceive(accepted,account:account))
        let normal=BlipTransfer(transfer_id:UUID().uuidString,peer:peer,direction:"Incoming",status:"Invited",completed:false,has_error:false,link_files:[],link_only:false)
        precondition(!policy.autoReceive(normal,account:account))
        let filePolicy=BlipPolicy(account:account,files:[peer]);precondition(filePolicy.autoReceive(normal,account:account,openLinks:false));precondition(!filePolicy.allows(normal,account:account))
        let legacy=try JSONDecoder().decode(BlipPolicy.self,from:Data("{\"account\":\"\(account)\",\"peers\":[\"\(peer)\"]}".utf8));precondition(legacy.files.isEmpty&&legacy.peers.contains(peer))
        precondition(legacy.clipboard.isEmpty && !legacy.allowsClipboard(incoming, account: account))
        let clipboard = BlipPolicy(account: account, clipboard: [peer])
        let restoredClipboard = try JSONDecoder().decode(BlipPolicy.self, from: JSONEncoder().encode(clipboard))
        precondition(restoredClipboard.allowsClipboard(incoming, account: account))
        precondition(!restoredClipboard.allowsClipboard(incoming, account: device))
        precondition(!restoredClipboard.autoReceive(incoming, account: account))
        precondition(!restoredClipboard.allows(incoming, account: account))
        // /var is a system symlink on macOS; use an isolated cache fixture with no symlink ancestors.
        let root=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/myDrive-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let file=root.appendingPathComponent("test.url")
        let catalog=try BlipContactStore(root.appendingPathComponent("senders.json"))
        let contactSaved=try catalog.merge(account:account,selfPeer:account+":"+account,peers:[BlipPeer(peer:peer,name:"Studio Mac",name_known:true)],transfers:[incoming],approved:[])
        precondition(contactSaved.count==1)
        let restored=try BlipContactStore(root.appendingPathComponent("senders.json")).merge(account:account,selfPeer:account+":"+account,peers:[],transfers:[incoming],approved:[])
        precondition(restored.first?.name=="Studio Mac")
        try catalog.setNickname(account:account,peer:peer,name:"Travel MacBook")
        let renamed=try BlipContactStore(root.appendingPathComponent("senders.json")).merge(account:account,selfPeer:account+":"+account,peers:[BlipPeer(peer:peer,name:"Remote name",name_known:true)],transfers:[incoming],approved:[])
        precondition(renamed.first?.displayName=="Travel MacBook" && renamed.first?.peer==peer)
        let unnamed = BlipPeer(peer: peer, name: "Phone", online: false, can_relay: false, name_known: false, kind: "Phone", user_name: "Studio tester")
        precondition(unnamed.displayName == "Phone" &&
                     !unnamed.hasDeviceName && unnamed.contactName == "Studio tester")
        precondition(unnamed.recipientCaption(account: device, device: unnamed.displayName,
                                              person: unnamed.contactName, distinguish: false) == "Studio tester")
        precondition(unnamed.recipientCaption(account: device, device: unnamed.displayName,
                                              person: unnamed.contactName, distinguish: true) == "Studio tester · Phone")
        let owned = BlipPeer(peer: account + ":" + UUID().uuidString, name: "Mac", name_known: true, user_name: "Fixture user")
        precondition(owned.recipientCaption(account: account, device: owned.displayName, person: owned.contactName,
                                            distinguish: true) == "Mac")
        let remembered = try BlipContactStore(root.appendingPathComponent("senders.json"))
            .merge(account: account, selfPeer: account + ":" + account, peers: [unnamed], transfers: [], approved: [])
        precondition(remembered.first?.name == "Remote name" && remembered.first?.online == false && remembered.first?.can_relay == false)
        let historical = try BlipContactStore(root.appendingPathComponent("senders.json"))
            .merge(account: account, selfPeer: account + ":" + account,
                   peers: [BlipPeer(peer: peer, name: "Previous device", history: true)], transfers: [], approved: [])
        precondition(historical.first?.contactName == "Studio tester" && historical.first?.kind == "Phone")
        let alternate = try BlipContactStore(root.appendingPathComponent("senders.json"))
        let otherOwner = UUID().uuidString
        let otherIdentity = otherOwner + ":" + UUID().uuidString
        let hidden = BlipPeer(peer: peer, name: "Phone", online: true, kind: "Phone")
        let names = try alternate.merge(account: otherOwner, selfPeer: otherIdentity,
                                        peers: [hidden], transfers: [], approved: [])
        precondition(names.count == 1 && names.first?.name == "Remote name")
        precondition(names.first?.online == true && names.first?.contactName == nil && names.first?.nickname == nil)
        for target in ["file:///private/data","javascript:alert(1)","https://name:password@example.com/"] {
            try Data("[InternetShortcut]\nURL=\(target)".utf8).write(to:file)
            precondition(BlipWebLink.read(file.path)==nil)
        }
        try Data("[InternetShortcut]\nURL=https://example.com/".utf8).write(to:file)
        precondition(BlipWebLink.read(file.path)?.host=="example.com")
        let linked=root.appendingPathComponent("linked.url")
        try FileManager.default.createSymbolicLink(at:linked,withDestinationURL:file)
        precondition(BlipWebLink.read(linked.path)==nil)
        let received=BlipReceivedItem(name:"test.url",path:file.path,size:32)
        var complete=BlipTransfer(transfer_id:UUID().uuidString,peer:peer,direction:"Incoming",status:"Completed",completed:true,has_error:false,link_files:[],link_only:true)
        complete.received_items=[received]
        precondition(BlipReceivedPath.url(received,in:complete)?.path==file.path)
        var pending=incoming;pending.received_items=[received];precondition(BlipReceivedPath.url(received,in:pending)==nil)
        let linkedItem=BlipReceivedItem(name:"linked.url",path:linked.path,size:32);complete.received_items=[linkedItem];precondition(BlipReceivedPath.url(linkedItem,in:complete)==nil)
        let remoteItem=BlipReceivedItem(name:"remote.url",path:"file://server/share/test.url",size:32);complete.received_items=[remoteItem];precondition(BlipReceivedPath.url(remoteItem,in:complete)==nil)
        let downloaded = root.appendingPathComponent("Link (1).URL")
        let payload = Data("[InternetShortcut]\nURL=https://example.com/".utf8)
        try payload.write(to: downloaded)
        complete.received_items = [BlipReceivedItem(name:"Link.url",path:downloaded.path,size:Int64(payload.count))]
        precondition(ReceivedShortcut.capture(downloaded.path, transfer: complete, inbox: root.appendingPathComponent("other")) == nil)
        let opened = ReceivedShortcut.capture(downloaded.path, transfer: complete, inbox: root)!
        precondition(FileManager.default.fileExists(atPath: downloaded.path))
        opened.discard()
        precondition(!FileManager.default.fileExists(atPath: downloaded.path))
        try payload.write(to: downloaded)
        let replaced = ReceivedShortcut.capture(downloaded.path, transfer: complete, inbox: root)!
        try Data("different".utf8).write(to: downloaded)
        replaced.discard()
        precondition(FileManager.default.fileExists(atPath: downloaded.path))
        let ledger=root.appendingPathComponent("claims.json"), claims=try BlipClaims(ledger)
        let first = try claims.claim("fixture-claim"), repeated = try BlipClaims(ledger).claim("fixture-claim")
        precondition(first && !repeated)
        let storedKeys = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: ledger))
        precondition(storedKeys == ["8ac6e4bb9b54d3fe7cb1823694feeb21852a7c258e702df107f264ccf62a1ffd"])
        var revoked = BlipTransfer(transfer_id: UUID().uuidString, peer: peer, direction: "Incoming", status: "Cancelled", completed: false, has_error: true, link_files: [], link_only: true)
        revoked.error_code = 402
        precondition(revoked.revokedInvitation && !revoked.failedIncoming && !claims.shouldNotify(revoked, owner: account))
        var failed = revoked
        failed.error_code = 503
        precondition(failed.failedIncoming && claims.shouldNotify(failed, owner: account))
        try claims.dismissFailure(failed, owner: account)
        let restoredClaims = try BlipClaims(ledger)
        precondition(!restoredClaims.shouldNotify(failed, owner: account))
        precondition(restoredClaims.shouldNotify(failed, owner: device))
        precondition(restoredClaims.shouldNotify(incoming, owner: account))
        precondition(claims.shouldNotify(complete, owner: account))
        try claims.recordOpenedLink(complete, owner: account)
        let restarted = try BlipClaims(ledger)
        func delivery(_ id: String) -> BlipTransfer {
            BlipTransfer(transfer_id:id,peer:peer,direction:"Incoming",status:"Completed",completed:true,has_error:false,link_files:["relocated.url"],link_only:true)
        }
        complete = delivery(complete.id.lowercased())
        precondition(restarted.handledLink(complete, owner: account))
        precondition(!restarted.shouldNotify(complete, owner: account))
        precondition(!restarted.handledLink(complete, owner: "different"))
        complete = delivery(UUID().uuidString)
        precondition(restarted.shouldNotify(complete, owner: account))
        complete.dismissed = true
        precondition(!restarted.shouldNotify(complete, owner: account))
        complete.dismissed = false
        try restarted.claim(account + ":skip:" + complete.id)
        precondition(!restarted.shouldNotify(complete, owner: account))
        let historyFile = root.appendingPathComponent("history.json")
        let history = try BlipClaims(historyFile)
        let older = delivery("Old-A"), recent = delivery("New-B")
        let historyRows = [older, incoming, failed, recent, older]
        // Block the write to exercise retry without altering permissions or the real profile.
        try FileManager.default.createDirectory(at: historyFile, withIntermediateDirectories: false)
        do {
            try history.skipHistory(historyRows, owner: peer)
            preconditionFailure("Expected a failed save")
        } catch {
            precondition(history.shouldNotify(older, owner: peer) && history.shouldNotify(recent, owner: peer))
        }
        try FileManager.default.removeItem(at: historyFile)
        try history.claim("unrelated")
        try history.skipHistory(historyRows, owner: peer)
        let loaded = try BlipClaims(historyFile)
        precondition(loaded.contains("unrelated") && loaded.contains(peer + ":skip:Old-A"))
        precondition(!loaded.shouldNotify(older, owner: peer) && !loaded.shouldNotify(recent, owner: peer))
        precondition(loaded.shouldNotify(older, owner: device))
        precondition(!loaded.contains(peer + ":skip:" + incoming.id) && !loaded.contains(peer + ":skip:" + failed.id))
        try FileManager.default.removeItem(at: historyFile)
        try loaded.skipHistory(historyRows, owner: peer)
        precondition(!FileManager.default.fileExists(atPath: historyFile.path), "No write for unchanged history")
        let saved = try String(contentsOf:ledger,encoding:.utf8); precondition(!saved.contains("fixture-claim"))
        print("Blip trust, parser and persisted-claim checks passed")
    }
}

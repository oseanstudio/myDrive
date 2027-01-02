import Foundation
import CryptoKit

struct BlipPeer: Identifiable, Codable, Equatable {
    let peer: String
    var name: String
    var contact: String? = nil
    var history: Bool? = nil
    var online: Bool? = nil
    var can_relay: Bool? = nil
    var name_known: Bool? = nil
    var kind: String? = nil
    var user_name: String? = nil
    var nickname: String? = nil
    var recent: Bool? = nil
    var isPerson: Bool {
        peer.hasSuffix(":") && UUID(uuidString: String(peer.dropLast())) != nil
    }
    var hasRegisteredName: Bool {
        name_known == true && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var hasDeviceName: Bool { hasRegisteredName || nickname?.isEmpty == false }
    var contactName: String? { user_name.flatMap { $0.isEmpty ? nil : $0 } ?? contact }
    var displayName: String {
        if let nickname, !nickname.isEmpty { return nickname }
        if hasRegisteredName { return name }
        let type = kind.flatMap { $0.isEmpty ? nil : $0 } ?? name
        return ["Phone", "Tablet", "Laptop", "Desktop"].contains(type) ? type : "Device"
    }
    func recipientCaption(account: String, device: String, person: String?, distinguish: Bool) -> String {
        guard peer.split(separator: ":").first?.lowercased() != account.lowercased(),
              let person, !person.isEmpty else { return device }
        return distinguish && person.localizedCaseInsensitiveCompare(device) != .orderedSame
            ? person + " · " + device : person
    }
    var id: String { peer }
}
struct BlipReceivedItem:Identifiable,Codable,Equatable {
    let name:String
    let path:String
    var is_directory:Bool=false
    var size:Int64=0
    var id:String{path}
    var displayName:String{String(name.filter{!$0.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)})}.prefix(160))}
}
struct BlipTransfer: Identifiable, Codable, Equatable {
    let transfer_id: String
    let peer: String
    let direction: String
    let status: String
    let completed: Bool
    let has_error: Bool
    let link_files: [String]?
    let link_only: Bool?
    var dismissed: Bool? = nil
    var updated_at: Int64? = nil
    var progress: Int64? = nil
    var total_bytes: Int64? = nil
    var item_names: [String]? = nil
    var received_items:[BlipReceivedItem]?=nil
    var error_message: String? = nil
    var error_code: Int64? = nil
    var id: String { transfer_id }
    var confirmed: Bool { status == "Completed" && completed && !has_error }
    var isLive: Bool {
        dismissed != true && !completed &&
            ["Created", "InviteRequested", "Invited", "Pending", "Active", "Paused", "ResumeRequested"].contains(status)
    }
    var canCancelIroh: Bool { isLive && ["Pending", "Active", "Invited"].contains(status) }
    var sendCaption: String {
        switch status {
        case "Invited": return "Waiting for acceptance"
        case "Paused": return "Stored on relay"
        case "Active": return "Sending"
        default: return "Connecting"
        }
    }
    var pending: Bool { direction == "Incoming" && status == "Invited" && !has_error && dismissed != true }
    var receivingBytes: Bool {
        direction == "Incoming" && !has_error && ["Pending", "Active", "Paused", "ResumeRequested"].contains(status)
    }
    var byteLabel: String {
        let bytes = max(0, progress ?? 0)
        if direction == "Outgoing" {
            guard let total = total_bytes, total > 0 else { return "Preparing transfer" }
            return "\(min(bytes, total).formatted()) / \(total.formatted()) bytes sent"
        }
        guard let total = total_bytes, total > 0 else {
            return "\(bytes.formatted()) bytes received · total unavailable"
        }
        return "\(bytes.formatted()) / \(total.formatted()) bytes received · \(max(0, total - bytes).formatted()) remaining"
    }
    var revokedInvitation: Bool {
        direction == "Incoming" && status == "Cancelled" &&
            (error_code == 402 || error_message?.lowercased() == "user revoked invite")
    }
    var failedIncoming: Bool { direction == "Incoming" && has_error && !isLive && !revokedInvitation }
    var failureLabel: String {
        if revokedInvitation { return "The sender withdrew this invitation." }
        if let error_message, !error_message.isEmpty {
            return error_message + (error_code.map { " (Blip code \($0))" } ?? "")
        }
        if let error_code { return "Blip reported error code \(error_code) without a description." }
        return "Blip stopped the transfer without reporting a reason."
    }
}
enum BlipReceivedPath {
    static func location(_ item: BlipReceivedItem, in transfer: BlipTransfer) -> URL? {
        guard transfer.direction == "Incoming", transfer.confirmed,
              transfer.received_items?.contains(where: { $0.path == item.path }) == true,
              item.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let file: URL
        if item.path.hasPrefix("/") {
            file = URL(fileURLWithPath: item.path)
        } else {
            guard let url = URL(string: item.path), url.isFileURL, (url.host ?? "").isEmpty,
                  url.path.hasPrefix("/"), url.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            file = url
        }
        return file.standardizedFileURL
    }

    static func url(_ item: BlipReceivedItem, in transfer: BlipTransfer) -> URL? {
        guard let file = location(item, in: transfer), exists(file, directory: item.is_directory) else { return nil }
        return file
    }

    static func transferDirectory(_ transfer: BlipTransfer, under roots: [URL]) -> URL? {
        guard transfer.direction == "Incoming", transfer.confirmed, UUID(uuidString: transfer.id) != nil else { return nil }
        return roots.lazy.map { $0.appendingPathComponent(transfer.id, isDirectory: true).standardizedFileURL }
            .first { exists($0, directory: true) }
    }

    static func exists(_ url: URL, directory: Bool) -> Bool {
        var isDirectory: ObjCBool = false
        guard url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue == directory else { return false }
        var ancestor = url
        while ancestor.path != "/" {
            guard let values = try? ancestor.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  values.isSymbolicLink != true else { return false }
            ancestor.deleteLastPathComponent()
        }
        return true
    }
}
struct BlipPolicy: Codable {
    var account = ""
    var peers: Set<String> = []
    var relayEnabled = false
    var files: Set<String> = []
    var clipboard: Set<String> = []
    init(account: String = "", peers: Set<String> = [], files: Set<String> = [], clipboard: Set<String> = []) {
        self.account = account
        self.peers = peers
        self.files = files
        self.clipboard = clipboard
    }
    enum CodingKeys: String, CodingKey { case account, peers, files, clipboard, relayEnabled }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        relayEnabled = try values.decodeIfPresent(Bool.self, forKey: .relayEnabled) ?? false
        account = try values.decodeIfPresent(String.self, forKey: .account) ?? ""
        peers = try values.decodeIfPresent(Set<String>.self, forKey: .peers) ?? []
        files = try values.decodeIfPresent(Set<String>.self, forKey: .files) ?? []
        clipboard = try values.decodeIfPresent(Set<String>.self, forKey: .clipboard) ?? []
    }

    func allowsClipboard(_ transfer: BlipTransfer, account: String) -> Bool {
        UUID(uuidString: account) != nil && self.account.caseInsensitiveCompare(account) == .orderedSame &&
            Self.exactPeer(transfer.peer) && clipboard.contains(transfer.peer.lowercased())
    }
    static func exactPeer(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { UUID(uuidString: String($0)) != nil }
    }
    func allows(_ transfer: BlipTransfer, account: String) -> Bool {
        UUID(uuidString: account) != nil && self.account.lowercased() == account.lowercased()
            && Self.exactPeer(transfer.peer) && peers.contains(transfer.peer.lowercased())
    }
    func allowsFiles(_ transfer:BlipTransfer,account:String)->Bool {
        UUID(uuidString:account) != nil && self.account.lowercased()==account.lowercased() && Self.exactPeer(transfer.peer) && files.contains(transfer.peer.lowercased())
    }
    func autoReceive(_ transfer: BlipTransfer, account: String,openLinks:Bool=true) -> Bool {
        transfer.pending && (allowsFiles(transfer,account:account)||(openLinks&&allows(transfer,account:account)&&transfer.link_only==true))
    }
}

final class BlipContactStore {
    private let file:URL
    private var accounts:[String:[BlipPeer]]
    init(_ file:URL)throws {self.file=file;accounts=FileManager.default.fileExists(atPath:file.path) ? try JSONDecoder().decode([String:[BlipPeer]].self,from:Data(contentsOf:file)) : [:]}
    func merge(account:String,selfPeer:String,peers:[BlipPeer],transfers:[BlipTransfer],approved:Set<String>)throws->[BlipPeer] {
        guard UUID(uuidString:account) != nil else {return []};let key=account.lowercased(),encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys;let before=try encoder.encode(accounts)
        var known:[String:BlipPeer]=[:]
        for peer in accounts[key] ?? [] where BlipPolicy.exactPeer(peer.peer) {known[peer.peer.lowercased()]=peer}
        for key in Array(known.keys) { known[key]?.history = true; known[key]?.online = nil }
        for peer in peers where BlipPolicy.exactPeer(peer.peer) {
            let old=known[peer.peer.lowercased()]
            var updated = peer
            updated.nickname = old?.nickname
            if let old, old.hasRegisteredName, !peer.hasRegisteredName {
                updated.name = old.name
                updated.name_known = true
            }
            if updated.contact?.isEmpty != false { updated.contact = old?.contact }
            if updated.user_name?.isEmpty != false { updated.user_name = old?.user_name }
            if updated.kind?.isEmpty != false { updated.kind = old?.kind }
            known[peer.peer.lowercased()] = updated
        }
        for peer in transfers.filter({$0.direction=="Incoming"}).map(\.peer)+Array(approved) where BlipPolicy.exactPeer(peer) && known[peer.lowercased()]==nil {
            known[peer.lowercased()]=BlipPeer(peer:peer,name:"Previous device",history:true)
        }
        accounts[key] = Array(known.values)
        accounts[key]?.sort { $0.peer.lowercased() < $1.peer.lowercased() }
        // Alternate local profiles may receive fewer name fields for the same
        // device. Recover only its registered name, never its local nickname.
        var registered: [String: Set<String>] = [:]
        for devices in accounts.values {
            for peer in devices where peer.hasRegisteredName && BlipPolicy.exactPeer(peer.peer) {
                registered[peer.peer.lowercased(), default: []].insert(peer.name)
            }
        }
        let selfID = selfPeer.lowercased()
        var result: [BlipPeer] = []
        for var peer in known.values where peer.peer.lowercased() != selfID {
            if !peer.hasRegisteredName, let names = registered[peer.peer.lowercased()],
               names.count == 1, let name = names.first {
                peer.name = name
                peer.name_known = true
            }
            result.append(peer)
        }
        result.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let after=try encoder.encode(accounts)
        if before != after {try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true);try after.write(to:file,options:.atomic)}
        return result
    }
    func setNickname(account:String,peer:String,name:String)throws {
        let key=account.lowercased();guard var devices=accounts[key],let index=devices.firstIndex(where:{$0.peer.lowercased()==peer.lowercased()}) else {return}
        devices[index].nickname=String(name.trimmingCharacters(in:.whitespacesAndNewlines).filter{!$0.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0)})}.prefix(80))
        var updated=accounts;updated[key]=devices
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true);try JSONEncoder().encode(updated).write(to:file,options:.atomic);accounts=updated
    }
}
// Only discard the exact received shortcut after the system accepted the web URL.
struct ReceivedShortcut: Equatable {
    private let file: URL
    private let inode: UInt64
    private let modified: Date
    private let size: Int64

    static func capture(_ location: String, transfer: BlipTransfer, inbox: URL, relayDelivery: Bool = false) -> Self? {
        guard transfer.dismissed != true, UUID(uuidString: transfer.id) != nil,
              let item = transfer.received_items?.first(where: { $0.path == location && !$0.is_directory }),
              item.name.lowercased().hasSuffix(".url"),
              let file = BlipReceivedPath.url(item, in: transfer), file.pathExtension.lowercased() == "url" else { return nil }
        let parent = file.deletingLastPathComponent().path
        let root = inbox.standardizedFileURL
        // Relay paths are verified top-level deliveries from the core, with no size metadata.
        guard relayDelivery || parent == root.path || parent == root.appendingPathComponent(transfer.id).path,
              let snapshot = inspect(file), relayDelivery || snapshot.size == item.size else { return nil }
        return snapshot
    }

    private static func inspect(_ file: URL) -> Self? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let number = attrs[.systemFileNumber] as? NSNumber,
              let date = attrs[.modificationDate] as? Date,
              let bytes = attrs[.size] as? NSNumber, (1...65536).contains(bytes.int64Value) else { return nil }
        return Self(file: file, inode: number.uint64Value, modified: date, size: bytes.int64Value)
    }

    func discard() {
        guard BlipReceivedPath.exists(file, directory: false), Self.inspect(file) == self else { return }
        _ = unlink(file.path)
    }
}

enum BlipWebLink {
    static func read(_ location: String) -> URL? {
        var file: URL
        if location.hasPrefix("/") { file = URL(fileURLWithPath: location) }
        else { guard let url = URL(string: location), url.isFileURL, url.host == nil || url.host == "" else { return nil }; file = url }
        guard file.isFileURL, ["url", "webloc"].contains(file.pathExtension.lowercased()) else { return nil }
        var ancestor = file
        while ancestor.path != "/" {
            guard let values = try? ancestor.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink != true else { return nil }
            ancestor.deleteLastPathComponent()
        }
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= 65536,
              let data = try? Data(contentsOf: file), data.count <= 65536 else { return nil }
        var target: String?
        if file.pathExtension.lowercased() == "webloc" {
            target = (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["URL"] as? String
        } else if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) {
            var section = false
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\u{FEFF}", with: "")
                if line.hasPrefix("[") { section = line.lowercased() == "[internetshortcut]"; continue }
                if line.hasPrefix(";") || line.hasPrefix("#") { continue }
                let pair = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if section && pair.count == 2 && pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "url" {
                    guard target == nil else { return nil }; target = String(pair[1])
                }
            }
        }
        guard let raw = target?.trimmingCharacters(in: .whitespacesAndNewlines), raw.count <= 8192,
              raw.rangeOfCharacter(from: .controlCharacters) == nil, !raw.contains("\\"),
              let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
final class BlipClaims {
    private let file: URL
    private var values: Set<String>
    init(_ file: URL) throws {
        self.file = file
        values = FileManager.default.fileExists(atPath: file.path) ? try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file)) : []
    }
    private static let hex = Array("0123456789abcdef".utf8)
    private func key(_ value: String) -> String {
        let digest = CryptoKit.SHA256.hash(data: Data(value.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.hex[Int(byte >> 4)])
            bytes.append(Self.hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
    func contains(_ value: String) -> Bool { values.contains(key(value)) }

    // A completed shortcut can be reported again with a different saved path.
    // Scope to the delivery, so intentionally sending the same URL again works.
    func handledLink(_ transfer: BlipTransfer, owner: String) -> Bool {
        contains(owner + ":opened:" + transfer.id.lowercased())
    }

    func recordOpenedLink(_ transfer: BlipTransfer, owner: String) throws {
        guard transfer.confirmed, transfer.direction == "Incoming", transfer.link_only == true else { return }
        try claim(owner + ":opened:" + transfer.id.lowercased())
    }

    func dismissFailure(_ transfer: BlipTransfer, owner: String) throws {
        guard !owner.isEmpty, transfer.failedIncoming else { return }
        try claim(owner + ":failed:" + transfer.id.lowercased())
    }

    func failureDismissed(_ transfer: BlipTransfer, owner: String) -> Bool {
        transfer.failedIncoming && contains(owner + ":failed:" + transfer.id.lowercased())
    }

    func shouldNotify(_ transfer: BlipTransfer, owner: String) -> Bool {
        guard transfer.direction == "Incoming", transfer.dismissed != true,
              !transfer.revokedInvitation, !failureDismissed(transfer, owner: owner),
              !handledLink(transfer, owner: owner) else { return false }
        return !transfer.confirmed || transfer.link_only != true || !contains(owner + ":skip:" + transfer.id)
    }
    func skipHistory(_ transfers: [BlipTransfer], owner: String) throws {
        let prefix = owner + ":skip:"
        _ = try insert(transfers.lazy.filter(\.confirmed).map { prefix + $0.id })
    }

    @discardableResult func claim(_ value: String) throws -> Bool {
        try insert([value])
    }

    // Commit a session's baseline together. A failed save must leave every new claim retryable.
    private func insert<S: Sequence>(_ entries: S) throws -> Bool where S.Element == String {
        var next = values
        for value in entries { next.insert(key(value)) }
        guard next.count != values.count else { return false }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        values = next
        return true
    }
}

import Foundation
import SwiftUI

// One serial request stream. Keep staging and pipe reads off the UI actor.
actor IrohEngine {
    static let shared = IrohEngine()
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var folder = ""

    func close() {
        try? input?.close()
        process?.waitUntilExit()
        input = nil
        output = nil
        process = nil
    }

    func exchange(_ data: Data, executable: URL, profile: String, downloads: String) throws -> Data {
        if process?.isRunning != true || folder != downloads {
            close()
            let child = Process(), requests = Pipe(), replies = Pipe()
            child.executableURL = executable
            child.arguments = ["--iroh-engine", profile, downloads]
            child.standardInput = requests
            child.standardOutput = replies
            child.standardError = FileHandle.nullDevice
            try child.run()
            process = child
            folder = downloads
            input = requests.fileHandleForWriting
            output = replies.fileHandleForReading
        }
        do {
            guard let input, let output else { throw CoreError(message: "Iroh is unavailable.") }
            try input.write(contentsOf: data + Data([10]))
            return try BlipMacClient.readReply(output)
        } catch { close(); throw error }
    }
}

struct IrohDevicesView: View {
    @ObservedObject var receiver: BlipReceiver
    @State private var name = ""
    @State private var code = ""
    @State private var error = ""
    @State private var saving = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Iroh devices").fontWeight(.semibold)
                Spacer()
                Button("Copy my ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(receiver.irohID, forType: .string)
                }
            }
            if receiver.irohRecovery > 0 {
                Text("Some Iroh records could not be read. Restore them from backup and restart myDrive.").font(.caption).foregroundStyle(.orange)
            }
            Text(receiver.irohID).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            Text("Exchange and verify IDs on both devices.").font(.caption)
            TextField("Other device name", text: $name)
            HStack {
                TextField("Other device ID", text: $code)
                Button("Pair manually") { apply("pair", ["id": code, "name": name]) }
                    .disabled(name.isEmpty || code.isEmpty)
            }
            DisclosureGroup("Relay settings") {
                Toggle("Store offline transfers for paired devices", isOn: Binding(
                    get: { receiver.irohHost }, set: { apply("host", ["enabled": $0]) }))
                Text("Pair all three devices and trust the same relay at both ends. Relays are tried in the order enabled.").font(.caption)
            }
            if !receiver.recipients.isEmpty {
                Text("Trusted relays can read stored files.").font(.caption)
            }
            ForEach(receiver.recipients) { peer in
                let id = peer.peer.filter { $0 != "-" && $0 != ":" }
                let rank = receiver.irohRelays.firstIndex(of: peer.peer)
                HStack {
                    Text(peer.name).lineLimit(1).help(id)
                    Spacer()
                    Toggle(rank.map { "Relay \($0 + 1)" } ?? "Relay", isOn: Binding(
                        get: { rank != nil }, set: { apply("relay", ["id": id, "enabled": $0]) }))
                    Button("Forget") { apply("forget", ["id": id], peer) }
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
        }.controlSize(.small).disabled(saving)
    }

    private func apply(_ command: String, _ body: JSON, _ peer: BlipPeer? = nil) {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                guard receiver.iroh else { return }
                if command == "pair" {
                    try await receiver.pairIrohDevice(id: code, name: name, owner: receiver.recipientOwner)
                    name = ""
                    code = ""
                    error = ""
                } else {
                    _ = try await receiver.client.request(command, body)
                    if let peer { receiver.clearIrohTrust(peer) }
                    error = ""
                    await receiver.refresh()
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct IrohNearbyDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let network: String

    init?(_ raw: JSON) {
        id = raw.str("id")
        name = raw.str("name")
        network = raw.str("network")
        guard !id.isEmpty, !name.isEmpty else { return nil }
    }
}

struct IrohPairRequest: Identifiable, Equatable {
    let requestID: String
    let peer: String
    let name: String
    let incoming: Bool
    let status: String

    init?(_ raw: JSON) {
        requestID = raw.str("id")
        peer = raw.str("peer")
        name = raw.str("name")
        incoming = raw.str("direction") == "Incoming"
        status = raw.str("status")
        guard !requestID.isEmpty, BlipPolicy.exactPeer(peer), !name.isEmpty else { return nil }
    }

    var id: String { (incoming ? "in:" : "out:") + peer + ":" + requestID }
    var deviceID: String { peer.filter { $0 != "-" && $0 != ":" } }
    var detail: String {
        if incoming { return "Verify Iroh ID ending in " + deviceID.suffix(6) }
        switch status {
        case "Pending": return "Waiting for approval"
        case "Declined": return "Request declined"
        case "Cancelling": return "Cancelling request"
        default: return "Sending when device is reachable"
        }
    }
}

struct IrohPairRequestsView: View {
    @ObservedObject var receiver: BlipReceiver
    @State private var working = Set<String>()

    var body: some View {
        if !receiver.irohPairRequests.isEmpty {
            Text("Pairing requests").font(.caption).fontWeight(.semibold)
            ForEach(receiver.irohPairRequests) { request in
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.name).lineLimit(1).help(request.deviceID)
                    Text(request.detail).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if request.incoming {
                            Button("Decline") { respond(request, "decline") }
                            Button("Accept") { respond(request, "accept") }
                        } else if request.status != "Cancelling" {
                            Button(request.status == "Declined" ? "Dismiss" : "Cancel") { respond(request, "cancel") }
                        }
                    }.controlSize(.small).disabled(working.contains(request.id))
                }
            }
        }
    }

    private func respond(_ request: IrohPairRequest, _ action: String) {
        guard working.insert(request.id).inserted else { return }
        Task {
            defer { working.remove(request.id) }
            do { try await receiver.answerIrohPair(request, action) }
            catch { receiver.problem = error.localizedDescription }
        }
    }
}

struct IrohPairTarget {
    let id: String
    let name: String
    let owner: String
}

struct IrohNearbyView: View {
    @ObservedObject var receiver: BlipReceiver
    let onPair: (String, String) -> Void

    var body: some View {
        let queued = Set(receiver.irohPairRequests.filter { !$0.incoming }.map(\.deviceID))
        let devices = receiver.irohNearby.filter { !queued.contains($0.id) }
        if !devices.isEmpty {
            Text("Nearby").font(.caption).fontWeight(.semibold)
            ForEach(devices) { device in
                HStack {
                    Text(device.name).lineLimit(1)
                    Text(device.network).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Pair") { onPair(device.id, device.name) }.controlSize(.small)
                        .accessibilityLabel("Pair " + device.name)
                }
            }
        }
    }
}

struct IrohUsernamesView: View {
    @ObservedObject var receiver: BlipReceiver
    let managing: Bool
    let onPair: (String, String) -> Void
    @State private var handle = ""
    @State private var label = Host.current().localizedName ?? "Mac"
    @State private var results: [BlipPeer] = []
    @State private var status = ""
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("@username", text: $handle)
                    .onChange(of: handle) { results = [] }
                Button("Find") { change("lookup") }
            }
            if !status.isEmpty { Text(status).font(.caption).fixedSize(horizontal: false, vertical: true) }
            ForEach(results) { device in
                Button("Pair \(device.name) \u{00B7} \(device.peer.suffix(6))") { onPair(device.peer, device.name) }
            }
            TextField("Device name", text: $label)
            HStack {
                Button("Publish this device") { change("publish", name: label) }
                    .disabled(handle.isEmpty || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("People who know this username can see the published device name.")
                if !receiver.irohUsername.isEmpty {
                    Button("Hide") { change("hide") }
                }
            }
            if managing && !receiver.recipients.isEmpty {
                Menu("Share username with") {
                    ForEach(receiver.recipients) { device in
                        Menu(device.name) {
                            let id = device.peer.filter { $0 != "-" && $0 != ":" }
                            Button("Allow") { change("allow", id: id) }
                            Button("Remove") { change("revoke", id: id) }
                        }
                    }
                }
            }
        }.controlSize(.small).disabled(busy)
            .onAppear {
                if !receiver.irohUsername.isEmpty {
                    handle = "@" + receiver.irohUsername
                    status = "Published as " + handle
                }
                if !receiver.irohUsernameName.isEmpty { label = receiver.irohUsernameName }
            }
    }

    private func change(_ action: String, id: String = "", name: String = "") {
        guard !busy else { return }
        busy = true
        status = "Working..."
        if action == "lookup" { results = [] }
        let query = ["hide", "allow", "revoke"].contains(action) ? receiver.irohUsername : handle
        let owner = receiver.recipientOwner
        Task {
            defer { busy = false }
            do {
                guard receiver.iroh, receiver.recipientOwner == owner else { return }
                let reply = try await receiver.client.request("username." + action,
                    ["handle": query, "id": id, "name": name, "owner": owner])
                switch action {
                case "lookup":
                    results = reply.array("devices").compactMap { entry in
                        guard let entry = entry as? JSON else { return nil }
                        return BlipPeer(peer: entry.str("id"), name: entry.str("name"))
                    }
                    status = results.isEmpty ? (reply.bool("published_here") ? "Only this device is published." : "No devices found.") : ""
                case "publish":
                    handle = "@" + reply.str("handle")
                    label = reply.str("name")
                    status = "Published as " + handle
                case "hide": status = "Hidden."
                case "allow": status = "Allowed. Publish from that device."
                default: status = "Removed from this username."
                }
                await receiver.refresh()
            } catch { status = error.localizedDescription }
        }
    }
}

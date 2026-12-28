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
                Button("Pair") { apply("pair", ["id": code, "name": name]) }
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
                _ = try await receiver.client.request(command, body)
                if let peer { receiver.clearIrohTrust(peer) }
                if command == "pair" { name = ""; code = "" }
                error = ""
                await receiver.refresh()
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct IrohUsernamesView: View {
    @ObservedObject var receiver: BlipReceiver
    let managing: Bool
    @State private var expanded = false
    @State private var handle = ""
    @State private var label = Host.current().localizedName ?? "Mac"
    @State private var results: [BlipPeer] = []
    @State private var status = ""
    @State private var busy = false
    @State private var selected = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("@username", text: $handle)
                    .onChange(of: handle) { results = [] }
                Button("Find") { change("lookup") }
            }
            if !status.isEmpty { Text(status).font(.caption).fixedSize(horizontal: false, vertical: true) }
            ForEach(results) { device in
                Button("Pair \(device.name) \u{00B7} \(device.peer.suffix(6))") { change("pair", id: device.peer, name: device.name) }
            }
            DisclosureGroup("Publish or manage your username", isExpanded: $expanded) {
                Text("People who know your username can see published device names.").font(.caption)
                TextField("Device name", text: $label)
                HStack {
                    Button("Publish this device") { change("publish", name: label) }
                    Button("Hide") { change("hide") }
                }
                if !receiver.recipients.isEmpty {
                    Picker("Paired device", selection: $selected) {
                        Text("Choose device").tag("")
                        ForEach(receiver.recipients) { device in
                            Text(device.name).tag(device.peer.filter { $0 != "-" && $0 != ":" })
                        }
                    }
                    HStack {
                        Button("Allow") { change("allow", id: selected) }
                        Button("Remove") { change("revoke", id: selected) }
                    }.disabled(selected.isEmpty)
                }
            }
        }.controlSize(.small).disabled(busy)
            .onAppear {
                expanded = managing
                if managing && !receiver.irohUsername.isEmpty { handle = "@" + receiver.irohUsername }
            }
    }

    private func change(_ action: String, id: String = "", name: String = "") {
        guard !busy else { return }
        busy = true
        status = "Contacting the username directory..."
        if action == "lookup" { results = [] }
        let query = handle
        let owner = receiver.recipientOwner
        Task {
            defer { busy = false }
            do {
                guard receiver.iroh, receiver.recipientOwner == owner else { return }
                let reply = try await receiver.client.request(action == "pair" ? action : "username." + action,
                    ["handle": query, "id": id, "name": name, "owner": owner])
                switch action {
                case "lookup":
                    results = reply.array("devices").compactMap { entry in
                        guard let entry = entry as? JSON else { return nil }
                        return BlipPeer(peer: entry.str("id"), name: entry.str("name"))
                    }
                    status = results.isEmpty ? "No other devices listed under this username." : "Choose a device you recognize."
                case "pair": status = "Paired \(name). Ask them to pair your device too."
                case "publish": status = "This device is visible under @" + reply.str("handle") + "."
                case "hide": status = "This device is hidden from username lookup."
                case "allow": status = "Allowed. Publish from that device to make it visible."
                default: status = "Removed from this username."
                }
                await receiver.refresh()
            } catch { status = error.localizedDescription }
        }
    }
}

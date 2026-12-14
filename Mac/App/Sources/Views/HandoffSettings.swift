import SwiftUI

/// Kept in Settings so dismissing the menu never cancels an accepted transfer.
struct HandoffSettings: View {
    @ObservedObject var receiver: BlipReceiver
    @State private var expanded = false
    @State private var busy = false
    @State private var revision = 0
    @State private var confirmRemoval = false
    @State private var identity = ""
    @State private var email = ""
    @State private var code = ""
    @State private var destination = ""
    @State private var preferred = ""
    @State private var selected = Set<String>()
    @State private var label = ""
    @State private var message = ""
    @State private var state: JSON = [:]

    private var route: JSON { state.dict("route") }
    private var devices: [JSON] { state.array("devices").compactMap { $0 as? JSON } }
    private var approved: [String] {
        receiver.policy.account == receiver.account ? receiver.policy.files.sorted() : []
    }
    private func caption(_ d: JSON) -> String {
        let presence = d["online"] as? Bool
        return d.str("name") + " · " + String(d.str("peer").suffix(6)) + (presence == true ? " · online" : presence == false ? " · offline" : " · unknown")
    }
    private func request(_ op: String, text: String = "", reset: Bool = true) async {
        guard !busy, !identity.isEmpty, identity == receiver.recipientOwner else { return }
        let background = op == "inspect" && !reset
        if !background {
            revision += 1
            busy = true
        }
        let started = revision
        defer { if !background { busy = false } }
        do {
            var input: JSON = ["op": op, "primary": identity, "approved": approved, "text": text]
            if op == "save" {
                input["destination"] = destination
                input["preferred"] = preferred
                input["sources"] = Array(selected)
                input["receiver"] = state.str("receiver")
                let device = devices.first { $0.str("peer") == destination }
                let local = Host.current().localizedName ?? "Mac"
                let proposed = (device?.str("name") ?? "Destination") + " via " + local
                input["label"] = label.isEmpty && route.isEmpty ? proposed : (label == state.str("name") ? "" : label)
            }
            if op == "remove" { input["receiver"] = state.str("receiver") }
            var response = try await receiver.manageHandoff(input)
            if op == "login" { message = "Enter the code sent to the destination mailbox."; return }
            if op == "verify" {
                code = ""
                response = try await receiver.manageHandoff(["op":"inspect", "primary":identity, "approved":approved])
            }
            guard started == revision, receiver.recipientOwner == identity else { return }
            state = response
            if reset {
                destination = route.str("destination")
                preferred = route.str("preferred")
                selected = Set(route.array("sources").compactMap { $0 as? String })
                label = route.isEmpty ? "" : response.str("name")
                message = ""
            }
            if op == "check" { message = response.str("check") }
            if op == "save" {
                receiver.setRelayEnabled(true)
                message = receiver.relayEnabled ? "Saved. Approve this relay on the destination." : "Route saved. Check sender permissions to enable handoff."
                if !(input.str("label").isEmpty || response.bool("renamed")) { message += " Name update failed." }
            }
        } catch { if started == revision { message = error.localizedDescription } }
    }

    var body: some View {
        DisclosureGroup(receiver.standbyConfigured ? "Manage handoff" : "Set up handoff", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !receiver.backgroundEnabled {
                        Button("Enable background receiving") { receiver.setBackground(true) }
                    } else if receiver.recipientOwner.isEmpty {
                        Text("Connect your local Blip account first.")
                    } else if state.bool("authenticated") {
                        settings
                    } else if !state.isEmpty {
                        Text("1 · Connect the destination account").bold()
                        Text("Use the other computer's Blip email. Your local account stays signed in.")
                        TextField("Destination email", text: $email)
                        Button("Send code") { Task { await request("login", text:email) } }.disabled(email.isEmpty)
                        SecureField("Verification code", text: $code)
                        Button("Verify") { Task { await request("verify", text:code) } }.disabled(code.isEmpty)
                    }
                    if !message.isEmpty { Text(message).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
                    if busy { ProgressView().controlSize(.small) }
                    else if state.isEmpty { Button("Retry connection") { Task { await request("inspect") } } }
                }
                .font(.callout).disabled(busy)
                .task(id: receiver.recipientOwner + String(receiver.backgroundEnabled)) {
                    guard receiver.backgroundEnabled else { return }
                    identity = receiver.recipientOwner
                    state = [:]
                    guard !identity.isEmpty else { return }
                    receiver.beginHandoffSettings()
                    defer { receiver.endHandoffSettings() }
                    await request("inspect")
                    while !Task.isCancelled {
                        try? await Task.sleep(for:.seconds(3))
                        if !Task.isCancelled && state.bool("authenticated") { await request("inspect", reset:false) }
                    }
                }
                .onDisappear { code = ""; email = "" }
            }
        }
    }

    @ViewBuilder private var settings: some View {
        Text("Relay device · " + String(state.str("receiver").suffix(6))).bold()
        if !route.isEmpty {
            Text(receiver.relayEnabled ? (state.bool("ready") ? "Enabled" : "Check sender permissions") : "Paused")
            Toggle("Automatic handoff", isOn:Binding(get:{ receiver.relayEnabled },set:receiver.setRelayEnabled))
            if let d = devices.first(where: { $0.str("peer") == route.str("destination") }) { Text(caption(d)) }
            else { Text("Destination unavailable") }
            if !route.str("preferred").isEmpty {
                if let first = devices.first(where: { $0.str("peer") == route.str("preferred") }) { Text("Backup after " + caption(first)) }
                else { Text("Preferred relay unavailable") }
            } else { Text("First relay") }
        }
        Text("Approve this device in Sender permissions on the destination. From your phone, send to the destination person.")
            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Button("Check connection") { Task {
            message = ""
            await request("check", reset:false)
        } }
        Picker("2 · Destination",selection:$destination) {
            Text("Choose a computer").tag("")
            ForEach(devices, id:\.selfPeerID) { d in Text(caption(d)).tag(d.str("peer")) }
        }
        Picker("Try first",selection:$preferred) {
            Text("This relay first").tag("")
            ForEach(devices, id:\.selfPeerID) { d in
                if d.str("peer") != destination { Text(caption(d)).tag(d.str("peer")) }
            }
        }
        .onChange(of:destination) { _, next in if preferred == next { preferred = "" } }
        TextField("Relay name in Blip", text:$label)
        Text("3 · Approved senders").bold()
        if approved.isEmpty { Text("Enable Receive files for the phone in Sender permissions.").foregroundStyle(.secondary) }
        ForEach(approved,id:\.self) { peer in
            let name = receiver.peers.first(where:{$0.peer==peer}).map { receiver.deviceName($0) } ?? "Device"
            Toggle(name + " · " + String(peer.suffix(6)), isOn: Binding(get:{selected.contains(peer)},set:{ on in
                if on { selected.insert(peer) } else { selected.remove(peer) }
            })).toggleStyle(.checkbox)
        }
        Button("Save and enable") { Task { await request("save") } }
            .disabled(destination.isEmpty || destination == preferred || selected.isEmpty || !selected.isSubset(of: Set(approved)))
        if !route.isEmpty {
            Button("Remove route",role:.destructive) { confirmRemoval = true }
                .confirmationDialog("Remove route and keep sign-in?", isPresented:$confirmRemoval) {
                    Button("Remove route",role:.destructive) { Task { await request("remove") } }
                }
        }
        Text("Recent handoffs").bold()
        if state.array("activity").isEmpty { Text("No recent handoffs").foregroundStyle(.secondary) }
        ForEach(Array(state.array("activity").prefix(12).indices),id:\.self) { index in
            if let row = state.array("activity")[index] as? JSON {
                let time = Date(timeIntervalSince1970:Double(row.int64("time")) / 1000)
                VStack(alignment:.leading) {
                    Text(row.str("stage"))
                    Text(time.formatted(date:.abbreviated,time:.shortened) + " · " + String(row.str("id").suffix(6))).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    var selfPeerID: String { str("peer") }
}

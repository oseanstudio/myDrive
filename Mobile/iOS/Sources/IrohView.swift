import SwiftUI
import UniformTypeIdentifiers

@_silgen_name("mydrive_iroh_request")
private func exchange(_ request: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
@_silgen_name("mydrive_iroh_free")
private func releaseReply(_ result: UnsafeMutablePointer<CChar>)

private struct IrohDevice: Decodable, Identifiable {
    let peer, name, iroh_id: String
    let online: Bool
    var id: String { peer }
}
private struct IrohItem: Decodable { let path: String }
private struct IrohTransfer: Decodable, Identifiable {
    let transfer_id, peer, direction, status: String
    let item_names, link_files: [String]
    let received_items: [IrohItem]
    let completed, has_error, link_only: Bool
    let progress, total_bytes: Int64
    var id: String { transfer_id }
    var delivered: Bool { status == "Completed" && completed && !has_error }
}
private struct IrohResponse: Decodable {
    struct Identity: Decodable { let iroh_id: String }
    let ok: Bool
    let error: String?
    let status: Identity?
    let devices: [IrohDevice]?
    let transfers: [IrohTransfer]?
    let relays: [String]?
    let host: Bool?
    let recovery_count: Int?
    let handle, username: String?
}

private actor MobileIroh {
    static let shared = MobileIroh()
    private var sessionReady = false
    func call(_ action: String, _ args: [String: Any] = [:]) throws -> IrohResponse {
        var fields = args
        fields["action"] = action
        if action == "stop" { sessionReady = false }
        if action == "poll" && !sessionReady {
            var folder = URL.applicationSupportDirectory.appending(path: "Iroh", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            fields["profile"] = folder.path
            fields["downloads"] = URL.documentsDirectory.appending(path: "Iroh").path
        }
        let data = try JSONSerialization.data(withJSONObject: fields)
        let request = String(decoding: data, as: UTF8.self)
        return try request.withCString { input in
            guard let output = exchange(input) else { throw CocoaError(.fileReadUnknown) }
            defer { releaseReply(output) }
            let result = try JSONDecoder().decode(IrohResponse.self, from: Data(String(cString: output).utf8))
            guard result.ok else {
                throw NSError(domain: "Iroh", code: 1, userInfo: [NSLocalizedDescriptionKey: result.error ?? "Iroh request failed"])
            }
            if action == "poll" { sessionReady = true }
            return result
        }
    }

    func send(_ peer: String, files: [URL], text: String) throws {
        var paths = files
        let scoped = files.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        if !text.isEmpty {
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let target = URL(string: text)
            let web = ["http", "https"].contains(target?.scheme?.lowercased() ?? "") &&
                target?.host != nil && text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
            let file = temp.appending(path: web ? "Link.url" : "Text.txt")
            try (web ? "[InternetShortcut]\r\nURL=" + text + "\r\n" : text).write(to: file, atomically: true, encoding: .utf8)
            paths.append(file)
        }
        _ = try call("send", ["peer": peer, "paths": paths.map(\.path)])
    }
}

struct IrohView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.scenePhase) private var phase
    @State private var snapshot: IrohResponse?
    @State private var name = ""
    @State private var code = ""
    @State private var text = ""
    @State private var problem = ""
    @State private var handle = ""
    @State private var directoryName = UIDevice.current.name
    @State private var directoryStatus = ""
    @State private var directoryDevices: [IrohDevice] = []
    @State private var directoryBusy = false
    @State private var picker = false
    @State private var sending = false
    @State private var baseline = false
    @State private var approvals = Set(UserDefaults.standard.stringArray(forKey: "irohLinks") ?? [])
    @State private var handled = Set(UserDefaults.standard.stringArray(forKey: "irohHandled") ?? [])
    private let engine = MobileIroh.shared

    var body: some View {
        List {
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            if (snapshot?.recovery_count ?? 0) > 0 {
                Text("Some Iroh records could not be read. Restore them from backup and restart myDrive.").foregroundStyle(.orange)
            }
            Section {
                DisclosureGroup("Iroh usernames") {
                    TextField("@username", text: $handle)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .onChange(of: handle) { _, _ in directoryDevices = [] }
                    Button("Find devices") { directory("lookup") }
                    if !directoryStatus.isEmpty { Text(directoryStatus).font(.caption) }
                    ForEach(directoryDevices) { device in
                        Button("Pair \(device.name) ? \(device.iroh_id.suffix(6))") { directory("pair", device: device) }
                    }
                    DisclosureGroup("Publish or manage your username") {
                        Text("People who know your username can see published device names.").font(.caption)
                        TextField("Device name", text: $directoryName)
                        Button("Publish this device") { directory("publish") }
                        Button("Hide this device") { directory("hide") }
                        if let devices = snapshot?.devices, !devices.isEmpty {
                            Menu("Manage other paired devices") {
                                ForEach(devices) { device in
                                    Button("Allow " + device.name) { directory("allow", device: device) }
                                    Button("Remove " + device.name, role: .destructive) { directory("revoke", device: device) }
                                }
                            }
                        }
                    }
                }.disabled(directoryBusy)
                DisclosureGroup("Pair by device ID") {
                    if let id = snapshot?.status?.iroh_id {
                        Text(id).font(.caption.monospaced()).textSelection(.enabled)
                        ShareLink(item: id) { Label("Share my ID", systemImage: "square.and.arrow.up") }
                        Button("Copy my ID") { UIPasteboard.general.string = id }
                    }
                    Text("Verify IDs and add each device on the other one.").font(.footnote)
                    TextField("Device name", text: $name)
                    TextField("Other device ID", text: $code).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button("Pair") { run("pair", ["id":code,"name":name]) }.disabled(code.isEmpty || name.isEmpty)
                }
                Toggle("Store offline transfers for paired devices", isOn: Binding(
                    get: { snapshot?.host == true }, set: { run("host", ["enabled":$0]) }))
            } footer: {
                Text("Keep myDrive active during transfers. Trusted relays can read stored files. Pair all three devices and trust the same relay at both ends.")
            }
            Section("Send") {
                TextField("Paste a link or text", text: $text, axis: .vertical)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                Button(app.selected.isEmpty ? "Choose files" : "\(app.selected.count) selected ? Change") { picker = true }
                if !app.selected.isEmpty { Button("Clear files") { app.selected = [] } }
                ForEach(snapshot?.devices ?? []) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name)
                            Text(device.online ? "Online" : "Offline or connecting").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Send") { send(device) }.buttonStyle(.borderedProminent)
                            .disabled(sending || (app.selected.isEmpty && text.isEmpty))
                        Menu {
                            let relay = snapshot?.relays?.contains(device.peer) == true
                            Button(relay ? "Stop using as relay" : "Trust as relay") {
                                run("relay", ["id":device.iroh_id,"enabled":!relay])
                            }
                            Toggle("Receive and open web links", isOn: Binding(
                                get: { approvals.contains(device.peer) },
                                set: { approve(device.peer, $0) }))
                            Button("Forget", role: .destructive) {
                                approve(device.peer, false)
                                run("forget", ["id":device.iroh_id])
                            }
                        } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Options for " + device.name)
                    }
                }
            }
            Section("Transfers") {
                ForEach(snapshot?.transfers ?? []) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.item_names.joined(separator: ", ")).lineLimit(2)
                        let peer = snapshot?.devices?.first { $0.peer == item.peer }
                        Text([item.direction, peer?.name ?? "Device", item.status == "Paused" ? "Stored on relay" : item.status].joined(separator: " ? "))
                            .font(.caption).foregroundStyle(.secondary)
                        if ["Pending", "Active"].contains(item.status), item.total_bytes > 0 {
                            let done = Double(max(0, min(item.progress, item.total_bytes)))
                            let total = Double(item.total_bytes)
                            HStack {
                                ProgressView(value: done, total: total)
                                Text("\(Int(done * 100 / total))%").font(.caption.monospacedDigit())
                            }
                        }
                        if item.direction == "Incoming" && item.status == "Invited" {
                            Button("Receive") { run("accept-manual", ["id":item.id]) }.buttonStyle(.bordered)
                        }
                        if ["Pending","Invited","Active"].contains(item.status) {
                            Button("Cancel", role: .destructive) { run("cancel", ["id":item.id]) }.buttonStyle(.borderless)
                        }
                        if item.delivered {
                            ForEach(item.received_items, id: \.path) { file in
                                let url = URL(fileURLWithPath: file.path)
                                ShareLink(item: url) { Label(url.lastPathComponent, systemImage: "square.and.arrow.up") }
                            }
                        }
                    }
                }
            }
        }.navigationTitle("Iroh")
        .fileImporter(isPresented: $picker, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            do { app.selected = try $0.get() } catch { problem = error.localizedDescription }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await poll()
                let moving = snapshot?.transfers?.contains { $0.status == "Active" } == true
                try? await Task.sleep(for: moving ? .milliseconds(400) : .seconds(2))
            }
        }
    }

    private func approve(_ id: String, _ on: Bool) {
        if on { approvals.insert(id) } else { approvals.remove(id) }
        UserDefaults.standard.set(Array(approvals), forKey: "irohLinks")
    }
    private func directory(_ action: String, device: IrohDevice? = nil) {
        guard !directoryBusy else { return }
        directoryBusy = true
        directoryStatus = "Contacting the username directory?"
        if action == "lookup" { directoryDevices = [] }
        let input = handle
        Task {
            defer { directoryBusy = false }
            do {
                let reply = try await engine.call(action == "pair" ? action : "username." + action,
                    ["handle": input, "name": device?.name ?? directoryName, "id": device?.iroh_id ?? ""])
                switch action {
                case "lookup":
                    directoryDevices = reply.devices ?? []
                    directoryStatus = directoryDevices.isEmpty ? "No other devices listed under this username." : "Choose a device you recognize."
                case "pair": directoryStatus = "Paired. Ask them to pair your device too."
                case "publish":
                    handle = "@" + (reply.handle ?? input)
                    directoryStatus = "This device is visible under " + handle + "."
                case "hide": directoryStatus = "This device is hidden from username lookup."
                case "allow": directoryStatus = "Allowed. Publish from that device to make it visible."
                default: directoryStatus = "Removed from this username."
                }
                await poll()
            } catch { directoryStatus = error.localizedDescription }
        }
    }

    private func run(_ action: String, _ args: [String:Any]) {
        Task {
            do {
                _ = try await engine.call(action, args)
                if action == "pair" { name = ""; code = "" }
                problem = ""
                await poll()
            } catch { problem = error.localizedDescription }
        }
    }
    private func send(_ device: IrohDevice) {
        sending = true
        let files = app.selected, message = text
        Task {
            defer { sending = false }
            do {
                try await engine.send(device.peer, files: files, text: message)
                if app.selected == files { app.selected = [] }
                if text == message { text = "" }
                problem = ""
                await poll()
            } catch { problem = error.localizedDescription }
        }
    }
    private func poll() async {
        do {
            let response = try await engine.call("poll")
            guard !Task.isCancelled, phase == .active else { return }
            if snapshot == nil, let username = response.username { handle = "@" + username }
            snapshot = response
            for item in response.transfers ?? [] where item.direction == "Incoming" {
                let approved = approvals.contains(item.peer) && LocalStore.autoOpenLinks && item.link_only
                if item.status == "Invited" && approved { _ = try await engine.call("accept", ["id":item.id]) }
                guard item.delivered, handled.insert(item.id).inserted else { continue }
                UserDefaults.standard.set(Array(handled), forKey: "irohHandled")
                if baseline && approved && UIApplication.shared.applicationState == .active {
                    for file in item.link_files {
                        if let url = LinkTarget.read(URL(fileURLWithPath: file)) { _ = await UIApplication.shared.open(url) }
                    }
                }
            }
            baseline = true
        } catch { problem = error.localizedDescription }
    }
}

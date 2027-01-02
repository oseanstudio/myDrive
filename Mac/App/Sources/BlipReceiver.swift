import AppKit
import Foundation
import Combine
import CoreGraphics

enum BlipReceiverError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

extension Notification.Name {
    static let myDriveBlipNoticeResolved = Notification.Name("io.mydrive.blip.noticeResolved")
    static let myDriveIncomingBlip = Notification.Name("io.mydrive.blip.incoming")
}

struct BlipRecentRecipient: Codable, Identifiable {
    let peer: String
    let label: String
    var person: String?
    var device: String?
    var nickname: String?
    var person_nickname: String?
    var archived: String?
    var id: String { peer }
    var fallbackLabel: String {
        let parts = label.components(separatedBy: " · ")
        func isType(_ value: String) -> Bool {
            let tokens = value.split(separator: " ", maxSplits: 1)
            guard let head = tokens.first, ["Desktop", "Laptop", "Tablet", "Phone"].contains(String(head)) else { return false }
            return tokens.count == 1 || Int(tokens[1]) != nil
        }
        if parts.count == 2, isType(parts[1]) {
            return parts[0]
        }
        return isType(label) ? "Device" : label
    }
}
struct BlipQueuedSend: Codable, Identifiable {
    let id: String
    let peer: String
    let label: String
}

/// Uses the same-user local socket served by the headless helper or an existing Blip session.
@MainActor final class BlipReceiver: ObservableObject {
    let iroh: Bool
    @Published private(set) var irohID = ""
    @Published private(set) var irohRecovery = 0
    @Published private(set) var irohUsername = ""
    @Published private(set) var irohUsernameName = ""
    @Published private(set) var irohNearby: [IrohNearbyDevice] = []
    @Published private(set) var irohPairRequests: [IrohPairRequest] = []
    var onIrohPairRequestsChanged: (() -> Void)?
    @Published private(set) var irohHost = false
    @Published private(set) var irohRelays: [String] = []
    func clearIrohTrust(_ peer: BlipPeer) {
        guard iroh else { return }
        var updated = policy
        updated.files.remove(peer.peer)
        updated.peers.remove(peer.peer)
        updated.clipboard.remove(peer.peer)
        recentRecipients.removeAll { $0.peer == peer.peer }
        savePolicy(updated)
    }
    @Published var state = "Connecting to Blip…"
    @Published var peers: [BlipPeer] = []
    @Published private(set) var people: [BlipPeer] = []
    @Published var transfers: [BlipTransfer] = []
    private var transfersOwner = ""
    @Published var problem: String?
    @Published private(set) var policy = BlipPolicy()
    @Published var autoOpen = true
    @Published private(set) var backgroundEnabled = true
    @Published private(set) var customDownloadDirectory = PrefStore.shared.preferences.blipDownloadDirectory
    var downloadDirectory: URL {
        customDownloadDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? BlipMacPaths.defaultReceivedDirectory
    }
    var receivedDirectoryRoots: [URL] {
        let previous = (PrefStore.shared.preferences.previousBlipDownloadDirectories ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let roots = [downloadDirectory] + previous + [BlipMacPaths.defaultReceivedDirectory, URL.downloadsDirectory.appendingPathComponent("myDrive", isDirectory: true)]
        var seen = Set<URL>()
        return roots.filter { seen.insert($0).inserted }
    }
    @Published private(set) var sending = false
    @Published private(set) var sendingPeer: String?
    @Published private(set) var preparingSend = false
    @Published private(set) var sendMessage: String?
    @Published private(set) var relayWaiting = 0
    @Published private(set) var relayQueued: [BlipQueuedSend] = []
    @Published private(set) var receiving = Set<String>()
    @Published private(set) var recentRecipients: [BlipRecentRecipient] = []
    @Published private(set) var directoryRecipients: [BlipPeer] = []
    @Published private(set) var directoryQuery = ""
    @Published private(set) var directorySearchStatus = ""
    private var directoryGeneration = 0
    private var activeDirectoryGeneration: Int?
    private var directoryDelay: Task<Void, Never>?
    private var directoryRequest: Task<Void, Never>?
    private var recentOwner = ""
    private var recentUpdates: Task<Void, Never>?
    private let root: URL
    private var task: Task<Void, Never>?
    private var session = ""
    private(set) var account = ""
    @Published private(set) var autoCopiedTransferID: String?
    private var clipboardPending: [String: String] = [:]
    private var noticeSession=""
    private var noticeStates:[String:String]=[:]
    private var contacts:BlipContactStore?
    private var claims: BlipClaims?
    private var canSavePolicy = true
    private var refreshing = false
    let client: BlipMacClient
    private var adapterAvailable = false
    private var receiveReady = false
    private var nextReceiveSetup = Date.distantPast
    private var receiveSetupProblem: String?
    private var receivedPolicyOwner = ""
    private var nextReceiveAttempt = [String: Date]()
    private var nextNamePublish = Date.distantPast
    private var namingOwner = ""
    @Published private(set) var cancellingSends = Set<String>()
    private var activity: NSObjectProtocol?
    private var backgroundProcess: Process?
    private var backgroundInput: FileHandle?
    private var backgroundFailure: String?
    private var nextHostAttempt = Date.distantPast
    private var hostStartedAt = Date.distantPast
    private var selfPeer = ""
    private var connectedPeers = Set<String>()
    private var irohRosterRevision = 0
    private var relayReceived: [String: BlipTransfer] = [:]
    private var relaySession = ""
    private var relayTransportState = ""
    private var nextRelayDiscovery = Date.distantPast
    var recipients: [BlipPeer] {
        peers.filter { connectedPeers.contains($0.peer) && $0.peer != selfPeer }.sorted {
            let contactOrder = ($0.contactName ?? "").localizedCaseInsensitiveCompare($1.contactName ?? "")
            if contactOrder != .orderedSame { return contactOrder == .orderedAscending }
            let deviceOrder = $0.displayName.localizedStandardCompare($1.displayName)
            return deviceOrder == .orderedSame ? $0.peer < $1.peer : deviceOrder == .orderedAscending
        }
    }
    var connected: Bool { !selfPeer.isEmpty }
    var recipientOwner: String { selfPeer }
    var recentActivityTransfers: [BlipTransfer] { connected && selfPeer == transfersOwner ? transfers : [] }
    var outboxDirectory: URL { root.appendingPathComponent("outbox", isDirectory: true) }

    func dismissFailure(_ transfer: BlipTransfer) {
        guard transfer.failedIncoming, transfersOwner == selfPeer, !selfPeer.isEmpty,
              let claims, let index = transfers.firstIndex(where: { $0.id == transfer.id && $0.failedIncoming }) else { return }
        do {
            try claims.dismissFailure(transfer, owner: selfPeer)
            transfers[index].dismissed = true
        } catch { problem = "Could not save the dismissal." }
    }

    func reportSend(_ message: String) { sendMessage = message }

    func send(_ payload: BlipSendPayload, to peer: BlipPeer) {
        guard !sending, connected, (recipients + people + directoryRecipients).contains(where: { $0.peer == peer.peer }) else {
            payload.discard()
            reportSend("This device is unavailable. Refresh the device list before sending.")
            return
        }
        let sender = selfPeer
        let paths = payload.files.map(\.path)
        let destination = peer.peer
        sending = true
        sendingPeer = destination
        sendMessage = nil
        Task {
            defer { sendingPeer = nil; sending = false }
            do {
                if try await queueRelay(paths: paths, target: peer, owner: sender) {
                    payload.discard()
                    sendMessage = nil
                } else {
                    _ = try await self.client.request("send", ["paths": paths, "peer": destination, "owner": sender])
                    sendMessage = nil
                }
                await updateRecents("remember", owner: sender, peer: peer)
            } catch {
                reportSend("Send unconfirmed. Refresh the device list before retrying.")
            }
            await refresh()
        }
    }

    func suggestRecipients(_ text: String, immediate: Bool = false) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = selfPeer
        if query.caseInsensitiveCompare(directoryQuery) == .orderedSame,
           !immediate || activeDirectoryGeneration == directoryGeneration { return }
        directoryDelay?.cancel()
        directoryGeneration &+= 1
        let generation = directoryGeneration
        directoryQuery = query
        directoryRecipients = []
        directorySearchStatus = ""
        guard !iroh, !owner.isEmpty, !query.isEmpty else { return }
        directorySearchStatus = "Searching Blip…"
        directoryDelay = Task { [weak self] in
            if !immediate {
                do { try await Task.sleep(for: .milliseconds(350)) }
                catch { return }
            }
            guard let self, !Task.isCancelled, self.directoryGeneration == generation else { return }
            let previous = self.directoryRequest
            self.directoryRequest = Task { [weak self] in
                await previous?.value
                guard let self, self.isCurrentDirectoryLookup(generation, owner: owner) else { return }
                self.activeDirectoryGeneration = generation
                defer { self.activeDirectoryGeneration = nil }
                do {
                    let value = try await self.client.request("search", ["text": query, "owner": owner])
                    guard self.isCurrentDirectoryLookup(generation, owner: owner) else { return }
                    let devices = try JSONDecoder().decode([BlipPeer].self,
                        from: JSONSerialization.data(withJSONObject: value.array("people") + value.array("devices")))
                    self.directoryRecipients = devices.filter { $0.peer.caseInsensitiveCompare(owner) != .orderedSame }
                    self.directorySearchStatus = ""
                } catch {
                    if self.isCurrentDirectoryLookup(generation, owner: owner) {
                        self.directorySearchStatus = error.localizedDescription
                    }
                }
            }
        }
    }

    private func isCurrentDirectoryLookup(_ generation: Int, owner: String) -> Bool {
        directoryGeneration == generation && selfPeer == owner
    }

    func isArchived(_ peer: BlipPeer) -> Bool {
        recentOwner == selfPeer && recentRecipients.contains {
            $0.archived != nil && $0.peer.caseInsensitiveCompare(peer.peer) == .orderedSame
        }
    }

    func archiveRecipient(_ target: String, peer: BlipPeer?) {
        let owner = selfPeer
        Task { await updateRecents("archive", owner: owner, peer: peer, target: target) }
    }

    func restoreRecipient(_ target: String) {
        let owner = selfPeer
        Task { await updateRecents("restore", owner: owner, target: target) }
    }

    func renameRecent(_ target: String, displayed: String, nickname: String?, person: Bool) {
        let owner = selfPeer
        guard BlipPolicy.exactPeer(owner) else { return }
        let prompt = NSAlert()
        prompt.messageText = person ? "Person name" : "Device name"
        prompt.addButton(withTitle: "Save")
        prompt.addButton(withTitle: "Cancel")
        let field = NSTextField(string: nickname ?? "")
        field.placeholderString = displayed
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        prompt.accessoryView = field
        guard Self.runSignInPrompt(prompt, field: field) == .alertFirstButtonReturn, selfPeer == owner else { return }
        let name = field.stringValue
        Task { await updateRecents("rename", owner: owner, target: target, name: name) }
    }

    private func updateRecents(_ action: String, owner: String, peer: BlipPeer? = nil,
                               target: String? = nil, name: String? = nil) async {
        let previous = recentUpdates
        let update = Task {
            await previous?.value
            await changeRecents(action, owner: owner, peer: peer, target: target, name: name)
        }
        recentUpdates = update
        await update.value
    }

    private func recent(_ peer: BlipPeer) -> JSON {
        var result: JSON = ["peer": peer.peer, "label": recipientLabel(peer)]
        if let person = peer.contactName { result["person"] = person }
        if peer.hasDeviceName { result["device"] = peer.displayName }
        return result
    }

    private func changeRecents(_ action: String, owner: String, peer: BlipPeer?, target: String?, name: String?) async {
        guard BlipPolicy.exactPeer(owner) else { return }
        let labels = Dictionary((recipients + people).map { ($0.peer.lowercased(), recent($0)) },
                                uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let previous = transfers.filter {
            $0.direction == "Outgoing" && $0.confirmed && labels[$0.peer.lowercased()] != nil &&
                $0.item_names?.first?.hasPrefix("mydrive-relay-v1.") != true
        }.sorted { ($0.updated_at ?? 0) > ($1.updated_at ?? 0) }
        let seed: [JSON] = previous.compactMap { transfer in
            let peer = transfer.peer.lowercased()
            guard seen.insert(peer).inserted else { return nil }
            return labels[peer]
        }
        var payload: JSON = ["owner": owner, "seed": Array(seed.prefix(24))]
        if let peer { payload["recipient"] = recent(peer) }
        if let target { payload["target"] = target }
        if let name { payload["name"] = name }
        do {
            let result = try await CoreBridge.shared.call(action: "blip.recents." + action,
                request: ["data_dir": Paths.dataDir.path, "payload": payload])
            guard selfPeer == owner, recentOwner == owner else { return }
            recentRecipients = try JSONDecoder().decode([BlipRecentRecipient].self,
                from: JSONSerialization.data(withJSONObject: result ?? []))
            if iroh { recentRecipients.removeAll { !connectedPeers.contains($0.peer) } }
        } catch {
            if selfPeer == owner { reportSend(error.localizedDescription) }
        }
    }

    private func sameAccount(_ peer: String, _ account: String) -> Bool {
        BlipPolicy.exactPeer(peer) && peer.split(separator: ":").first?.lowercased() == account.lowercased()
    }

    private func queueRelay(paths: [String], target: BlipPeer, owner: String) async throws -> Bool {
        if iroh { return false }
        guard receiveReady, sameAccount(target.peer, account), isTrusted(target, for: \.files) else { return false }
        let snapshot = try await self.client.request("poll", ["owner": owner])
        let status = snapshot.dict("status")
        guard status.bool("authenticated"), status.str("user_id") + ":" + status.str("device_id") == owner else { return false }
        let devices = snapshot["devices"] as? [JSON] ?? []
        guard let final = devices.first(where: { $0.str("peer") == target.peer && !$0.bool("history") }),
              final.bool("can_relay"), final["online"] as? Bool == false else { return false }
        let relays = devices.filter {
            policy.files.contains($0.str("peer").lowercased()) && $0.bool("can_relay") && $0.bool("online") && !$0.bool("history") &&
            $0.str("peer").lowercased() != owner.lowercased() && $0.str("peer").lowercased() != target.peer.lowercased() &&
            sameAccount($0.str("peer"), status.str("user_id"))
        }.map { $0.str("peer") }
        guard let relay = relays.first else { return false }
        _ = try await CoreBridge.shared.call(action: "relay.stage", request: ["data_dir": Paths.dataDir.path,
            "payload": ["self": owner, "target": target.peer, "relay": relay, "alternatives": Array(relays.dropFirst()), "paths": paths]], timeout: 3600)
        nextRelayDiscovery = .distantPast
        return true
    }

    private func updateRelay(_ snapshot: JSON, owner: String, rawTransfers: [BlipTransfer]) async throws {
        if relaySession != owner {
            relayReceived.removeAll(); relayQueued = []; relaySession = owner; relayTransportState = ""; nextRelayDiscovery = .distantPast
        }
        let transports = rawTransfers.filter {
            sameAccount($0.peer, account) && $0.item_names?.count == 1 &&
                $0.item_names?.first?.hasPrefix("mydrive-relay-v1.") == true
        }
        let transportState = transports.sorted { $0.id < $1.id }
            .map { "\($0.id):\($0.status):\($0.completed):\($0.has_error)" }.joined(separator: "|")
        let now = Date()
        if relayWaiting == 0, transportState == relayTransportState,
           !transports.contains(where: \.isLive), now < nextRelayDiscovery { return }
        let payload: JSON = ["self": owner, "inbox": downloadDirectory.path,
                             "relay_enabled": relayEnabled,
                             "approved": policy.account.lowercased() == account.lowercased() ? Array(policy.files) : [],
                             "previous_inboxes": PrefStore.shared.preferences.previousBlipDownloadDirectories ?? [],
                             "downloads": URL.downloadsDirectory.path,
                             "devices": snapshot.array("devices"), "transfers": snapshot.array("transfers")]
        guard let result = try await CoreBridge.shared.call(action: "relay.tick",
                request: ["data_dir": Paths.dataDir.path, "payload": payload], timeout: 10) as? JSON else { return }
        relayTransportState = transportState
        nextRelayDiscovery = now.addingTimeInterval(30)
        relayWaiting = Int(result.int64("waiting"))
        relayQueued = try JSONDecoder().decode([BlipQueuedSend].self,
            from: JSONSerialization.data(withJSONObject: result.array("queued")))
        let command = result.dict("command")
        let id = command.str("id")
        switch command.str("action") {
        case "accept":
            _ = try await self.client.request("accept", ["id": id, "owner": owner])
        case "send":
            guard let paths = command["paths"] as? [String] else { return }
            _ = try await self.client.request("send", ["paths": paths, "peer": command.str("peer"), "owner": owner, "id": id])
        case "deliver":
            guard let transport = rawTransfers.first(where: { $0.id == id && $0.direction == "Incoming" && $0.confirmed }),
                  sameAccount(transport.peer, account), let paths = command["paths"] as? [String] else { return }
            var delivery = transport
            delivery.received_items = paths.compactMap { path in
                var folder: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &folder) else { return nil }
                return BlipReceivedItem(name: URL(fileURLWithPath: path).lastPathComponent, path: path, is_directory: folder.boolValue)
            }
            delivery.item_names = delivery.received_items?.map(\.name)
            relayReceived[id] = delivery
            guard autoOpen, policy.allows(transport, account: account) else { return }
            let shortcuts = paths.filter { ["url", "webloc"].contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }.prefix(16)
            var opened = Set<URL>()
            var allOpened = !shortcuts.isEmpty && shortcuts.count == paths.count
            for path in shortcuts {
                let shortcut = ReceivedShortcut.capture(path, transfer: delivery, inbox: downloadDirectory, relayDelivery: true)
                let link = await Task.detached { BlipWebLink.read(path) }.value
                if let link, autoOpen, policy.allows(transport, account: account),
                   selfPeer == owner {
                    if opened.contains(link) || NSWorkspace.shared.open(link) {
                        opened.insert(link)
                        shortcut?.discard()
                    } else { allOpened = false }
                } else { allOpened = false }
            }
            if allOpened { NotificationCenter.default.post(name: .myDriveBlipNoticeResolved, object: id) }
        default: break
        }
    }
    init(root: URL = Paths.dataDir.appendingPathComponent("Blip", isDirectory: true), iroh: Bool = false) {
        self.iroh = iroh
        client = BlipMacClient(iroh: iroh)
        self.root=root
        if iroh { state = "Starting Iroh..." }
        do {
            let file = root.appendingPathComponent(iroh ? "iroh-policy.json" : "link-policy.json")
            if FileManager.default.fileExists(atPath:file.path) { policy = try JSONDecoder().decode(BlipPolicy.self, from: Data(contentsOf:file)) }
            claims = try BlipClaims(root.appendingPathComponent(iroh ? "iroh-claims.json" : "link-claims.json"))
            if !iroh { contacts=try BlipContactStore(root.appendingPathComponent("sender-catalog.json")) }
        } catch { canSavePolicy = false; problem = "Saved Blip policy or history is unavailable. Its data has been kept." }
    }
    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            var nextFull = ContinuousClock.now
            while !Task.isCancelled {
                let fast = self?.iroh != true && self?.adapterAvailable == true && (self?.standbyProcess?.isRunning == true || self?.relayEnabled == true || UserDefaults.standard.bool(forKey: "BlipUseDestination"))
                let invitationsOnly = fast && ContinuousClock.now < nextFull
                if !invitationsOnly { nextFull = .now + .seconds(2) }
                await self?.refresh(invitationsOnly: invitationsOnly)
                let delay = self?.adapterAvailable == true || self?.backgroundInput != nil ? 2 : 10
                let moving = self?.iroh == true && self?.transfers.contains(where: { $0.status == "Active" || $0.status == "Pending" }) == true
                try? await Task.sleep(for: moving ? .milliseconds(400) : fast ? .milliseconds(180) : .seconds(delay))
            }
        }
    }
    func stop() { task?.cancel(); task = nil; client.stop(); if iroh { Task { await IrohEngine.shared.close() } }; stopBackground(); setActivity(false) }

    @Published private(set) var needsSignIn = false
    @Published private(set) var registrationCodeSent = false
    @Published private(set) var signingIn = false
    private var provisioning = false
    private var downloadRequested = false
    private var triedSendSetup = false
    var canSetUpBlip: Bool { backgroundFailure != nil && backgroundProcess == nil }

    func setUpBlip() {
        guard backgroundProcess == nil else { return }
        downloadRequested = true
        setBackground(true)
    }

    private func ensureBackground() {
        guard !iroh else { return }
        guard backgroundEnabled, backgroundProcess == nil, Date() >= nextHostAttempt else { return }
        nextHostAttempt = Date().addingTimeInterval(30)
        guard (downloadRequested || BlipMacEngine.engineAvailable), let executable = Bundle.main.executableURL else {
            backgroundFailure = BlipMacEngine.missing.localizedDescription
            return
        }
        let process = Process()
        let input = Pipe()
        process.executableURL = executable
        provisioning = downloadRequested
        downloadRequested = false
        process.arguments = ["--blip-background-engine"] + (provisioning ? ["--download"] : [])
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] child in
            let status = child.terminationStatus
            Task { @MainActor in
                guard let self, self.backgroundProcess === child else { return }
                self.backgroundProcess = nil
                self.provisioning = false
                try? self.backgroundInput?.close()
                self.backgroundInput = nil
                let failure = BlipMacEngine(rawValue: status) ?? .launch
                self.backgroundFailure = self.backgroundEnabled ? failure.localizedDescription : nil
                self.nextHostAttempt = self.backgroundEnabled ? Date().addingTimeInterval(30) : .distantPast
            }
        }
        do {
            try process.run()
            backgroundProcess = process
            backgroundInput = input.fileHandleForWriting
            backgroundFailure = nil
            hostStartedAt = Date()
        } catch { backgroundFailure = BlipMacEngine.launch.localizedDescription }
    }

    func prepareSend(_ action: @escaping () -> Void, onUnavailable: @escaping () -> Void = {}) {
        guard !sending, !preparingSend else { onUnavailable(); return }
        if connected && adapterAvailable { action(); return }
        if !iroh, backgroundEnabled, !adapterAvailable, !triedSendSetup {
            triedSendSetup = true
            downloadRequested = true
        }
        preparingSend = true
        reportSend(iroh ? "Starting Iroh..." : "Connecting to Blip...")
        if !adapterAvailable && backgroundProcess == nil { nextHostAttempt = .distantPast }
        Task {
            defer { preparingSend = false }
            let deadline = Date().addingTimeInterval(downloadRequested || provisioning ? 155 : 35)
            repeat {
                await refresh()
                if connected {
                    sendMessage = nil
                    action()
                    return
                }
                if needsSignIn { break }
                if !adapterAvailable && (!backgroundEnabled || backgroundFailure != nil) { break }
                try? await Task.sleep(for: .milliseconds(500))
            } while Date() < deadline && !Task.isCancelled
            onUnavailable()
            reportSend(problem ?? backgroundFailure ?? state)
        }
    }

    @Published private(set) var standbyWaiting = 0
    private var standbyProcess: Process?
    private var standbyInput: FileHandle?
    private var nextStandbyAttempt = Date.distantPast

    var standbyConfigured: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("standby/route.json").path)
    }

    private func stopStandby() {
        try? standbyInput?.close()
        standbyInput = nil
        standbyWaiting = 0
    }

    private var handoffEditors = 0
    func beginHandoffSettings() { handoffEditors += 1 }
    func endHandoffSettings() {
        handoffEditors = max(0, handoffEditors - 1)
        if handoffEditors == 0 && (!relayEnabled || !standbyConfigured) { stopStandby() }
    }
    private func startStandbyIfNeeded() throws -> Bool {
        if standbyProcess?.isRunning != true {
            let child = Process(), pipe = Pipe()
            child.executableURL = Bundle.main.executableURL
            child.arguments = ["--blip-background-engine"]
            var environment = BlipMacPaths.environment
            environment["MYDRIVE_BLIP_SLOT"] = "standby"
            child.environment = environment
            child.standardInput = pipe
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            nextStandbyAttempt = Date().addingTimeInterval(4)
            try child.run()
            standbyProcess = child
            standbyInput = pipe.fileHandleForWriting
            return true
        }
        return false
    }

    func manageHandoff(_ input: JSON) async throws -> JSON {
        guard handoffEditors > 0, backgroundEnabled, !selfPeer.isEmpty, selfPeer == input.str("primary") else {
            throw BlipReceiverError.message("Reconnect the local account and reopen handoff settings.")
        }
        let started = try startStandbyIfNeeded()
        if started {
            for _ in 0..<24 {
                try await Task.sleep(for:.milliseconds(250))
                if FileManager.default.fileExists(atPath: FileManager.default.temporaryDirectory.appendingPathComponent("md-standby/sock").path) { break }
            }
        }
        try Task.checkCancellation()
        return try await self.client.request("standby-manage", input)
    }

    private func updateStandby(_ identity: String) async throws {
        guard relayEnabled, backgroundEnabled, standbyConfigured else {
            if standbyInput != nil && handoffEditors == 0 { stopStandby() }
            return
        }
        guard Date() >= nextStandbyAttempt else { return }
        if try startStandbyIfNeeded() { return }
        let reply = try await self.client.request("standby", ["primary": identity, "approved": Array(policy.files)])
        let count = Int(reply.int64("waiting"))
        if count != standbyWaiting { standbyWaiting = count }
    }

    private func stopBackground() {
        stopStandby()
        try? backgroundInput?.close()
        backgroundInput = nil
    }

    func setBackground(_ enabled: Bool) {
        backgroundEnabled = enabled
        PrefStore.shared.update { $0.blipBackgroundReceiving = enabled }
        nextHostAttempt = .distantPast
        backgroundFailure = nil
        if !enabled { stopBackground() }
        Task { await refresh() }
    }
    private func setActivity(_ enabled: Bool) {
        if enabled && activity == nil {activity=ProcessInfo.processInfo.beginActivity(options:.userInitiatedAllowingIdleSystemSleep,reason:"Watch for incoming Blip transfers")}
        if !enabled,let activity {ProcessInfo.processInfo.endActivity(activity);self.activity=nil}
    }
    func pairIrohDevice(id: String, name: String, owner: String) async throws {
        guard iroh, connected, owner == selfPeer else { throw CoreError(message: "Iroh device changed.") }
        let reply = try await client.request("pair", ["id": id, "name": name, "owner": owner])
        guard owner == selfPeer else { throw CoreError(message: "Iroh device changed.") }
        try applyIrohPair(reply)
    }

    func requestIrohPair(id: String, name: String, owner: String) async throws {
        guard iroh, connected, owner == selfPeer else { throw CoreError(message: "Iroh device changed.") }
        let reply = try await client.request("pair.request", ["id": id, "name": name, "owner": owner])
        guard owner == selfPeer else { throw CoreError(message: "Iroh device changed.") }
        irohRosterRevision += 1
        updateIrohPairRequests(reply)
        sendMessage = reply.bool("paired") ? "Already paired with " + name + "." : nil
    }

    func answerIrohPair(_ request: IrohPairRequest, _ action: String) async throws {
        guard iroh, connected else { throw CoreError(message: "Iroh is unavailable.") }
        let owner = selfPeer
        let reply = try await client.request("pair." + action, ["id": request.requestID, "peer": request.peer, "owner": owner])
        guard owner == selfPeer else { throw CoreError(message: "Iroh device changed.") }
        irohRosterRevision += 1
        updateIrohPairRequests(reply)
        if action == "accept" { try applyIrohPair(reply, approvedRequest: true) }
    }

    private func updateIrohPairRequests(_ reply: JSON) {
        let requests = reply.array("pair_requests").compactMap { ($0 as? JSON).flatMap(IrohPairRequest.init) }
        guard requests != irohPairRequests else { return }
        irohPairRequests = requests
        onIrohPairRequestsChanged?()
    }

    private func applyIrohPair(_ reply: JSON, approvedRequest: Bool = false) throws {
        let row = try JSONDecoder().decode(BlipPeer.self,
            from: JSONSerialization.data(withJSONObject: reply.dict("device")))
        // A poll that started before the save must not restore the old roster.
        irohRosterRevision += 1
        connectedPeers.insert(row.peer)
        if let index = peers.firstIndex(where: { $0.peer == row.peer }) {
            peers[index] = row
        } else {
            peers.append(row)
        }
        let deviceID = row.peer.filter { $0 != "-" && $0 != ":" }
        irohNearby.removeAll { $0.id == deviceID }
        sendMessage = approvedRequest || row.online == true ? "Paired with " + row.name + "." :
            "Paired with " + row.name + " here. Both devices need to pair."
    }

    func refresh() async { await refresh(invitationsOnly: false) }
    private func refresh(invitationsOnly: Bool) async {
        guard !refreshing else { return }; refreshing = true; defer { refreshing = false }
        ensureBackground()
        let rosterRevision = irohRosterRevision
        let value: JSON
        do {
            value = try await client.poll(checkHandoff: relayEnabled && standbyProcess?.isRunning == true)
            guard !Task.isCancelled else { return }
            // Do not rebuild history or run unrelated relay work on idle fast polls.
            if invitationsOnly && !value.bool("handoff_invited") && !value.array("transfers").compactMap({ $0 as? JSON }).contains(where: {
                $0.str("direction") == "Incoming" && $0.str("status") == "Invited" && !$0.bool("dismissed") && !$0.bool("has_error")
            }) { return }
            adapterAvailable = true
        } catch is BlipMacClient.Unavailable {
            guard !Task.isCancelled else { return }
            adapterAvailable = false
            receiveReady = false
            let starting = backgroundEnabled && backgroundInput != nil &&
                Date().timeIntervalSince(hostStartedAt) < (provisioning ? 150 : 30)
            if backgroundInput != nil && !starting {
                stopBackground()
                backgroundFailure = BlipMacEngine.launch.localizedDescription
            }
            if starting {
                state = provisioning ? "Setting up Blip…" : "Starting Blip in the background…"
                problem = nil
            } else {
                state = backgroundEnabled ? "Blip background service is unavailable" : "Blip background service is off"
                problem = backgroundFailure
            }
            needsSignIn = false
            session = ""; selfPeer = ""; setActivity(false)
            return
        } catch {
            guard !Task.isCancelled else { return }
            adapterAvailable = false
            receiveReady = false
            problem = error.localizedDescription
            state = iroh ? "Iroh needs attention" : "Blip needs attention"
            session = ""; selfPeer = ""; setActivity(false)
            return
        }
        do {
            let status = value.dict("status")
            if iroh {
                let username = value.str("username")
                if irohUsername != username { irohUsername = username }
                let publishedName = value.str("username_name")
                if irohUsernameName != publishedName { irohUsernameName = publishedName }
                let nearby = value.array("nearby").compactMap { ($0 as? JSON).flatMap(IrohNearbyDevice.init) }
                if rosterRevision == irohRosterRevision {
                    if irohNearby != nearby { irohNearby = nearby }
                    updateIrohPairRequests(value)
                }
                let id = status.str("iroh_id")
                if irohID != id { irohID = id }
                let recovery = value["recovery_count"] as? Int ?? 0
                if irohRecovery != recovery { irohRecovery = recovery }
                if irohHost != value.bool("host") { irohHost = value.bool("host") }
                let ids = value["relays"] as? [String] ?? []
                if ids != irohRelays { irohRelays = ids }
                let holding = value["holding"] as? Int ?? 0
                if relayWaiting != holding { relayWaiting = holding }
            }
            let managed = !status.bool("desktop_session")
            receiveReady = !managed || status.bool("native_auto_accept_disabled")
            provisioning = false
            let nextNeedsSignIn = managed && !status.bool("authenticated")
            if needsSignIn != nextNeedsSignIn { needsSignIn = nextNeedsSignIn }
            let codeSent = nextNeedsSignIn && status.str("registration") == "CODE_SENT"
            if !signingIn && registrationCodeSent != codeSent { registrationCodeSent = codeSent }
            guard status.bool("authenticated") else {
                state = "Sign in to Blip"
                problem = needsSignIn ? nil : "Set up a myDrive Blip profile to sign in here."
                stopStandby()
                account="";session="";selfPeer="";peers=[];people=[];transfers=[];setActivity(false);return
            }
            account = status.str("user_id"); guard UUID(uuidString:account) != nil else { throw BlipReceiverError.message("Blip identity could not be verified.") }
            let identity = account + ":" + status.str("device_id")
            let data = try JSONSerialization.data(withJSONObject:value.array("transfers"))
            let rawTransfers = try JSONDecoder().decode([BlipTransfer].self, from:data)
            selfPeer = identity
            if receivedPolicyOwner != identity {
                receivedPolicyOwner = identity
                nextReceiveSetup = .distantPast
                receiveSetupProblem = nil
                nextReceiveAttempt.removeAll()
            }
            if receiveReady { receiveSetupProblem = nil }
            if managed, !status.bool("receive_policy_verified"), Date() >= nextReceiveSetup {
                nextReceiveSetup = Date().addingTimeInterval(30)
                do {
                    _ = try await self.client.request("configure-receive", [:])
                    receiveSetupProblem = nil
                } catch { receiveSetupProblem = error.localizedDescription }
            }
            if namingOwner != identity {
                namingOwner = identity
                nextNamePublish = .distantPast
            }
            if status["current_device_named"] as? Bool != true, Date() >= nextNamePublish,
               let name = Host.current().localizedName, !name.isEmpty {
                nextNamePublish = Date().addingTimeInterval(5 * 60)
                let result = try? await self.client.request("publish-name", ["owner": identity, "name": name])
                if result != nil && status["current_device_named"] as? Bool == nil { nextNamePublish = .distantFuture }
            }
            var receiveProblem = receiveSetupProblem
            do { if !iroh { try await updateStandby(identity) } }
            catch {
                nextStandbyAttempt = Date().addingTimeInterval(15)
                receiveProblem = "The standby receiver is unavailable. Queued transfers are kept."
            }
            if receiveReady && !iroh {
                do { try await updateRelay(value, owner: identity, rawTransfers: rawTransfers) }
                catch { receiveProblem = "A relay action needs attention. Stored files are kept." }
            }
            let previous = noticeSession == identity && rawTransfers.contains(where: { $0.direction == "Incoming" && $0.has_error })
                ? Dictionary(grouping: transfers, by: \.id) : [:]
            transfersOwner = identity
            let nextTransfers = rawTransfers.filter {
                !sameAccount($0.peer, account) || ($0.item_names?.count != 1 || $0.item_names?.first?.hasPrefix("mydrive-relay-v1.") != true)
            }.map { transfer in
                var value = transfer
                if claims?.failureDismissed(transfer, owner: identity) == true { value.dismissed = true }
                guard transfer.direction == "Incoming", transfer.has_error,
                      let before = previous[transfer.id]?.first(where: { $0.peer == transfer.peer }) else { return value }
                if (value.total_bytes ?? 0) <= 0 { value.total_bytes = before.total_bytes }
                if value.item_names?.isEmpty != false { value.item_names = before.item_names }
                return value
            } + relayReceived.values.sorted { $0.id < $1.id }
            if iroh && noticeSession == identity {
                let cancelled = Set(nextTransfers.filter { $0.status == "Cancelled" }.map(\.id))
                for item in transfers where item.direction == "Incoming" && item.isLive && cancelled.contains(item.id) {
                    NotificationCenter.default.post(name: .myDriveBlipNoticeResolved, object: item.id)
                }
            }
            if transfers != nextTransfers { transfers = nextTransfers }
            if !receiving.isEmpty || !nextReceiveAttempt.isEmpty {
                let pending = Set(transfers.lazy.filter(\.pending).map(\.id))
                let active = receiving.intersection(pending)
                if active != receiving { receiving = active }
                nextReceiveAttempt = nextReceiveAttempt.filter { pending.contains($0.key) }
            }
            let incomingPeers=try JSONDecoder().decode([BlipPeer].self, from: JSONSerialization.data(withJSONObject:value.array("devices")))
            let nextPeople = try JSONDecoder().decode([BlipPeer].self, from: JSONSerialization.data(withJSONObject:value.array("people")))
            if people != nextPeople { people = nextPeople }
            if !iroh || rosterRevision == irohRosterRevision {
                connectedPeers = Set(incomingPeers.filter { $0.history != true }.map(\.peer))
                let nextPeers = iroh ? incomingPeers : try contacts?.merge(account:account,selfPeer:identity,peers:incomingPeers,transfers:transfers,approved:policy.account.lowercased()==account.lowercased() ? policy.peers.union(policy.files).union(policy.clipboard) : []) ?? incomingPeers
                if peers != nextPeers { peers = nextPeers }
            }
            if recentOwner != identity {
                recentOwner = identity
                recentRecipients = []
                suggestRecipients("")
                await updateRecents("list", owner: identity)
            }
            guard let claims else { throw BlipReceiverError.message("Receive history is unavailable. Automatic actions are disabled.") }
            if session != identity {
                try claims.skipHistory(transfers, owner: identity)
                session = identity
            }
            let nativeHost = backgroundEnabled && backgroundProcess?.isRunning == true
                && NSRunningApplication.runningApplications(withBundleIdentifier: BlipMacEngine.bundleID).isEmpty
            let nextState = iroh ? "Iroh" : nativeHost ? "Ready in the background" : "Using desktop Blip"
            if state != nextState { state = nextState }
            if problem != receiveProblem { problem = receiveProblem }
            setActivity(true)
            let baseline=noticeSession != identity
            if baseline {
                noticeStates = [:]
                noticeSession = identity
                autoCopiedTransferID = nil
                clipboardPending.removeAll()
            }
            for transfer in transfers where transfer.direction == "Incoming" && (transfer.dismissed != true || transfer.confirmed) {
                await copyAcceptedTransfer(transfer, owner: identity)
                let state = "\(transfer.status):\(transfer.has_error):\(transfer.received_items?.count ?? 0)"
                let changed = noticeStates[transfer.id] != state
                noticeStates[transfer.id]=state
                let live = !transfer.has_error && ["Invited","Pending","Active","Paused","ResumeRequested"].contains(transfer.status)
                if transfer.revokedInvitation {
                    if changed && !baseline {
                        NotificationCenter.default.post(name: .myDriveBlipNoticeResolved, object: transfer.id)
                    }
                    continue
                }
                if changed && (!baseline || live) && claims.shouldNotify(transfer, owner: identity) {
                    NotificationCenter.default.post(name:.myDriveIncomingBlip,object:transfer.id)
                }
            }
            for transfer in transfers where receiveReady && transfer.pending && !receiving.contains(transfer.id) {
                if policy.autoReceive(transfer,account:account,openLinks:autoOpen) {
                    let mark = identity + ":accept:" + transfer.id
                    if !claims.contains(mark), Date() >= (nextReceiveAttempt[transfer.id] ?? .distantPast) {
                        receiving.insert(transfer.id)
                        do {
                            let result = try await self.client.request("accept", ["id": transfer.id, "owner": identity])
                            if result.str("phase") == "receiving_confirmed", policy.allowsClipboard(transfer, account: account) {
                                clipboardPending[transfer.id] = transfer.peer
                            }
                            try claims.claim(mark)
                        } catch {
                            receiving.remove(transfer.id)
                            nextReceiveAttempt[transfer.id] = Date().addingTimeInterval(15)
                            problem = error.localizedDescription
                        }
                    }
                }
            }
            for transfer in transfers where transfer.direction == "Incoming" && transfer.confirmed {
                let skip = identity+":skip:"+transfer.id
                if transfer.dismissed == true || claims.contains(skip) || claims.handledLink(transfer, owner: identity) { continue }
                guard autoOpen && policy.allows(transfer,account:account) else { try claims.claim(skip); continue }
                var openedLinks = Set<URL>()
                var allOpened = transfer.link_only == true
                for location in (transfer.link_files ?? []).prefix(256) {
                    let fileKey = identity+":file:"+transfer.id+":"+location
                    if claims.contains(fileKey) { allOpened = false; continue }
                    let inbox = downloadDirectory
                    let (target, shortcut) = await Task.detached {
                        let shortcut = ReceivedShortcut.capture(location, transfer: transfer, inbox: inbox)
                        return (BlipWebLink.read(location), shortcut)
                    }.value
                    guard let url = target else { allOpened = false; continue }
                    guard autoOpen && policy.allows(transfer,account:account) && session == identity else { allOpened = false; continue }
                    let open = try claims.claim(identity+":link:"+transfer.id+":"+url.absoluteString)
                    try claims.claim(fileKey)
                    if openedLinks.contains(url) || (open && NSWorkspace.shared.open(url)) {
                        openedLinks.insert(url)
                        shortcut?.discard()
                    } else {
                        allOpened = false
                        if open { problem = "The received link could not open. Open it manually from the received folder." }
                    }
                }
                if !openedLinks.isEmpty && allOpened {
                    try claims.recordOpenedLink(transfer, owner: identity)
                    NotificationCenter.default.post(name: .myDriveBlipNoticeResolved, object: transfer.id)
                }
            }
        } catch { problem = error.localizedDescription; state = iroh ? "Iroh needs attention" : "Blip needs attention"; session = "";selfPeer="";setActivity(false) }
    }
    private func copyAcceptedTransfer(_ transfer: BlipTransfer, owner: String) async {
        guard clipboardPending[transfer.id] == transfer.peer else { return }
        if transfer.has_error || transfer.status == "Cancelled" || !policy.allowsClipboard(transfer, account: account) {
            clipboardPending.removeValue(forKey: transfer.id)
            return
        }
        guard transfer.confirmed, transfer.received_items?.isEmpty == false else { return }
        clipboardPending.removeValue(forKey: transfer.id)
        do {
            if try await BlipFileActions.copyAutomatically(transfer, stillAllowed: {
                self.selfPeer == owner && self.policy.allowsClipboard(transfer, account: self.account)
            }) {
                autoCopiedTransferID = transfer.id
            }
        } catch { problem = "Could not copy the received transfer. " + error.localizedDescription }
    }

    func signIn() {
        guard needsSignIn, !signingIn else { return }
        let verifying = registrationCodeSent
        let prompt = NSAlert()
        prompt.messageText = verifying ? "Enter your Blip sign-in code" : "Sign in to Blip"
        let input: NSTextField = verifying ? NSSecureTextField() : NSTextField()
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        input.placeholderString = verifying ? "Sign-in code" : "Email address"
        prompt.accessoryView = input
        prompt.addButton(withTitle: verifying ? "Sign in" : "Send code")
        prompt.addButton(withTitle: "Cancel")
        guard Self.runSignInPrompt(prompt, field: input) == .alertFirstButtonReturn else { return }
        let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        signingIn = true
        Task {
            defer { signingIn = false }
            do {
                _ = try await self.client.request(verifying ? "verify" : "login", ["text": value])
                registrationCodeSent = !verifying
                await refresh()
            } catch { problem = "Blip could not confirm sign-in. Check the email or code and try again." }
        }
    }

    static func runSignInPrompt(_ prompt: NSAlert, field: NSTextField) -> NSApplication.ModalResponse {
        prompt.layout()
        prompt.window.initialFirstResponder = field
        prompt.window.makeFirstResponder(field)
        // The menu-bar app has no Edit menu to route Command-V to the alert's editor.
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            Self.handleSignInPaste(event, in: prompt.window, field: field) ? nil : event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return prompt.runModal()
    }

    static func handleSignInPaste(_ event: NSEvent, in window: NSWindow, field: NSTextField,
                                  paste: (NSTextView) -> Void = { $0.paste(nil) }) -> Bool {
        guard window.windowNumber > 0, event.windowNumber == window.windowNumber,
              AppDelegate.textEditAction(for: event) == #selector(NSText.paste(_:)),
              let editor = field.currentEditor() as? NSTextView, window.firstResponder === editor else {
            return false
        }
        paste(editor)
        return true
    }
    func setTrusted(_ peer: BlipPeer, _ enabled: Bool, for rule: WritableKeyPath<BlipPolicy, Set<String>>) {
        guard canSavePolicy, UUID(uuidString:account) != nil, BlipPolicy.exactPeer(peer.peer) else { return }
        var updated = policy
        if updated.account.lowercased() != account.lowercased() { updated = BlipPolicy(account:account,peers:[]) }
        if enabled { updated[keyPath: rule].insert(peer.peer.lowercased()) }
        else { updated[keyPath: rule].remove(peer.peer.lowercased()) }
        savePolicy(updated)
    }
    var relayEnabled: Bool {
        policy.account.lowercased() == account.lowercased() && policy.relayEnabled
    }
    func setRelayEnabled(_ enabled: Bool) {
        guard canSavePolicy, UUID(uuidString: account) != nil else { return }
        var updated = policy.account.lowercased() == account.lowercased() ? policy : BlipPolicy(account: account)
        updated.relayEnabled = enabled
        savePolicy(updated)
    }
    private func savePolicy(_ updated: BlipPolicy) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try JSONEncoder().encode(updated).write(to: root.appendingPathComponent(iroh ? "iroh-policy.json" : "link-policy.json"), options: .atomic)
            policy = updated
            nextRelayDiscovery = .distantPast
            session = ""
        }
        catch { problem = "Sender approval could not be saved." }
    }
    func isTrusted(_ peer: BlipPeer, for rule: KeyPath<BlipPolicy, Set<String>>) -> Bool {
        policy.account.caseInsensitiveCompare(account) == .orderedSame && policy[keyPath: rule].contains(peer.peer.lowercased())
    }
    func deviceName(_ peer: BlipPeer) -> String {
        let match = peers.first { $0.peer.caseInsensitiveCompare(peer.peer) == .orderedSame }
        let recent = recentOwner == selfPeer
            ? recentRecipients.first { $0.peer.caseInsensitiveCompare(peer.peer) == .orderedSame } : nil
        if let nickname = recent?.nickname, !nickname.isEmpty { return nickname }
        if let nickname = match?.nickname, !nickname.isEmpty { return nickname }
        if peer.hasDeviceName { return peer.displayName }
        if let match, match.hasDeviceName { return match.displayName }
        return recent?.device ?? match?.displayName ?? peer.displayName
    }
    func deviceAvailability(_ peer: BlipPeer) -> String {
        if peer.history == true { return "Previously seen" }
        switch peer.online {
        case true?: return "Online"
        case false?: return "Offline"
        case nil: return "Status unknown"
        }
    }
    func recipientLabel(_ peer: BlipPeer) -> String {
        if peer.isPerson { return personName(peer) ?? "Blip user" }
        let label = deviceName(peer)
        let target = peer.peer.split(separator: ":").first?.lowercased() ?? ""
        let recent = recentRecipients.first { $0.peer.caseInsensitiveCompare(peer.peer) == .orderedSame }
        let distinguish = recent?.nickname?.isEmpty == false || peer.nickname?.isEmpty == false ||
            (recipients + directoryRecipients).contains {
                $0.peer.caseInsensitiveCompare(peer.peer) != .orderedSame &&
                sameAccount($0.peer, target) && !isArchived($0)
            }
        return peer.recipientCaption(account: account, device: label, person: personName(peer),
                                     distinguish: distinguish)
    }
    func personName(_ peer: BlipPeer) -> String? {
        let target = peer.peer.split(separator: ":").first?.lowercased() ?? ""
        let saved = recentRecipients.filter { $0.peer.lowercased().hasPrefix(target + ":") }
        let known = (people + directoryRecipients + peers).filter { $0.peer.lowercased().hasPrefix(target + ":") }
        var candidates = saved.filter { $0.peer.caseInsensitiveCompare(target + ":") == .orderedSame }.map(\.nickname)
        candidates.append(contentsOf: saved.map(\.person_nickname))
        candidates.append(peer.user_name)
        candidates.append(contentsOf: known.map(\.user_name))
        candidates.append(contentsOf: saved.map(\.person))
        candidates.append(peer.contact)
        candidates.append(contentsOf: known.map(\.contact))
        return candidates.compactMap { $0 }.first { !$0.isEmpty }
    }
    func senderLabel(_ identity: String) -> String {
        let peer = (peers + people + directoryRecipients).first { $0.peer.caseInsensitiveCompare(identity) == .orderedSame }
            ?? BlipPeer(peer: identity, name: "")
        return recipientLabel(peer)
    }
    @discardableResult func rename(_ peer:BlipPeer) -> BlipPeer? {
        let owner = account
        let alert=NSAlert();alert.messageText="Device name";alert.informativeText="Choose a name for this device in myDrive.";alert.addButton(withTitle:"Save");alert.addButton(withTitle:"Cancel")
        alert.window.appearance = AppDelegate.appearance(for: PrefStore.shared.preferences.appearance)
        let recent = recentRecipients.first { $0.peer.caseInsensitiveCompare(peer.peer) == .orderedSame }
        let input=NSTextField(string:recent?.nickname ?? peer.nickname ?? "");input.placeholderString=deviceName(peer);input.frame=NSRect(x:0,y:0,width:280,height:24);alert.accessoryView=input
        guard alert.runModal() == .alertFirstButtonReturn, owner == account, let contacts else {return nil}
        do {
            try contacts.setNickname(account: owner, peer: peer.peer, name: input.stringValue)
            var changed = peer
            changed.nickname = String(input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                .filter { !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }.prefix(80))
            if let index = peers.firstIndex(where: { $0.peer == peer.peer }) { peers[index].nickname = changed.nickname }
            if recent != nil {
                let name = changed.nickname
                let identity = selfPeer
                let peerID = peer.peer
                if let index = recentRecipients.firstIndex(where: { $0.peer.caseInsensitiveCompare(peerID) == .orderedSame }) {
                    recentRecipients[index].nickname = name?.isEmpty == false ? name : nil
                }
                Task { await updateRecents("rename", owner: identity, target: peerID, name: name) }
            }
            return changed
        } catch {
            problem = "The device name could not be saved."
            return nil
        }
    }
    func receive(_ transfer: BlipTransfer) {
        let owner = selfPeer
        guard !owner.isEmpty, transfer.pending, UUID(uuidString: transfer.id) != nil,
              BlipPolicy.exactPeer(transfer.peer), receiving.insert(transfer.id).inserted else { return }
        Task {
            do {
                _ = try await self.client.request("accept-manual", ["id": transfer.id, "owner": owner])
                try claims?.claim(owner + ":accept:" + transfer.id)
                await refresh()
            } catch {
                receiving.remove(transfer.id)
                problem = error.localizedDescription
            }
        }
    }
    func cancelSend(_ transfer: BlipTransfer) {
        guard iroh ? transfer.canCancelIroh : (transfer.direction == "Outgoing" && transfer.isLive) else { return }
        cancelOutgoing(id: transfer.id, relay: false)
    }
    func cancelQueuedSend(_ item: BlipQueuedSend) {
        cancelOutgoing(id: item.id, relay: true)
    }
    private func cancelOutgoing(id: String, relay: Bool) {
        let owner = selfPeer
        guard !owner.isEmpty, cancellingSends.insert(id).inserted else { return }
        Task {
            defer { cancellingSends.remove(id) }
            do {
                if relay {
                    _ = try await CoreBridge.shared.call(action: "relay.cancel", request: [
                        "data_dir": Paths.dataDir.path, "payload": ["id": id, "self": owner]
                    ])
                    if selfPeer == owner { relayQueued.removeAll { $0.id == id } }
                    nextRelayDiscovery = .distantPast
                } else {
                    _ = try await self.client.request("cancel", ["id": id, "owner": owner])
                }
                await refresh()
            } catch {
                if selfPeer == owner { reportSend(error.localizedDescription) }
            }
        }
    }
    func setAutoOpen(_ value: Bool) { autoOpen=value;PrefStore.shared.update{$0.blipAutoOpenLinks=value};session="" }
    func setDownloadDirectory(_ selection: URL?) throws {
        let folder = selection?.resolvingSymlinksInPath().standardizedFileURL
        if let folder {
            guard folder.path.hasPrefix("/"),
                  !folder.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                  FileManager.default.isWritableFile(atPath: folder.path) else {
                throw BlipReceiverError.message("Choose a writable folder for downloads.")
            }
        }
        let defaultPath = BlipMacPaths.defaultReceivedDirectory.path
        let selectedPath = folder?.path == defaultPath ? nil : folder?.path
        guard selectedPath != customDownloadDirectory else { return }
        let oldPath = downloadDirectory.path
        let newPath = selectedPath ?? defaultPath
        try PrefStore.shared.save { settings in
            // Transfers already accepted by the relay can finish in their original folder.
            var previous = settings.previousBlipDownloadDirectories ?? []
            previous.removeAll { $0 == newPath || $0 == oldPath }
            previous.append(oldPath)
            settings.previousBlipDownloadDirectories = previous
            settings.blipDownloadDirectory = selectedPath
        }
        reloadDownloadDirectory()
    }

    func reloadDownloadDirectory() {
        customDownloadDirectory = PrefStore.shared.preferences.blipDownloadDirectory
        nextReceiveSetup = .distantPast
        nextRelayDiscovery = .distantPast
        receiveSetupProblem = nil
        Task { await refresh() }
    }

    func openReceived() {
        do {
            let directory = downloadDirectory
            if customDownloadDirectory == nil {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                  NSWorkspace.shared.open(directory) else {
                throw BlipReceiverError.message("The download folder could not open.")
            }
        } catch {
            problem = "The download folder could not open. Check the folder in Settings."
        }
    }
}

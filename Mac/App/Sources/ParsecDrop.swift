import AppKit
import CoreGraphics
import UniformTypeIdentifiers

@MainActor final class ParsecDrop {
    private struct Session: Hashable {
        let window: CGWindowID
        let process: pid_t
        let launched: Date?
    }

    private struct Route {
        let session: Session
        let owner: String
        let peer: BlipPeer?
    }

    private let receiver: BlipReceiver
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 230, height: 66),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let target = ParsecDropView(frame: .zero)
    private struct Connection {
        let app: NSRunningApplication
        let owner: String
        let peer: BlipPeer
    }

    private var connection: Connection?
    private var starting = false
    private var timer: Timer?
    private var idlePoint: CGPoint?
    private var startPoint: CGPoint?
    private var sourceProcess: pid_t?
    private var candidate: Session?
    private var screenshotPairs: [Session: (owner: String, peer: String)] = [:]
    private var frontWindowAtPopupOpen: Session?
    private var pairing = false
    private var hoverSince = Date.distantFuture
    private var shown: Route?
    private var lastPressed = Date.distantPast

    init(receiver: BlipReceiver) {
        self.receiver = receiver
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        panel.contentView = target
        target.canDrop = { [weak self] choose in self?.canSend(choose: choose) == true }
        target.receive = { [weak self] urls, choose in self?.send(urls, choose: choose) == true }
    }

    func rememberFrontWindow() {
        // Keep the target if opening the menu exits a fullscreen Space.
        frontWindowAtPopupOpen = receiver.connected && NSWorkspace.shared.runningApplications.contains(where: Self.isParsec)
            ? window(at: nil)?.0 : nil
    }

    func pairFromScreenshot(allowRememberedWindow: Bool) {
        let owner = receiver.recipientOwner
        guard receiver.connected, !owner.isEmpty, !pairing else { return }
        pruneScreenshotPairs(owner: owner)
        let remembered = allowRememberedWindow ? frontWindowAtPopupOpen : nil
        guard let session = remembered ?? window(at: nil)?.0, isOpen(session) else {
            showPairingError("Bring the Parsec window you want to pair into view, then try again.")
            return
        }
        pairing = true
        Task {
            defer { pairing = false }
            guard let screenshot = chooseScreenshot(for: session), owner == receiver.recipientOwner else { return }
            let values: [String]
            do {
                values = try await Task.detached(priority: .userInitiated) { try ParsecBadge.read(screenshot) }.value
            } catch {
                showPairingError("myDrive couldn’t read that image. Try a new screenshot of the myDrive badge.")
                return
            }
            guard owner == receiver.recipientOwner else { return }
            let recipients = badgeRecipients
            guard let matchedID = ParsecBadge.match(values, owner: owner, recipients: recipients.map(\.peer)),
                  let peer = recipients.first(where: { $0.peer.lowercased() == matchedID }) else {
                showPairingError("Take a fresh screenshot showing one myDrive QR badge from a device listed in Blip.")
                return
            }

            let confirmation = NSAlert()
            confirmation.messageText = "Pair with \(receiver.recipientLabel(peer))?"
            confirmation.informativeText = "This adds a named drop target to the Parsec window you brought forward."
            confirmation.addButton(withTitle: "Pair Window")
            confirmation.addButton(withTitle: "Cancel")
            guard confirmation.runModal() == .alertFirstButtonReturn, receiver.recipientOwner == owner else { return }
            guard isOpen(session) else {
                showPairingError("That Parsec window closed. Open the session again and take a fresh screenshot.")
                return
            }
            screenshotPairs[session] = (owner, matchedID)
        }
    }

    private func chooseScreenshot(for session: Session) -> ParsecBadge.Screenshot? {
        let prompt = NSAlert()
        prompt.messageText = "Pair Parsec Window"
        prompt.informativeText = "Use a fresh screenshot of the myDrive QR badge in your frontmost Parsec window. To copy the badge to your clipboard, press Control–Shift–Command–4 and select the badge."
        let paste = prompt.addButton(withTitle: "Paste Screenshot")
        paste.keyEquivalent = "v"
        paste.keyEquivalentModifierMask = .command
        prompt.addButton(withTitle: "Choose Image…")
        prompt.addButton(withTitle: "Cancel")
        let canForget = screenshotPairs[session] != nil
        if canForget { prompt.addButton(withTitle: "Forget Pairing") }
        let response = prompt.runModal()
        switch response {
        case .alertFirstButtonReturn:
            let clipboard = NSPasteboard.general
            guard let data = clipboard.data(forType: .png) ?? clipboard.data(forType: .tiff) else {
                showPairingError("No screenshot was found on the clipboard. Copy the badge or choose a saved screenshot.")
                return nil
            }
            return .clipboard(data)
        case .alertSecondButtonReturn:
            let panel = NSOpenPanel()
            panel.title = "Choose Parsec Screenshot"
            panel.prompt = "Use Screenshot"
            panel.allowedContentTypes = [.image]
            guard panel.runMyDrivePicker() == .OK, let url = panel.url else { return nil }
            return .file(url)
        default:
            if canForget, response.rawValue == NSApplication.ModalResponse.alertThirdButtonReturn.rawValue + 1 {
                screenshotPairs.removeValue(forKey: session)
            }
            return nil
        }
    }

    private func showPairingError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t pair Parsec window"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func connect(_ peer: BlipPeer, edit: Bool) {
        let owner = receiver.recipientOwner
        guard !owner.isEmpty, !starting else { return }
        let key = owner + "/" + peer.peer
        let current = PrefStore.shared.preferences.parsecComputers?[key]
        var host = current ?? ""
        if edit || current == nil {
            let prompt = NSAlert()
            prompt.messageText = "Link a Parsec computer"
            prompt.informativeText = "Copy the Peer ID from Parsec’s Computers tab. A connection to that computer from myDrive will send drops to " + receiver.recipientLabel(peer) + "."
            prompt.addButton(withTitle: edit ? "Save" : "Save & Connect")
            prompt.addButton(withTitle: "Cancel")
            if edit, current != nil { prompt.addButton(withTitle: "Unlink") }
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 24))
            input.placeholderString = "Parsec Peer ID"
            input.setAccessibilityLabel("Parsec Peer ID")
            input.stringValue = host
            prompt.accessoryView = input
            let result = BlipReceiver.runSignInPrompt(prompt, field: input)
            guard owner == receiver.recipientOwner else { return }
            if result == .alertThirdButtonReturn {
                PrefStore.shared.update { $0.parsecComputers?.removeValue(forKey: key) }
                connection = nil
                hide()
                return
            }
            guard result == .alertFirstButtonReturn else { return }
            host = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard host.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil else {
                receiver.reportSend("Enter the Parsec Peer ID shown in the Computers tab.")
                return
            }
            PrefStore.shared.update {
                var computers = $0.parsecComputers ?? [:]
                computers[key] = host
                $0.parsecComputers = computers
            }
            if edit { connection = nil; hide(); return }
        }

        let urls = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Parsec.app"),
            URL(fileURLWithPath: "/Applications/Parsec.app", isDirectory: true)
        ]
        guard let url = urls.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            receiver.reportSend("Install Parsec to connect to a linked computer.")
            return
        }
        let existing = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["peer_id=" + host]
        connection = nil
        hide()
        starting = true
        Task {
            defer { starting = false }
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                guard owner == receiver.recipientOwner else { return }
                guard !existing.contains(app.processIdentifier), !app.isTerminated else {
                    receiver.reportSend("Parsec reused an existing session. Use the recipient row to send files.")
                    return
                }
                connection = Connection(app: app, owner: owner, peer: peer)
            } catch { receiver.reportSend("Could not open Parsec. " + error.localizedDescription) }
        }
    }

    private func route(for session: Session) -> Route {
        let owner = receiver.recipientOwner
        let peer: BlipPeer?
        if let pair = screenshotPairs[session], pair.owner == owner {
            peer = badgeRecipients.first { $0.peer.lowercased() == pair.peer }
        } else if let connection, !connection.app.isTerminated, connection.owner == owner,
           connection.app.processIdentifier == session.process, connection.app.launchDate == session.launched {
            peer = (receiver.recipients + receiver.people + receiver.directoryRecipients)
                .first { $0.peer == connection.peer.peer && !receiver.isArchived($0) }
        } else {
            peer = nil
        }
        return Route(session: session, owner: owner, peer: peer)
    }

    func beginPointerPress() {
        guard receiver.connected, !receiver.sending, !receiver.preparingSend,
              NSWorkspace.shared.runningApplications.contains(where: Self.isParsec) else { return }
        pruneScreenshotPairs(owner: receiver.recipientOwner)
        let point = NSEvent.mouseLocation
        idlePoint = point
        startPoint = point
        // The same screen coordinates can belong to Finder before a Space switch
        // and to fullscreen Parsec after it. Track the source process.
        sourceProcess = window(at: point)?.0.process
        candidate = nil
        hide()
        start()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        shown = nil
        candidate = nil
        screenshotPairs.removeAll()
        connection = nil
        panel.orderOut(nil)
    }

    private func start() {
        guard timer == nil else { return }
        timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    private func tick() {
        let now = Date()
        let point = NSEvent.mouseLocation
        guard NSEvent.pressedMouseButtons & 1 == 1 else {
            idlePoint = point
            startPoint = nil
            sourceProcess = nil
            if now.timeIntervalSince(lastPressed) > 0.3 {
                candidate = nil
                hide()
                timer?.invalidate()
                timer = nil
            }
            return
        }
        lastPressed = now
        if startPoint == nil { startPoint = idlePoint ?? point }
        guard let startPoint, hypot(point.x - startPoint.x, point.y - startPoint.y) >= 20,
              NSApp.modalWindow == nil, receiver.connected, !receiver.sending, !receiver.preparingSend,
              let (session, bounds) = window(at: point), sourceProcess != session.process else {
            candidate = nil
            hide()
            return
        }
        if candidate != session {
            hide()
            candidate = session
            hoverSince = now
            return
        }
        let elapsed = now.timeIntervalSince(hoverSince)
        guard elapsed >= 0.24 else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(point) }?.frame ?? bounds
        let area = screen.intersection(bounds)
        let match = route(for: session)
        let route = area.width >= 342 ? match : Route(session: session, owner: match.owner, peer: nil)
        if let shown, shown.session == session, panel.frame.contains(point),
           shown.peer?.peer == route.peer?.peer { return }
        hide()
        shown = route
        target.label.stringValue = route.peer == nil ? "Send with Blip" : "Choose recipient"
        target.computer.stringValue = "Drop to open the picker"
        target.setDirectRecipient(route.peer.map(receiver.recipientLabel), cursor: point)
        let size = CGSize(width: route.peer == nil ? min(230, area.width) : 342, height: min(66, area.height))
        // Keep the picker under the original hover. Sending directly is a separate target.
        let center = route.peer == nil ? size.width / 2 : (size.width - 148) / 2
        panel.setFrame(CGRect(x: max(area.minX, min(area.maxX - size.width, point.x - center)),
                              y: max(area.minY, min(area.maxY - size.height, point.y - size.height / 2)),
                              width: size.width, height: size.height), display: true)
        panel.orderFrontRegardless()
    }

    private var badgeRecipients: [BlipPeer] {
        (receiver.recipients + receiver.directoryRecipients).filter {
            BlipPolicy.exactPeer($0.peer) && $0.online != false && !receiver.isArchived($0)
        }
    }

    private func pruneScreenshotPairs(owner: String) {
        guard !screenshotPairs.isEmpty else { return }
        let open = windowOwners(.optionAll)
        screenshotPairs = screenshotPairs.filter { key, pair in
            pair.owner == owner && open.contains(where: { $0.id == key.window && $0.process == key.process })
        }
    }

    private func isOpen(_ session: Session) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: session.process), app.launchDate == session.launched,
              Self.isParsec(app) else { return false }
        return windowOwners(.optionIncludingWindow, session.window).contains {
            $0.id == session.window && $0.process == session.process
        }
    }

    private func windowOwners(_ options: CGWindowListOption, _ relativeTo: CGWindowID = kCGNullWindowID)
        -> [(id: CGWindowID, process: pid_t)] {
        let list = CGWindowListCopyWindowInfo(options, relativeTo) as? [[String: Any]] ?? []
        return list.compactMap { row in
            guard let process = row[kCGWindowOwnerPID as String] as? pid_t,
                  let id = row[kCGWindowNumber as String] as? CGWindowID else { return nil }
            return (id, process)
        }
    }

    private func hide() {
        guard shown != nil else { return }
        shown = nil
        panel.orderOut(nil)
    }

    private func canSend(choose: Bool) -> Bool {
        guard let shown, receiver.connected, !receiver.sending, !receiver.preparingSend,
              shown.owner == receiver.recipientOwner,
              let (actual, _) = window(at: NSEvent.mouseLocation) else { return false }
        return shown.session == actual &&
            (choose || shown.peer == nil || route(for: actual).peer?.peer == shown.peer?.peer)
    }

    private func send(_ candidates: [URL], choose: Bool) -> Bool {
        guard canSend(choose: choose), let route = shown, let urls = FileDropInput.localFiles(candidates) else { return false }
        hide()
        let owner = route.owner
        let peer = choose ? nil : route.peer
        Task {
            guard receiver.recipientOwner == owner else { return }
            if let peer { receiver.send(.forFiles(urls), to: peer) }
            else { receiver.sendDropped(urls) }
        }
        return true
    }

    private static func isParsec(_ app: NSRunningApplication) -> Bool {
        ["parsec", "parsecd"].contains(app.executableURL?.lastPathComponent.lowercased() ?? "") &&
            app.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == "parsec"
    }

    // Without a point, find the frontmost Parsec window in the current Space.
    private func window(at point: CGPoint?) -> (Session, CGRect)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        for row in list {
            guard let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID, Int(id) != panel.windowNumber,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let raw = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }
            let frame = CGRect(x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height)
            if let point, !frame.contains(point) { continue }
            if point == nil, frame.width < 120 || frame.height < 90 { continue }
            // Fullscreen surfaces can sit above the normal window layer.
            if layer > 0 {
                guard NSScreen.screens.contains(where: { screen in
                    (point.map { screen.frame.contains($0) } ?? true) &&
                        frame.contains(screen.frame.insetBy(dx: 10, dy: 10))
                }) else { continue }
            }
            guard let app = NSRunningApplication(processIdentifier: pid), Self.isParsec(app) else {
                if point != nil { return nil }
                continue
            }
            return (Session(window: id, process: pid, launched: app.launchDate), frame)
        }
        return nil
    }
}

@MainActor private final class ParsecDropView: NSView {
    let label = NSTextField(labelWithString: "")
    let computer = NSTextField(labelWithString: "")
    private let directLabel = NSTextField(labelWithString: "")
    private var directCursor: CGPoint?
    var canDrop: (Bool) -> Bool = { _ in false }
    var receive: ([URL], Bool) -> Bool = { _, _ in false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let background = NSVisualEffectView()
        background.material = .popover
        background.state = .active
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        computer.font = .systemFont(ofSize: 11)
        computer.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [label, computer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        let body = NSStackView(views: [stack, directLabel])
        body.spacing = 12
        body.alignment = .centerY
        body.translatesAutoresizingMaskIntoConstraints = false
        directLabel.font = .systemFont(ofSize: 12, weight: .medium)
        directLabel.textColor = .controlAccentColor
        directLabel.alignment = .center
        directLabel.isHidden = true
        addSubview(body)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            body.centerYAnchor.constraint(equalTo: centerYAnchor),
            directLabel.widthAnchor.constraint(equalToConstant: 136)
        ])
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    func setDirectRecipient(_ name: String?, cursor: CGPoint) {
        directLabel.stringValue = name.map { "Send to " + $0 } ?? ""
        directLabel.toolTip = directLabel.stringValue
        directLabel.isHidden = name == nil
        directCursor = name == nil ? nil : cursor
    }

    private func choosingRecipient(_ sender: NSDraggingInfo) -> Bool {
        guard let cursor = directCursor else { return true }
        let moved = hypot(NSEvent.mouseLocation.x - cursor.x, NSEvent.mouseLocation.y - cursor.y) >= 8
        let local = convert(sender.draggingLocation, from: nil)
        return !moved || local.x < bounds.maxX - 148
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]), canDrop(choosingRecipient(sender)) else { return [] }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        canDrop(choosingRecipient(sender)) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return receive(urls, choosingRecipient(sender))
    }
}

// App shell: status item with compact popover, optional full window, timers,
// wake/mount notifications, and second-launch activation.
import AppKit
import Combine
import Network
import SwiftUI
import UserNotifications

private let syncFolderNoticeID = "mydrive.syncthing.folder-offers"

extension Notification.Name {
    static let myDriveShow = Notification.Name("io.mydrive.show")
    static let myDriveAppearance = Notification.Name("io.mydrive.appearance")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    let appState = AppState()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var releasePopoverTask: Task<Void, Never>?
    private var fullWindow: NSWindow?
    private lazy var blipNotice = BlipReceiveNotice(receiverFor: { [appState] id in appState.receiver(for: id) }) { [weak self] id in
        guard let self else { return }
        self.appState.incomingBlipID = id
        self.appState.incomingBlipDetails = true
        self.showPopover(view: self.appState.tab(for: id))
    }
    private var timer: Timer?
    private let networkMonitor = NWPathMonitor()
    private var cancellables = Set<AnyCancellable>()
    private var eventMonitors: [Any] = []
    private var outsidePress: (point: NSPoint, button: Int, dragged: Bool)?
    private var requestingSyncNotificationPermission = false
    private var visibleFullWindow: NSWindow? {
        guard let fullWindow, fullWindow.isVisible, !fullWindow.isMiniaturized else { return nil }
        return fullWindow
    }
    private var isReviewingSyncOffers: Bool {
        (popover.isShown || visibleFullWindow != nil) && appState.view == .sync && appState.dialog == nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        SingleInstance.install { [weak self] in self?.showPopover() }
        setupStatusItem()
        setupPopover()
        setupNotifications()
        UNUserNotificationCenter.current().delegate = self
        appState.onSyncFolderOffersChanged = { [weak self] added in self?.showSyncFolderNotification(for: added) }
        appState.iroh.onIrohPairRequestsChanged = { [weak self] in self?.updateIrohPairingNotification() }
        networkMonitor.pathUpdateHandler = { _ in
            Task { @MainActor in SmbMonitor.shared.checkNow("network") }
        }
        networkMonitor.start(queue: .main)
        installPopoverDismissMonitors()
        refreshWindowAppearance()
        appState.updateWindowIsVisible = { [weak self] in
            guard let self else { return true }
            if self.popover.isShown || self.blipNotice.isShown { return true }
            return self.visibleFullWindow != nil
        }
        appState.startup()

        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.appState.tick()
        }

        appState.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.updateStatusTooltip() }
            }
            .store(in: &cancellables)
        updateStatusTooltip()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    @objc(sendWithMyDrive:userData:error:)
    func sendWithMyDrive(_ pasteboard: NSPasteboard, userData: String?,
                         error: AutoreleasingUnsafeMutablePointer<NSString?>?) {
        var urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.isEmpty {
            let paths = pasteboard.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] ?? []
            urls = paths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        guard !urls.isEmpty, urls.count <= 256 else {
            error?.pointee = "Choose up to 256 files or folders to send with myDrive."
            return
        }
        var seen = Set<URL>()
        let selection = urls.map(\.standardizedFileURL).filter { url in
            url.isFileURL && url.path.hasPrefix("/") && seen.insert(url).inserted &&
                FileManager.default.fileExists(atPath: url.path)
        }
        guard !selection.isEmpty else {
            error?.pointee = "Choose an available file or folder to send with myDrive."
            return
        }
        Task { @MainActor in
            showPopover(view: appState.transferTab)
            appState.selectedReceiver.sendDropped(selection)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        releasePopoverTask?.cancel()
        blipNotice.dismiss()
        timer?.invalidate()
        networkMonitor.cancel()
        SmbMonitor.shared.stop()
        appState.shutdown()
        for monitor in eventMonitors { NSEvent.removeMonitor(monitor) }
        eventMonitors.removeAll()
        SingleInstance.release()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        appState.stoppingUpdateChecks = true
        guard appState.hasPreparedUpdate else { return .terminateNow }
        Task {
            await appState.discardPreparedUpdate()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // The Light/Dark preference applies to the app's own windows only. It must
    // never touch NSApp.appearance: that would restyle the status item, which
    // has to keep following the real menu bar's appearance on its own.
    static func applyAppearance(_ value: String) {
        NotificationCenter.default.post(name: .myDriveAppearance, object: nil,
                                        userInfo: ["value": value])
    }

    static func appearance(for preference: String) -> NSAppearance? {
        switch preference {
        case "light": return NSAppearance(named: .aqua)
        case "dark": return NSAppearance(named: .darkAqua)
        default: return nil
        }
    }

    private func refreshWindowAppearance() {
        let appearance = AppDelegate.appearance(for: PrefStore.shared.preferences.appearance)
        fullWindow?.appearance = appearance
        if let window = popover.contentViewController?.view.window, window !== statusItem?.button?.window {
            window.appearance = appearance
        }
        blipNotice.appearance = appearance
    }

    // MARK: - Status item

    private func setupStatusItem() {
        let item = Self.makeStatusItem()
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.addSubview(StatusFileDropView(button: button, showMenu: { [weak self] in
                self?.showPopover(view: .iroh, activate: false)
            }) { [weak self] urls in
                guard let self else { return }
                self.showPopover()
                self.appState.handleFileDrop(urls)
            })
        }
        statusItem = item
    }

    static func makeStatusItem(persistPosition: Bool = true) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if persistPosition { item.autosaveName = "net.oseanstudio.myDrive" }
        if let button = item.button {
            button.image = statusImage
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("myDrive")
        }
        return item
    }

    static let statusImage: NSImage? = {
        let image = Bundle.main.url(forResource: "StatusMark", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "cloud.fill", accessibilityDescription: "myDrive")
        image?.size = NSSize(width: 20, height: 18)
        image?.isTemplate = true
        image?.accessibilityDescription = "myDrive"
        return image
    }()

    static func setStatusTooltip(_ button: NSStatusBarButton, attentionCount: Int, folderOffers: Int = 0) {
        let tooltip = switch (folderOffers, attentionCount) {
        case (1, _): "myDrive · 1 incoming folder offer"
        case (let offers, _) where offers > 1: "myDrive · \(offers) incoming folder offers"
        case (_, 0): "myDrive"
        case (_, 1): "myDrive · 1 item needs attention"
        default: "myDrive · \(attentionCount) items need attention"
        }
        if button.toolTip != tooltip {
            button.toolTip = tooltip
            button.setAccessibilityHelp(tooltip)
        }
    }

    private func updateStatusTooltip() {
        if let button = statusItem?.button {
            Self.setStatusTooltip(button, attentionCount: appState.attentionCount, folderOffers: appState.syncFolderOffers.count)
            if appState.iroh.irohPairRequests.contains(where: \.incoming) {
                button.toolTip = (button.toolTip ?? "myDrive") + " \u{00B7} Iroh pairing request"
            }
        }
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        guard let event = NSApp.currentEvent, event.type == .rightMouseUp else {
            if popover.isShown {
                popover.performClose(nil)
            } else {
                showPopover()
            }
            return
        }
        blipNotice.dismiss()
        popover.performClose(nil)
        showStatusMenu()
    }

    private func showStatusMenu() {
        let menu = NSMenu()
        let titles: [(String, Selector?)] = [
            ("Open myDrive \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")", #selector(menuOpen(_:))),
            (PopupViewKind.iroh.label, #selector(menuIroh(_:))),
            (PopupViewKind.transfers.label, #selector(menuTransfers(_:))),
            (PopupViewKind.sync.label, #selector(menuSync(_:))),
            (PopupViewKind.connections.label, #selector(menuConnections(_:))),
            ("Activity", #selector(menuActivity(_:))),
            ("Settings", #selector(menuSettings(_:))),
            ("Open full window", #selector(menuExpand(_:))),
            ("Quit myDrive", #selector(menuQuit(_:))),
        ]
        for (index, pair) in titles.enumerated() {
            if index == 6 { menu.addItem(.separator()) }
            let entry = NSMenuItem(title: pair.0, action: pair.1, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc private func menuOpen(_ sender: NSMenuItem) { showPopover() }
    @objc private func menuSync(_ sender: NSMenuItem) { showPopover(view: .sync) }
    @objc private func menuConnections(_ sender: NSMenuItem) { showPopover(view: .connections) }
    @objc private func menuIroh(_ sender: NSMenuItem) { showPopover(view: .iroh) }
    @objc private func menuTransfers(_ sender: NSMenuItem) { showPopover(view: .transfers) }
    @objc private func menuActivity(_ sender: NSMenuItem) { showPopover(view: .activity) }
    @objc private func menuSettings(_ sender: NSMenuItem) { showPopover(view: .settings) }
    @objc private func menuQuit(_ sender: NSMenuItem) { NSApp.terminate(nil) }

    @objc private func menuExpand(_ sender: NSMenuItem) {
        popover.performClose(nil)
        openFullWindow()
    }

    // MARK: - Popover

    private func setupPopover() {
        popover.contentSize = NSSize(width: PopupMetrics.width, height: PopupMetrics.maxHeight)
        popover.behavior = .applicationDefined
        popover.delegate = self
    }

    func showPopover(view target: PopupViewKind? = nil, activate: Bool = true) {
        if let target { appState.view = target }
        adoptBlipNotice()
        clearSyncFolderNotification()
        if let window = visibleFullWindow {
            if activate {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            if target == .sync { Task { await appState.refreshSyncFolderOffers() } }
            return
        }
        guard let button = statusItem?.button else { return }
        if popover.isShown { return }
        releasePopoverTask?.cancel()
        if popover.contentViewController == nil {
            let root = PopupRootView().environmentObject(appState)
            popover.contentViewController = NSHostingController(rootView: root)
        }
        if target == nil, appState.busy == nil, appState.dialog == nil {
            appState.view = appState.incomingBlipID.map { appState.tab(for: $0) } ?? .iroh
        }
        // An accessory app is not active by default; without activation the
        // transient popover closes immediately after showing.
        if activate { NSApp.activate(ignoringOtherApps: true) }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if activate { popover.contentViewController?.view.window?.makeKey() }
        refreshWindowAppearance()
        appState.popoverVisible = true
        appState.checkForAppUpdate(onOpen: true)
        if appState.view == .connections { SmbMonitor.shared.checkNow("view") }
        Task {
            async let status: Void = appState.refreshIfStale()
            if appState.view == .sync { await appState.refreshSyncFolderOffers() }
            await status
        }
    }

    private func adoptBlipNotice() {
        if let id = blipNotice.hideForInline() {
            appState.incomingBlipID = id
            appState.incomingBlipDetails = false
        }
    }

    func popoverDidClose(_ notification: Notification) {
        appState.popoverVisible = false
        appState.cancelLeftoverReview()
        outsidePress = nil
        releasePopoverTask?.cancel()
        releasePopoverTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, !self.popover.isShown, NSApp.modalWindow == nil else { return }
            self.popover.contentViewController = nil
        }
    }

    // MARK: - Popover dismissal

    /// A mouse-down in Finder may be the start of a drag into the popover.
    /// Dismiss only after a matching outside click, once movement is known.
    private func installPopoverDismissMonitors() {
        let clickEvents: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                                  .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                                  .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: clickEvents, handler: { [weak self] event in
            self?.observePopoverClick(event, isLocal: false)
        }) { eventMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: clickEvents.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if (event.window === self.popover.contentViewController?.view.window || event.window === self.fullWindow ||
                    event.window is NSSavePanel || event.window?.sheetParent is NSSavePanel),
                   let editor = event.window?.firstResponder as? NSTextView, editor.isFieldEditor,
                   let action = Self.textEditAction(for: event), NSApp.sendAction(action, to: editor, from: nil) {
                    return nil
                }
                if event.keyCode == 53, self.popover.isShown, NSApp.modalWindow == nil,
                   event.window === self.popover.contentViewController?.view.window {
                    self.popover.performClose(nil)
                    return nil
                }
            } else {
                self.observePopoverClick(event, isLocal: true)
            }
            return event
        }) { eventMonitors.append(monitor) }
    }

    static func textEditAction(for event: NSEvent) -> Selector? {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers == .command else { return nil }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": return #selector(NSText.selectAll(_:))
        case "x": return #selector(NSText.cut(_:))
        case "c": return #selector(NSText.copy(_:))
        case "v": return #selector(NSText.paste(_:))
        default: return nil
        }
    }

    private func observePopoverClick(_ event: NSEvent, isLocal: Bool) {
        guard popover.isShown, NSApp.modalWindow == nil else { outsidePress = nil; return }
        let point = NSEvent.mouseLocation
        let inside = isLocal && (event.window === popover.contentViewController?.view.window ||
                                event.window === statusItem?.button?.window)
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            outsidePress = inside ? nil : (point, event.buttonNumber, false)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if let press = outsidePress, press.button == event.buttonNumber,
               hypot(point.x - press.point.x, point.y - press.point.y) >= 6 {
                outsidePress?.dragged = true
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let press = outsidePress, press.button == event.buttonNumber else { return }
            outsidePress = nil
            if !inside, !press.dragged, hypot(point.x - press.point.x, point.y - press.point.y) < 6 {
                popover.performClose(nil)
            }
        default: break
        }
    }

    // MARK: - Full window

    private func openFullWindow() {
        adoptBlipNotice()
        clearSyncFolderNotification()
        if popover.isShown { popover.performClose(nil) }
        if fullWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "myDrive"
            window.isReleasedWhenClosed = false
            window.center()
            let root = PopupRootView(fullWindow: true).environmentObject(appState)
            window.contentView = NSHostingView(rootView: root)
            fullWindow = window
        }
        refreshWindowAppearance()
        fullWindow?.makeKeyAndOrderFront(nil)
        appState.checkForAppUpdate(onOpen: true)
        if appState.view == .connections { SmbMonitor.shared.checkNow("view") }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - System notifications

    private func clearSyncFolderNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [syncFolderNoticeID])
        center.removeDeliveredNotifications(withIdentifiers: [syncFolderNoticeID])
    }

    private func showSyncFolderNotification(for added: [SyncthingFolderOffer]) {
        if appState.syncFolderOffers.isEmpty { clearSyncFolderNotification() }
        guard !added.isEmpty, !isReviewingSyncOffers, !requestingSyncNotificationPermission else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                guard !requestingSyncNotificationPermission, !isReviewingSyncOffers else { return }
                requestingSyncNotificationPermission = true
                defer { requestingSyncNotificationPermission = false }
                guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
            } else if settings.authorizationStatus != .authorized && settings.authorizationStatus != .provisional {
                return
            }
            guard !isReviewingSyncOffers, !appState.syncFolderOffers.isEmpty else { return }
            let content = UNMutableNotificationContent()
            if added.count == 1, let offer = added.first, appState.syncFolderOffers.contains(offer) {
                content.title = "Syncthing folder offer"
                content.body = "\(offer.displayName) · \(appState.offeringDeviceName(offer))"
            } else {
                content.title = "Incoming Syncthing folders"
                content.body = "Review folder offers in myDrive."
            }
            try? await center.add(UNNotificationRequest(identifier: syncFolderNoticeID, content: content, trigger: nil))
        }
    }

    nonisolated private static let pairingNoticeID = "mydrive-iroh-pairing"

    private var shownPairRequestIDs = Set<String>()

    private func updateIrohPairingNotification() {
        let requests = appState.iroh.irohPairRequests.filter(\.incoming)
        let ids = Set(requests.map(\.id))
        let hasNewRequest = !ids.subtracting(shownPairRequestIDs).isEmpty
        shownPairRequestIDs = ids
        updateStatusTooltip()
        let center = UNUserNotificationCenter.current()
        if ids.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: [Self.pairingNoticeID])
            center.removeDeliveredNotifications(withIdentifiers: [Self.pairingNoticeID])
            return
        }
        guard hasNewRequest, !isReviewingIrohRequests else { return }
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional,
                  shownPairRequestIDs == ids, !isReviewingIrohRequests else { return }
            let content = UNMutableNotificationContent()
            content.title = "Iroh pairing request"
            content.body = "Review in myDrive."
            try? await center.add(UNNotificationRequest(identifier: Self.pairingNoticeID, content: content, trigger: nil))
        }
    }

    private var isReviewingIrohRequests: Bool {
        appState.view == .iroh && (popover.isShown || visibleFullWindow != nil)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        switch response.notification.request.identifier {
        case syncFolderNoticeID: await MainActor.run { self.showPopover(view: .sync) }
        case Self.pairingNoticeID: await MainActor.run { self.showPopover(view: .iroh) }
        default: break
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        if notification.request.identifier == Self.pairingNoticeID {
            return await MainActor.run { self.isReviewingIrohRequests ? [] : [.banner, .list] }
        }
        guard notification.request.identifier == syncFolderNoticeID else { return [] }
        return await MainActor.run { self.isReviewingSyncOffers ? [] : [.banner, .list] }
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            guard let self, let window = notification.object as? NSWindow, window === self.fullWindow else { return }
            self.fullWindow = nil
        }
        NotificationCenter.default.addObserver(forName: .myDriveBlipNoticeResolved, object: nil, queue: .main) { [weak self] notification in
            guard let id = notification.object as? String else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.blipNotice.resolveNotice(id)
                if self.appState.incomingBlipID == id {
                    self.appState.incomingBlipID = nil
                    self.appState.incomingBlipDetails = false
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .myDriveIncomingBlip, object: nil, queue: .main) { [weak self] notification in
            guard let id = notification.object as? String else { return }
            Task { @MainActor [weak self] in
                guard let self, self.blipNotice.canShow(id) else { return }
                let mainVisible = self.popover.isShown || self.visibleFullWindow != nil
                if mainVisible {
                    _ = self.blipNotice.hideForInline()
                    if self.appState.incomingBlipID != id { self.appState.incomingBlipDetails = false }
                    self.appState.incomingBlipID = id
                } else {
                    self.blipNotice.show(id)
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            guard let self, self.popover.isShown, self.appState.dialog == nil,
                  let window = notification.object as? NSWindow,
                  window !== self.popover.contentViewController?.view.window,
                  window !== self.statusItem?.button?.window else { return }
            self.popover.performClose(nil)
        }
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            guard let self, let window = notification.object as? NSWindow, window === self.fullWindow else { return }
            self.appState.cancelLeftoverReview()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: NSApp, queue: .main) { [weak self] _ in
            guard let self, self.popover.isShown, NSApp.modalWindow == nil,
                  NSEvent.pressedMouseButtons == 0, self.outsidePress == nil else { return }
            self.popover.performClose(nil)
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        // AppKit renders the same template for each menu bar's appearance.
        // Invalidate the button when the system reconfigures its display hosts.
        workspaceCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil,
                                    queue: .main) { [weak self] _ in self?.statusItem?.button?.needsDisplay = true }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: NSApp, queue: .main) { [weak self] _ in
            self?.statusItem?.button?.needsDisplay = true
        }
        workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                    queue: .main) { [weak self] _ in
            SmbMonitor.shared.checkNow("wake")
            self?.appState.tick()
        }
        workspaceCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil,
                                    queue: .main) { _ in SmbMonitor.shared.checkNow() }
        workspaceCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil,
                                    queue: .main) { _ in SmbMonitor.shared.checkNow() }
        DistributedNotificationCenter.default().addObserver(
            forName: .myDriveShow, object: nil, queue: .main) { [weak self] _ in
            self?.showPopover()
        }
        NotificationCenter.default.addObserver(forName: .myDriveExpand, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.popover.performClose(nil)
            self?.openFullWindow()
        }
        NotificationCenter.default.addObserver(forName: .myDriveCompact, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.fullWindow?.performClose(nil)
            self?.showPopover()
        }
        NotificationCenter.default.addObserver(forName: .myDriveAppearance, object: nil,
                                               queue: .main) { [weak self] _ in
            self?.refreshWindowAppearance()
        }
    }
}

/// Second-launch activation: a pid lock file plus a distributed notification.
enum SingleInstance {
    static var lockPath = Paths.dataDir.appendingPathComponent("instance.lock").path
    private static var holding = false

    static func install(activate: @escaping () -> Void) {
        if FileManager.default.fileExists(atPath: lockPath) {
            let contents = (try? String(contentsOfFile: lockPath, encoding: .utf8)) ?? ""
            if let pid = Int32(contents.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0 {
                // An existing copy is running; ask it to come forward, then exit.
                DistributedNotificationCenter.default()
                    .postNotificationName(.myDriveShow, object: nil, userInfo: nil,
                                          deliverImmediately: true)
                exit(0)
            }
            try? FileManager.default.removeItem(atPath: lockPath)
        }
        let created = FileManager.default.createFile(
            atPath: lockPath,
            contents: "\(getpid())\n".data(using: .utf8),
            attributes: [.posixPermissions: 0o644])
        holding = created
        if !created {
            // Another process created the lock first; let it win.
            DistributedNotificationCenter.default()
                .postNotificationName(.myDriveShow, object: nil, userInfo: nil,
                                      deliverImmediately: true)
            exit(0)
        }
        _ = activate
    }

    static func release() {
        if holding { try? FileManager.default.removeItem(atPath: lockPath) }
    }
}

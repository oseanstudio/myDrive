import Foundation

struct FolderPeer: Identifiable {
    let id: String
    let name: String
    let state: String
}

enum FolderFlow {
    static func route(_ mode: String, peers: String, compact: Bool = false) -> String {
        let prefix = compact ? "" : "This device "
        switch mode {
        case "sendonly": return prefix + "→ " + peers
        case "receiveonly", "receiveencrypted": return prefix + "← " + peers
        case "sendreceive": return prefix + "↔ " + peers
        default: return peers
        }
    }

    static func modeLabel(_ mode: String) -> String {
        switch mode {
        case "sendonly": return "Send only on this device"
        case "receiveonly", "receiveencrypted": return "Receive only on this device"
        case "sendreceive": return "Two-way on this device"
        default: return "Sync mode unavailable"
        }
    }
}

extension Snapshot {
    func peers(for folder: SyncthingFolder) -> [FolderPeer] {
        let known = Dictionary(devices.map { ($0.deviceID, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(folder.deviceIDs).sorted().compactMap { id in
            if let device = known[id] {
                guard !device.isLocal else { return nil }
                return FolderPeer(id: id, name: device.displayName,
                                  state: device.paused ? "Paused" : device.connected ? "Connected" : "Offline")
            }
            return FolderPeer(id: id, name: String(id.prefix(7)), state: "Unavailable")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func peerCaption(for folder: SyncthingFolder, compact: Bool = false) -> String {
        let shared = peers(for: folder)
        if shared.isEmpty { return folder.deviceCount > 1 ? "Shared devices unavailable" : "Not shared with another device" }
        let names = shared.map { $0.name + ($0.state == "Connected" ? "" : " (" + $0.state.lowercased() + ")") }
        return FolderFlow.route(folder.type, peers: names.joined(separator: ", "), compact: compact)
    }
}

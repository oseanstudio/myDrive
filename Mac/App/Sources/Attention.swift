// Derives the "needs attention" list with one-click fixes from live state:
// Syncthing folder errors (with their real error text), device availability,
// SMB mounts, and pending fix requests from other devices.
import Foundation

enum FixKind: Equatable {
    case retrySnapshot
    case rescan(String)              // folder id
    case relocate(String)            // folder id
    case resume(String)              // folder id
    case showErrors(String)          // folder id
    case showPending(String)         // folder id
    case showAlternatives(String)    // folder id
    case deleteLeftovers(String)     // folder id: remove dirs a peer deleted
    case requestFix(String)          // folder id: open the request dialog
    case acceptFix(String, String)   // request id, folder id
    case declineFix(String, String)  // request id, folder id
    case remount(String)             // mount path
    case forceRemount(String)        // mount path
    case applyDSDontWriteStores
    case applyDirCacheFix
    case connectionSettings
    case refreshMounts
}

enum AttentionSeverity: Int {
    case error = 0, warning = 1, info = 2
}

struct AttentionFix: Identifiable {
    let label: String
    let kind: FixKind
    var id: String { label + String(describing: kind) }
}

struct AttentionItem: Identifiable {
    let id: String
    let severity: AttentionSeverity
    let title: String
    let detail: String
    let fixes: [AttentionFix]
    var folderID: String? = nil
}

/// One incoming fix request bundled with the local folder it belongs to.
struct IncomingFixRequest: Identifiable, Equatable {
    let pending: PendingFixRequest
    let folderId: String
    let folderLabel: String
    let folderPath: String
    var id: String { pending.request.id }
    var fromOthers: Bool { pending.request.requesterDeviceId != AttentionCenter.myDeviceId }
}

/// Classifies Syncthing folder-error text into a plain-language summary with
/// the fixes that apply to it.
enum ErrorClass: Equatable {
    case leftoverFolders   // deleted on a peer, still non-empty locally
    case diskFull
    case permissions
    case tooManyOpenFiles
    case pathMissing
    case peerConnection
    case other

    init(errorText: String) {
        let lower = errorText.lowercased()
        if lower.contains("directory has been deleted on a remote device but is not empty") {
            self = .leftoverFolders
        } else if lower.contains("no space left") || lower.contains("disk full") {
            self = .diskFull
        } else if lower.contains("permission denied") || lower.contains("operation not permitted") {
            self = .permissions
        } else if lower.contains("too many open files") {
            self = .tooManyOpenFiles
        } else if lower.contains("folder path missing") || lower.contains("folder marker missing") || lower.contains("no such file or directory") {
            self = .pathMissing
        } else if lower.contains("timeout") || lower.contains("connection")
            || lower.contains("index") || lower.contains("beacon") {
            self = .peerConnection
        } else {
            self = .other
        }
    }

    var summary: String {
        switch self {
        case .leftoverFolders: return "Leftover folders from a remote deletion."
        case .diskFull: return "Disk full. Free some space."
        case .permissions: return "Access denied. Check folder permissions."
        case .tooManyOpenFiles: return "Too many open files."
        case .pathMissing: return "Folder missing. Check its location or drive."
        case .peerConnection: return "The other device did not respond."
        case .other: return "Syncthing reported a folder error."
        }
    }
}

enum LeftoverFolders {
    static func paths(in issues: [IssueItem]) -> [String] {
        let candidates = Set(issues.filter {
            ErrorClass(errorText: $0.message) == .leftoverFolders && components($0.path) != nil
        }.map(\.path))
        return candidates.sorted().filter { path in
            !path.indices.contains { index in
                path[index] == "/" && candidates.contains(String(path[..<index]))
            }
        }
    }

    private static func components(_ path: String) -> [String]? {
        let parts = path.components(separatedBy: "/")
        let invalid = ["", ".", "..", ".stfolder", ".stversions"]
        guard path.rangeOfCharacter(from: .controlCharacters) == nil, !path.contains("\\"),
              parts.allSatisfy({ !invalid.contains($0.lowercased()) }) else { return nil }
        return parts
    }

    static func trash(_ path: String, under folder: String) throws -> Bool {
        let absolute = (folder as NSString).expandingTildeInPath
        guard absolute.hasPrefix("/"), let parts = components(path) else {
            throw CoreError(message: "Invalid leftover folder path.")
        }
        let root = URL(fileURLWithPath: absolute).standardizedFileURL
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw CoreError(message: "The sync folder is unavailable.")
        }
        var location = root.resolvingSymlinksInPath()
        do {
            for part in parts {
                location.appendPathComponent(part, isDirectory: false)
                let values = try location.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw CoreError(message: "A leftover path is no longer a regular folder.")
                }
            }
            try FileManager.default.trashItem(at: location, resultingItemURL: nil)
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return false
        }
    }
}

enum AttentionCenter {
    static var myDeviceId = ""

    static func folderItem(_ folder: SyncthingFolder, issues: [IssueItem], includeDetails: Bool = true) -> AttentionItem {
        let issue: ErrorClass
        if folder.canRelocate {
            issue = .pathMissing
        } else if issues.contains(where: { ErrorClass(errorText: $0.message) == .leftoverFolders }) {
            issue = .leftoverFolders
        } else {
            issue = ErrorClass(errorText: issues.first?.message ?? folder.error ?? "")
        }
        let rescan = AttentionFix(label: "Rescan", kind: .rescan(folder.id))
        let locate = AttentionFix(label: "Locate folder…", kind: .relocate(folder.id))
        let ask = AttentionFix(label: "Ask device…", kind: .requestFix(folder.id))
        var fixes: [AttentionFix] = []
        if folder.paused {
            fixes.append(AttentionFix(label: "Resume", kind: .resume(folder.id)))
        } else {
            if issue == .leftoverFolders {
                fixes.append(AttentionFix(label: "Trash leftovers…", kind: .deleteLeftovers(folder.id)))
            } else if issue == .pathMissing, !folder.path.isEmpty {
                fixes.append(locate)
            } else if issue == .peerConnection {
                fixes.append(ask)
            }
            fixes.append(rescan)
        }
        if includeDetails { fixes.append(AttentionFix(label: "Details", kind: .showErrors(folder.id))) }
        if !fixes.contains(where: { $0.kind == ask.kind }) { fixes.append(ask) }
        if !folder.path.isEmpty, !fixes.contains(where: { $0.kind == locate.kind }) { fixes.append(locate) }
        return AttentionItem(id: "folder-error-\(folder.id)", severity: .error, title: folder.displayName,
                             detail: issue.summary, fixes: fixes, folderID: folder.id)
    }

    static func derive(snapshot: Snapshot?, snapshotError: String?,
                       mounts: [SmbMount],
                       folderErrors: [String: [IssueItem]],
                       incoming: [IncomingFixRequest]) -> [AttentionItem] {
        var items: [AttentionItem] = []

        for request in incoming where !request.pending.isAnswered {
            let kind = FixKindRemote.safe(request.pending.request.fix)
            guard kind != nil else { continue } // non-safe requests never surface
            items.append(AttentionItem(
                id: "incoming-\(request.id)",
                severity: .warning,
                title: "\(request.pending.request.requesterName) requests a fix for \(request.folderLabel)",
                detail: "\(kind!.title): \(kind!.effect)",
                fixes: [AttentionFix(label: "Accept", kind: .acceptFix(request.id, request.folderId)),
                        AttentionFix(label: "Decline", kind: .declineFix(request.id, request.folderId))]
            ))
        }

        if let snapshotError {
            items.append(AttentionItem(
                id: "snapshot",
                severity: .error,
                title: "Syncthing unavailable",
                detail: snapshotError,
                fixes: [AttentionFix(label: "Retry", kind: .retrySnapshot),
                        AttentionFix(label: "Connection…", kind: .connectionSettings)]
            ))
        } else if let snapshot {
            let errorFolders = snapshot.folders.filter(\.hasError)
            items += errorFolders.sorted(by: { $0.displayName < $1.displayName })
                .map { folderItem($0, issues: folderErrors[$0.id] ?? []) }

            let pending = snapshot.folders.filter { !$0.paused && !$0.hasError && $0.status.needFiles > 0 }
            for folder in pending.sorted(by: { $0.status.needFiles > $1.status.needFiles }).prefix(3) {
                items.append(AttentionItem(
                    id: "pending-\(folder.id)",
                    severity: .warning,
                    title: "\(folder.displayName) is waiting for \(folder.status.needFiles) files",
                    detail: "Files resume automatically when a device with the content is connected.",
                    fixes: [AttentionFix(label: "Pending files", kind: .showPending(folder.id)),
                            AttentionFix(label: "Rescan", kind: .rescan(folder.id))]
                ))
            }

            let paused = snapshot.folders.filter(\.paused)
            if snapshot.folders.count > 1 && paused.count == snapshot.folders.count {
                items.append(AttentionItem(
                    id: "paused-all",
                    severity: .warning,
                    title: "Sync is paused",
                    detail: "All folders are paused on this computer.",
                    fixes: paused.prefix(5).map {
                        AttentionFix(label: "Resume \($0.displayName)", kind: .resume($0.id))
                    }
                ))
            }

            let remoteDevices = snapshot.devices.filter { !$0.isLocal && !$0.paused }
            let anyConnected = remoteDevices.contains(where: \.connected)
            let waitingForPeers = snapshot.folders.contains {
                !$0.paused && !$0.hasError && $0.status.needBytes > 0
            }
            if !remoteDevices.isEmpty && !anyConnected && waitingForPeers {
                items.append(AttentionItem(
                    id: "offline",
                    severity: .info,
                    title: "Working offline",
                    detail: "No other device is connected. Pending files start as soon as one comes online.",
                    fixes: []
                ))
            }
        }

        let broken = mounts.filter { $0.health == .unavailable }
        for mount in broken {
            items.append(AttentionItem(
                id: "mount-\(mount.path)",
                severity: .error,
                title: "\(mount.displayName) is unavailable",
                detail: "\(mount.remoteDescription) did not respond. Files on it cannot open right now.",
                fixes: [AttentionFix(label: "Remount", kind: .remount(mount.path)),
                        AttentionFix(label: "Force remount", kind: .forceRemount(mount.path))]
            ))
        }

        return items.sorted { $0.severity.rawValue < $1.severity.rawValue }
    }
}

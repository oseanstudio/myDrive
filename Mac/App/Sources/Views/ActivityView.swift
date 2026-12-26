// Activity view: the live recent-updates feed from Syncthing events plus the
// local operation history (both persisted, newest first, capped at 200).
import Foundation
import SwiftUI

struct ActivityView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(spacing: 6) {
            BlipRecentActivityView(receiver: app.selectedReceiver).id(app.transferTab)
            sectionLabel("Recent updates")
            if app.updates.isEmpty {
                Text("Updates appear here as folders sync and devices connect.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(app.updates.prefix(30)) { update in
                    HStack(spacing: 6) {
                        Image(systemName: symbol(for: update.kind))
                            .font(.system(size: 11))
                            .foregroundStyle(update.kind == "error" ? Color.red : Color.secondary)
                            .frame(width: 16)
                        Text(update.text)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(update.text)
                        Spacer(minLength: 4)
                        Text(Format.relative(update.time))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 30)
                }
            }
            Divider()
            sectionLabel("Activity")
            if app.activity.isEmpty {
                Text("Your activity will appear here when you connect or transfer a file.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(app.activity.prefix(50)) { entry in
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Image(systemName: entry.success ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(entry.success ? Color.green : Color.red)
                                .frame(width: 16)
                            Text(entry.operation)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Format.time(entry.time))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Text("\(entry.connection)  ·  \(entry.success ? entry.detail : "Failed: \(entry.detail)")")
                            .font(.system(size: 10))
                            .foregroundStyle(entry.success ? Color.secondary : Color.red)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .padding(.leading, 22)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(for kind: String) -> String {
        switch kind {
        case "file": return "doc.badge.arrow.up"
        case "device": return "desktopcomputer"
        case "folder": return "folder.badge.gearshape"
        case "error": return "exclamationmark.triangle"
        default: return "bolt"
        }
    }
}

struct BlipRecentTransfer: Identifiable {
    enum Direction: String {
        case sent = "Sent"
        case received = "Received"
    }

    let transferID: String
    let direction: Direction
    let name: String
    let peer: String
    let status: String
    let at: Int64
    var detail = ""
    var canRetry = false
    var paths: [URL] = []
    var transferFolder: URL?
    var id: String { direction.rawValue + ":" + transferID }

    init?(send: JSON) {
        let id = send.str("id")
        guard !id.isEmpty else { return nil }
        transferID = id
        direction = .sent
        name = send.str("kind") + " · " + send.str("name")
        peer = send.str("peer")
        status = send.str("status")
        at = send.int64("at")
        detail = send.str("detail")
        canRetry = send.bool("can_retry")
        paths = (send["paths"] as? [String] ?? []).compactMap { path in
            guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return URL(fileURLWithPath: path).standardizedFileURL
        }
    }

    private init(receive: BlipTransfer, roots: [URL]) {
        transferID = receive.id
        direction = .received
        let items = receive.received_items ?? []
        let names = receive.item_names ?? []
        if items.count > 1 { name = "\(items.count) items" }
        else if !names.isEmpty { name = names.joined(separator: ", ") }
        else { name = items.first?.displayName ?? "Incoming transfer" }
        peer = receive.peer
        status = "Received"
        at = receive.updated_at ?? 0
        paths = items.compactMap { BlipReceivedPath.location($0, in: receive) }
        if paths.isEmpty { transferFolder = BlipReceivedPath.transferDirectory(receive, under: roots) }
    }

    static func recent(sends: [Self], transfers: [BlipTransfer], roots: [URL]) -> [Self] {
        let received = transfers.filter { $0.direction == "Incoming" && $0.confirmed }
            .sorted { ($0.updated_at ?? 0, $0.id) > ($1.updated_at ?? 0, $1.id) }
            .prefix(40)
            .map { Self(receive: $0, roots: roots) }
        return Array((sends + received).sorted { ($0.at, $0.id) > ($1.at, $1.id) }.prefix(40))
    }
}

private struct BlipRecentActivityView: View {
    @ObservedObject var receiver: BlipReceiver

    var body: some View {
        if receiver.connected {
            let owner = receiver.recipientOwner
            BlipRecentActivityList(receiver: receiver, owner: owner).id(owner)
        }
    }
}

private struct BlipRecentActivityList: View {
    @ObservedObject var receiver: BlipReceiver
    let owner: String
    @State private var sends: [BlipRecentTransfer] = []
    @State private var failure: String?
    @State private var folderFailure: (row: String, message: String)?
    @State private var loading = false

    var body: some View {
        let rows = BlipRecentTransfer.recent(sends: sends, transfers: receiver.recentActivityTransfers,
                                             roots: receiver.receivedDirectoryRoots)
        LazyVStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Recent transfers").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { Task { await load(refreshReceives: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh recent transfers").accessibilityLabel("Refresh recent transfers")
                    .disabled(loading)
            }
            if loading { ProgressView().controlSize(.small) }
            if let failure { Text(failure).font(.system(size: 11)) }
            if !loading && failure == nil && rows.isEmpty {
                Text("No recent transfers.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(rows) { entry in
                row(entry)
            }
        }
        .controlSize(.small)
        .task { await load() }
    }

    private func row(_ entry: BlipRecentTransfer) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: entry.direction == .sent ? "arrow.up" : "arrow.down")
                    .font(.system(size: 10)).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(entry.name).font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(entry.name)
                    .accessibilityLabel("\(entry.direction.rawValue) \(entry.name)")
                Spacer(minLength: 0)
                if entry.canRetry {
                    Button("Retry") { Task { await load(retry: entry.transferID) } }.disabled(loading)
                }
            }
            Text(receiver.senderLabel(entry.peer) + " · " + entry.status)
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            if !entry.detail.isEmpty {
                Text(entry.detail).font(.system(size: 11)).lineLimit(2)
            }
            if entry.paths.count > 1 {
                DisclosureGroup("\(entry.paths.count) file paths") {
                    ForEach(Array(entry.paths.enumerated()), id: \.offset) { _, path in
                        pathRow(path, folder: path.deletingLastPathComponent(), entry: entry)
                    }
                }.font(.system(size: 11))
            } else if let path = entry.paths.first {
                pathRow(path, folder: path.deletingLastPathComponent(), entry: entry)
            } else if let folder = entry.transferFolder {
                pathRow(folder, folder: folder, entry: entry, prefix: "Transfer folder · ")
            } else {
                Text("Path unavailable").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if let folderFailure, folderFailure.row == entry.id {
                Text(folderFailure.message).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func pathRow(_ path: URL, folder: URL, entry: BlipRecentTransfer, prefix: String = "") -> some View {
        HStack(spacing: 6) {
            Text(prefix + path.path).font(.system(size: 11)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(path.path)
            Spacer(minLength: 0)
            Button("Open Folder") {
                guard receiver.recipientOwner == owner else { return }
                do {
                    if entry.direction == .received, !BlipReceivedPath.exists(folder, directory: true) {
                        throw BlipReceiverError.message("The received folder is unavailable or has moved.")
                    }
                    try BlipFileActions.openFolder(folder)
                    folderFailure = nil
                } catch { folderFailure = (entry.id, error.localizedDescription) }
            }
            .fixedSize()
            .accessibilityLabel("Open folder for " + path.lastPathComponent)
        }
    }

    private func load(retry id: String? = nil, refreshReceives: Bool = false) async {
        guard receiver.recipientOwner == owner, !loading else { return }
        loading = true
        failure = nil
        folderFailure = nil
        defer { loading = false }
        if refreshReceives { await receiver.refresh() }
        guard receiver.recipientOwner == owner, !Task.isCancelled else { return }
        do {
            if let id { _ = try await receiver.client.request("retry", ["owner": owner, "id": id]) }
            let reply = try await receiver.client.request("activity", ["owner": owner])
            guard receiver.recipientOwner == owner, !Task.isCancelled else { return }
            sends = (reply["entries"] as? [JSON] ?? []).compactMap(BlipRecentTransfer.init(send:))
        } catch {
            if receiver.recipientOwner == owner && !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

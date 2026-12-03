import SwiftUI

// Read-only details navigate inside the regular popup; no second dialog shell.
struct SyncInfoView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            SyncDetailsHeader(title: app.syncInfo?.title ?? "Folder details",
                              refreshing: app.busy != nil || app.syncInfoLoading,
                              back: app.closeSyncInfo, refresh: app.refreshSyncInfo)
            if let info = app.syncInfo, info.errors,
               let folder = app.snapshot?.folders.first(where: { $0.id == info.folderId }),
               folder.hasError || !app.errorItems.isEmpty {
                let issues = app.syncInfoLoading || app.syncInfoFailure != nil
                    ? (app.folderErrors[info.folderId] ?? []) : app.errorItems
                AttentionCard(item: AttentionCenter.folderItem(folder, issues: issues, includeDetails: false))
            } else if let info = app.syncInfo {
                HStack {
                    Text(info.label).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(info.label)
                    if info.errors { Button("Rescan") { app.rescanFolder(info.folderId) }.controlSize(.small) }
                }.disabled(app.busy != nil)
            }
            if app.syncInfoLoading {
                Text("Loading…").font(.system(size: 12)).foregroundStyle(.secondary)
            } else if let failure = app.syncInfoFailure {
                Text("Couldn’t load folder details.").font(.system(size: 11))
                    .foregroundStyle(.secondary).help(failure)
            } else if app.syncInfo?.errors == true {
                ErrorsDialog()
            } else if app.syncInfo?.action == "device_progress" {
                if app.syncDeviceProgress.isEmpty { Text("This folder has no other devices.").font(.system(size: 12)) }
                ForEach(app.syncDeviceProgress.indices, id: \.self) { index in
                    let device = app.syncDeviceProgress[index]
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.optStr("name") ?? "Device").font(.system(size: 12, weight: .semibold))
                        Text(progressCaption(device)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            } else {
                PendingDialog()
            }
        }
    }

    private func progressCaption(_ device: JSON) -> String {
        var parts = [device.str("state")]
        if let bytes = device["remaining_bytes"] as? NSNumber {
            parts.append(Format.bytes(bytes.int64Value) + " remaining")
        }
        if let percent = device["percent"] as? NSNumber {
            parts.append(percent.doubleValue.formatted(.number.precision(.fractionLength(0...1))) + "%")
        }
        return parts.joined(separator: " · ")
    }
}

struct SyncAttentionView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            SyncDetailsHeader(title: "Needs attention", refreshing: app.busy != nil || app.syncAttentionLoading,
                              back: { app.view = .sync }, refresh: { app.refreshSyncAttention() })
            if app.syncAttentionLoading, app.busy == nil {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
                    .accessibilityLabel("Checking folder errors")
            }
            if let failure = app.snapshotError {
                AttentionCard(item: AttentionItem(id: "snapshot", severity: .error, title: "Syncthing unavailable",
                    detail: "Check the connection.", fixes: [
                        AttentionFix(label: "Retry", kind: .retrySnapshot),
                        AttentionFix(label: "Connection…", kind: .connectionSettings)
                    ]))
                    .help(failure)
            } else {
                if let failure = app.syncAttentionFailure {
                    Text("Some error details are unavailable.").font(.system(size: 11))
                        .foregroundStyle(.secondary).help(failure)
                }
                if app.foldersNeedingAttention.isEmpty && !app.syncAttentionLoading && app.busy == nil {
                    Text("No folders need attention.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                ForEach(app.foldersNeedingAttention) { folder in
                    AttentionCard(item: app.syncAttentionItem(for: folder))
                }
            }
        }
    }
}

private struct SyncDetailsHeader: View {
    let title: String
    let refreshing: Bool
    let back: () -> Void
    let refresh: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: back) {
                Image(systemName: "chevron.left").font(.system(size: 12)).frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).accessibilityLabel("Back")
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 4)
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise").font(.system(size: 12)).frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).disabled(refreshing).accessibilityLabel("Refresh \(title)")
        }
    }
}

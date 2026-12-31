import SwiftUI
import AppKit
import SweepCore

@MainActor
@Observable
final class DuplicatesModel {
    private(set) var groups: [DuplicateGroup] = []
    private(set) var scanning = false
    private(set) var removing = false
    private(set) var hasScanned = false
    private(set) var progressText = ""
    private(set) var statusMessage: String?
    private(set) var selection: Set<String> = []
    var minSizeMB = 10

    private var scanTask: Task<Void, Never>?

    func scan(model: AppModel) {
        guard !scanning, !removing else { return }
        scanning = true
        groups = []
        selection = []
        statusMessage = nil
        progressText = "Listing files…"
        model.checkFullDiskAccess()
        let policy = model.policy
        let whitelist = model.settings.whitelist
        let minSize = Int64(minSizeMB) * 1_000_000
        let references = model.fullDiskAccess

        scanTask = Task {
            let found = await DuplicateFinder.find(
                root: policy.home, minSize: minSize, policy: policy, whitelist: whitelist, includeReferences: references
            ) { progress in
                Task { @MainActor in
                    guard self.scanning else { return }
                    switch progress {
                    case .listing(let files): self.progressText = "Listing files… \(files.formatted())"
                    case .comparing(let done, let total): self.progressText = "Comparing contents… \(done) of \(total)"
                    }
                }
            }
            guard !Task.isCancelled else { return }
            groups = found
            hasScanned = true
            scanning = false
        }
    }

    func cancel() {
        scanTask?.cancel()
        scanning = false
    }

    /// One copy always stays, so the last one left cannot be selected.
    func canSelect(_ file: DuplicateFile, in group: DuplicateGroup) -> Bool {
        guard file.removable else { return false }
        return selection.contains(file.id) || group.files.contains { $0.id != file.id && !selection.contains($0.id) }
    }

    func toggle(_ file: DuplicateFile, in group: DuplicateGroup) {
        if selection.remove(file.id) == nil, canSelect(file, in: group) { selection.insert(file.id) }
    }

    func selectExtras(of group: DuplicateGroup) {
        selection.subtract(group.files.map(\.id))
        selection.formUnion(group.extras.map(\.id))
    }

    func clearSelection() { selection = [] }

    var selectedSavings: Int64 {
        groups.reduce(0) { $0 + $1.savings(removing: selection).values.reduce(0, +) }
    }

    func moveToTrash(model: AppModel) {
        guard !selection.isEmpty, !removing, !scanning else { return }
        removing = true
        let groups = groups
        let selection = selection
        Task {
            // Checked again right before anything moves; see `approved`.
            let items = await Task.detached { () -> [ScanItem] in
                groups.flatMap { group -> [ScanItem] in
                    let files = DuplicateFinder.approved(selection: selection, in: group)
                    let savings = group.savings(removing: Set(files.map(\.id)))
                    return files.map { file in
                        ScanItem(
                            ruleID: "duplicates", category: .largeFiles, url: file.url,
                            displayName: file.url.lastPathComponent, detail: "Duplicate file",
                            size: savings[file.id] ?? 0, fileCount: 1, newestModification: nil,
                            tier: .explicitOnly, domain: .user, identity: file.identity
                        )
                    }
                }
            }.value
            let cleaner = Cleaner(policy: model.policy, whitelist: model.settings.whitelist)
            let session = await cleaner.clean(items: items, source: .largeFiles, permanentDelete: false)
            await model.history.add(session)
            await model.refreshHistorySummary()
            model.refreshDisk()

            let removed = Set(session.items.map(\.originalPath))
            self.groups = groups.compactMap { $0.removing(removed) }
            self.selection = []
            let kept = selection.count - removed.count
            self.statusMessage = "Moved \(removed.count) \(removed.count == 1 ? "copy" : "copies") to the Trash · \(session.totalFreed.sweepBytes)."
                + (kept > 0 ? " Kept \(kept) that changed or are in use." : "")
            self.removing = false
        }
    }
}

struct DuplicatesView: View {
    @Environment(AppModel.self) private var model
    private var duplicates: DuplicatesModel { model.duplicates }

    var body: some View {
        VStack(spacing: 14) {
            header
            if let status = duplicates.statusMessage {
                StatusPill(text: status, color: Theme.mint)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if duplicates.scanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(duplicates.progressText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if duplicates.groups.isEmpty {
                SweepEmptyState(
                    symbol: "doc.on.doc",
                    title: duplicates.hasScanned ? "No duplicates found" : "Find identical files",
                    message: duplicates.hasScanned
                        ? "No two files of this size in your home folder have the same contents."
                        : "Compares the contents of files in your home folder. Copies in Documents, Desktop, Pictures, Movies and Music are never offered for removal."
                )
            } else {
                list
                footer
            }
        }
        .padding(24)
    }

    private var header: some View {
        @Bindable var duplicates = model.duplicates
        return HStack {
            SectionHeader(title: "Duplicates", subtitle: "Files with exactly the same contents. One copy always stays.")
            Spacer()
            Picker("Min size", selection: $duplicates.minSizeMB) {
                Text("1 MB").tag(1)
                Text("10 MB").tag(10)
                Text("100 MB").tag(100)
            }
            .frame(width: 150)
            .disabled(duplicates.scanning)
            if duplicates.scanning {
                Button("Stop") { duplicates.cancel() }
                    .buttonStyle(SecondaryButtonStyle())
            } else {
                Button { duplicates.scan(model: model) } label: { Label("Scan", systemImage: "magnifyingglass") }
                    .buttonStyle(HeroButtonStyle())
                    .disabled(duplicates.removing)
            }
        }
    }

    private var list: some View {
        List {
            ForEach(duplicates.groups) { group in
                Section {
                    ForEach(group.files) { row($0, in: group) }
                } header: {
                    HStack {
                        Text("\(group.files.count) copies of \(group.fileSize.sweepBytes)")
                        Spacer()
                        Text(group.reclaimable > 0 ? "\(group.reclaimable.sweepBytes) to gain" : "Storage already shared")
                        Button("Select extras") { duplicates.selectExtras(of: group) }
                            .controlSize(.small)
                            .disabled(group.extras.isEmpty || duplicates.removing)
                            .help("Selects every copy except the first one listed.")
                    }
                }
            }
        }
        .listStyle(.inset)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous))
    }

    private func row(_ file: DuplicateFile, in group: DuplicateGroup) -> some View {
        HStack(spacing: 10) {
            Toggle(file.url.lastPathComponent, isOn: Binding(
                get: { duplicates.selection.contains(file.id) },
                set: { _ in duplicates.toggle(file, in: group) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(!duplicates.canSelect(file, in: group) || duplicates.removing)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.url.lastPathComponent)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text((file.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.url.path)
            }
            Spacer()
            if !file.removable {
                StatusPill(text: "Protected", color: Theme.azure)
            } else if group.sharesStorage(file) {
                StatusPill(text: "Shares storage", color: Theme.violet)
                    .help("A Finder copy that takes no extra space. Deleting it frees nothing while the other copy stays.")
            }
            Text(file.created.map { "created \($0.sweepRelative)" } ?? "")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
        }
        .contextMenu {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            Button("Open") { NSWorkspace.shared.open(file.url) }
        }
    }

    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(duplicates.groups.count == 1 ? "1 set of duplicates" : "\(duplicates.groups.count) sets of duplicates")
                Text("Check where each copy lives: a project, an app or an AI model may need its own.")
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            Spacer()
            Button("Clear") { duplicates.clearSelection() }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(duplicates.selection.isEmpty)
            Button { duplicates.moveToTrash(model: model) } label: {
                Label(duplicates.selection.isEmpty ? "Select copies to remove"
                        : "Move \(duplicates.selection.count) to Trash · \(duplicates.selectedSavings.sweepBytes)",
                      systemImage: "trash")
            }
            .buttonStyle(HeroButtonStyle())
            .disabled(duplicates.selection.isEmpty || duplicates.removing)
        }
    }
}

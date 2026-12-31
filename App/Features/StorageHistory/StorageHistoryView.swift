import SwiftUI
import AppKit
import Charts
import SweepCore

@MainActor
@Observable
final class StorageHistoryModel {
    enum Period: Int, CaseIterable, Identifiable {
        case day = 1, week = 7, month = 30
        var id: Int { rawValue }
        var label: String {
            switch self {
            case .day: "Day"
            case .week: "Week"
            case .month: "Month"
            }
        }
    }

    private(set) var snapshots: [StorageSnapshot] = []
    private(set) var measuring = false
    private(set) var comparison: StorageComparison?
    /// The week's biggest growth, when it is big enough for the Dashboard.
    private(set) var headline: FolderChange?
    private(set) var headlineSince: Date?
    var period: Period = .week { didSet { refresh() } }

    private let store = StorageHistoryStore()
    private var loaded = false

    static let headlineThreshold: Int64 = 1_000_000_000

    func load() async {
        guard !loaded else { return }
        loaded = true
        snapshots = await store.snapshots()
        refresh()
    }

    func measure(model: AppModel, priority: TaskPriority) async {
        guard !measuring else { return }
        model.checkFullDiskAccess()
        guard model.fullDiskAccess else { return }
        measuring = true
        defer { measuring = false }
        let home = model.policy.home
        let expanding = model.settings.devFolders.map { URL(fileURLWithPath: $0) }
        let snapshot = await Task.detached(priority: priority) {
            await StorageMeter.measure(home: home, expanding: expanding)
        }.value
        guard let snapshot else { return }
        await store.add(snapshot)
        snapshots = await store.snapshots()
        refresh()
    }

    private func refresh() {
        comparison = StorageComparison(snapshots: snapshots, days: period.rawValue)
        let week = StorageComparison(snapshots: snapshots, days: Period.week.rawValue)
        headline = week?.grown.first.flatMap { $0.change >= Self.headlineThreshold ? $0 : nil }
        headlineSince = week?.from
    }

    var sinceText: String {
        headlineSince.map { "since \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""
    }

    /// Containers are named by bundle id; show the app's name when it is installed.
    static func name(for path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        if ["Containers", "Caches", "Application Support"].contains(parent), name.contains("."),
           let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
            return app.deletingPathExtension().lastPathComponent
        }
        return name
    }
}

struct StorageHistoryView: View {
    @Environment(AppModel.self) private var model
    private var storage: StorageHistoryModel { model.storage }

    var body: some View {
        VStack(spacing: 14) {
            header
            if !model.fullDiskAccess {
                SweepEmptyState(symbol: "lock.shield", title: "Full Disk Access needed",
                                message: "To see every folder's size, Sweep needs Full Disk Access. It reads sizes only, never file contents.")
                Button("Open System Settings") { model.openFullDiskAccessSettings() }
                    .buttonStyle(HeroButtonStyle())
            } else if storage.snapshots.isEmpty {
                SweepEmptyState(symbol: "chart.line.uptrend.xyaxis", title: storage.measuring ? "Measuring…" : "Nothing measured yet",
                                message: "Sweep measures your folders once a day. After the second day, this shows what is taking up more space.")
            } else {
                chart
                changes
            }
        }
        .padding(24)
        .task {
            model.checkFullDiskAccess()
            await storage.load()
        }
    }

    private var header: some View {
        @Bindable var storage = model.storage
        return HStack {
            SectionHeader(title: "What's Growing", subtitle: "Where your disk space went.")
            Spacer()
            Picker("Period", selection: $storage.period) {
                ForEach(StorageHistoryModel.Period.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            Button {
                Task { await storage.measure(model: model, priority: .userInitiated) }
            } label: {
                if storage.measuring {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Measuring…") }
                } else {
                    Label("Measure now", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(SecondaryButtonStyle())
            .disabled(storage.measuring || !model.fullDiskAccess)
            .help("Takes a minute or two. Sweep also does this by itself once a day.")
        }
    }

    private var chart: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Disk space used")
                .font(.system(size: 13, weight: .semibold))
            Chart(storage.snapshots, id: \.date) { snapshot in
                LineMark(x: .value("Date", snapshot.date), y: .value("Used", Double(snapshot.used) / 1e9))
                    .foregroundStyle(Theme.azure)
                    .interpolationMethod(.monotone)
                PointMark(x: .value("Date", snapshot.date), y: .value("Used", Double(snapshot.used) / 1e9))
                    .foregroundStyle(Theme.azure)
                    .symbolSize(20)
            }
            .chartYScale(domain: .automatic(includesZero: false))
            .chartYAxis {
                AxisMarks { value in
                    AxisGridLine()
                    AxisValueLabel { if let gb = value.as(Double.self) { Text("\(gb.formatted(.number.precision(.fractionLength(0...1)))) GB") } }
                }
            }
            .frame(height: 130)
        }
        .sweepCard()
    }

    @ViewBuilder private var changes: some View {
        if let comparison = storage.comparison {
            HStack {
                Text("Since \(comparison.from.formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(signed(comparison.usedChange) + " overall")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
            }
            if comparison.grown.isEmpty && comparison.shrunk.isEmpty {
                SweepEmptyState(symbol: "equal.circle", title: "No big changes", message: "No folder changed by more than \(StorageComparison.noise.sweepBytes).")
            } else {
                List {
                    if !comparison.grown.isEmpty {
                        Section("Grew") { ForEach(comparison.grown) { row($0) } }
                    }
                    if !comparison.shrunk.isEmpty {
                        Section("Shrank") { ForEach(comparison.shrunk) { row($0) } }
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: Theme.cardCornerRadius, style: .continuous))
            }
        } else {
            SweepEmptyState(symbol: "calendar", title: "First measurement saved",
                            message: "Come back after tomorrow's measurement to see what changed.")
        }
    }

    private func row(_ change: FolderChange) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(StorageHistoryModel.name(for: change.path))
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text((change.path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("now \(change.after.sweepBytes)")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(signed(change.change))
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(change.change > 0 ? Theme.coral : Theme.mint)
                .frame(width: 84, alignment: .trailing)
            Button("Explore") {
                model.section = .diskExplorer
                model.diskExplorer.setRoot(URL(fileURLWithPath: change.path), model: model)
            }
            .controlSize(.small)
            .accessibilityLabel("Explore \(StorageHistoryModel.name(for: change.path))")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: change.path)])
            }
        }
    }

    private func signed(_ bytes: Int64) -> String {
        (bytes < 0 ? "−" : "+") + abs(bytes).sweepBytes
    }
}

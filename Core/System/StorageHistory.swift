import Foundation

/// How big each folder was at one moment.
public struct StorageSnapshot: Codable, Sendable, Equatable {
    public let date: Date
    /// Space used on the whole disk.
    public let used: Int64
    /// Folder path → allocated bytes. Folders never contain one another, so
    /// their changes can be added up. Small ones are left out.
    public let folders: [String: Int64]

    public init(date: Date, used: Int64, folders: [String: Int64]) {
        self.date = date
        self.used = used
        self.folders = folders
    }
}

public struct FolderChange: Sendable, Identifiable, Equatable {
    public let path: String
    public let before: Int64
    public let after: Int64
    public var id: String { path }
    public var change: Int64 { after - before }
}

/// What changed between two snapshots.
public struct StorageComparison: Sendable, Equatable {
    public let from: Date
    public let to: Date
    public let usedChange: Int64
    /// Biggest growth first.
    public let grown: [FolderChange]
    /// Biggest shrink first.
    public let shrunk: [FolderChange]

    /// Changes smaller than this are everyday noise.
    public static let noise: Int64 = 50_000_000

    /// Compares the latest snapshot with the one `days` earlier, or with the
    /// oldest there is. nil until there are two to compare.
    public init?(snapshots: [StorageSnapshot], days: Int) {
        let ordered = snapshots.sorted { $0.date < $1.date }
        guard ordered.count > 1, let latest = ordered.last else { return nil }
        // An hour of slack: daily snapshots are never exactly a day apart.
        let target = latest.date.addingTimeInterval(-Double(days) * 86_400 + 3600)
        let baseline = ordered.dropLast().last { $0.date <= target } ?? ordered[0]

        let changes = Set(latest.folders.keys).union(baseline.folders.keys).map {
            FolderChange(path: $0, before: baseline.folders[$0] ?? 0, after: latest.folders[$0] ?? 0)
        }.filter { abs($0.change) >= Self.noise }
        from = baseline.date
        to = latest.date
        usedChange = latest.used - baseline.used
        grown = changes.filter { $0.change > 0 }.sorted { ($0.change, $1.path) > ($1.change, $0.path) }
        shrunk = changes.filter { $0.change < 0 }.sorted { ($0.change, $0.path) < ($1.change, $1.path) }
    }
}

public enum StorageMeter {
    /// Folders smaller than this are not recorded.
    static let minimumSize: Int64 = 10_000_000

    /// Measures the disk. Reads names and sizes, never contents. nil if
    /// cancelled: a half-finished snapshot would show up as folders shrinking.
    ///
    /// Call only with Full Disk Access. Without it macOS asks the user about
    /// one protected folder after another.
    public static func measure(home: URL, expanding: [URL] = [], shared: [URL] = sharedFolders) async -> StorageSnapshot? {
        guard let disk = DiskStats.root() else { return nil }
        let folders = leaves(home: home, expanding: expanding) + shared
        let sizes = await withTaskGroup(of: (String, Int64)?.self) { group in
            var next = folders.makeIterator()
            // Few at a time: this runs behind whatever the user is doing.
            for _ in 0 ..< 4 {
                guard let folder = next.next() else { break }
                group.addTask { size(of: folder) }
            }
            var sizes: [String: Int64] = [:]
            for await result in group {
                if let (path, size) = result, size >= minimumSize { sizes[path] = size }
                guard !Task.isCancelled, let folder = next.next() else { continue }
                group.addTask { size(of: folder) }
            }
            return sizes
        }
        guard !Task.isCancelled else { return nil }
        return StorageSnapshot(date: Date(), used: disk.used, folders: sizes)
    }

    private static func size(of folder: URL) -> (String, Int64)? {
        guard !Task.isCancelled else { return nil }
        return (folder.path, DirectorySizer.stats(of: folder).size)
    }

    /// Outside the home folder: apps, Homebrew, and per-user temporary files.
    public static let sharedFolders = [
        "/Applications", "/Library", "/opt/homebrew", "/usr/local", "/private/var/folders", "/private/var/vm",
    ].map { URL(fileURLWithPath: $0) }

    /// The folders to measure: everything directly in the home folder, with
    /// the big shared parents replaced by what is inside them. "Library grew"
    /// tells nobody anything; "Docker's container grew" does.
    static func leaves(home: URL, expanding: [URL]) -> [URL] {
        let library = home.appending(path: "Library")
        let expanded = Set(([home, library] + expanding + [
            "Application Support", "Caches", "Containers", "Group Containers", "Developer",
        ].map { library.appending(path: $0) }).map(\.standardizedFileURL.path))

        var leaves: [URL] = []
        var pending = [home]
        while let parent = pending.popLast() {
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isVolumeKey]
            let children = (try? FileManager().contentsOfDirectory(at: parent, includingPropertiesForKeys: keys)) ?? []
            for child in children {
                guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isDirectory == true,
                      values.isSymbolicLink != true, values.isVolume != true else { continue }
                let url = child.standardizedFileURL
                if expanded.contains(url.path) { pending.append(url) } else { leaves.append(url) }
            }
        }
        return leaves
    }
}

/// Keeps the snapshots on this Mac, in Sweep's Application Support folder.
public actor StorageHistoryStore {
    static let keepDays = 90.0
    private let fileURL: URL
    private var cached: [StorageSnapshot]?

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Sweep/storage-history.json")
    }

    /// Oldest first.
    public func snapshots() -> [StorageSnapshot] {
        if let cached { return cached }
        let stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([StorageSnapshot].self, from: $0) }
        let snapshots = (stored ?? []).sorted { $0.date < $1.date }
        cached = snapshots
        return snapshots
    }

    public func add(_ snapshot: StorageSnapshot) {
        let cutoff = snapshot.date.addingTimeInterval(-Self.keepDays * 86_400)
        // One per day is enough: a newer one replaces any from the same day.
        let kept = snapshots().filter {
            $0.date >= cutoff && !Calendar.current.isDate($0.date, inSameDayAs: snapshot.date)
        }
        save((kept + [snapshot]).sorted { $0.date < $1.date })
    }

    public func clear() { save([]) }

    private func save(_ snapshots: [StorageSnapshot]) {
        cached = snapshots
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshots).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Sweep: failed to save storage history: \(error)")
        }
    }
}

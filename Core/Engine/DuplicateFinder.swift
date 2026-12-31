import Foundation
import CryptoKit
import Darwin

public struct DuplicateFile: Sendable, Identifiable, Equatable {
    public let url: URL
    /// Space the file takes up. Shared by every copy with the same `cloneID`.
    public let allocated: Int64
    /// APFS copies made in Finder share their storage and this number. nil when
    /// the volume has no clones.
    let cloneID: UInt64?
    public let created: Date?
    /// False in folders Sweep never deletes from (Documents, Desktop…). Those
    /// copies are shown because they prove another copy is redundant.
    public let removable: Bool
    let fingerprint: DuplicateFinder.Fingerprint
    public var id: String { url.path }
    public var identity: FileIdentity { FileIdentity(inode: fingerprint.inode, device: Int(fingerprint.device)) }
}

/// Files with exactly the same contents.
public struct DuplicateGroup: Sendable, Identifiable, Equatable {
    public let id: String
    public let fileSize: Int64
    /// The copy worth keeping first: a protected one, else the oldest.
    public let files: [DuplicateFile]

    /// Every copy that could go while keeping the first.
    public var extras: [DuplicateFile] { files.dropFirst().filter(\.removable) }
    public var reclaimable: Int64 { savings(removing: Set(extras.map(\.id))).values.reduce(0, +) }

    /// Bytes each selected copy gives back. Copies that share storage free it
    /// only when the last of them goes, so it is counted once, or not at all
    /// while one of them stays.
    public func savings(removing selection: Set<String>) -> [String: Int64] {
        var counted = Set(files.filter { !selection.contains($0.id) }.compactMap(\.cloneID))
        var savings: [String: Int64] = [:]
        for file in files where selection.contains(file.id) {
            let isShared = file.cloneID.map { !counted.insert($0).inserted } ?? false
            savings[file.id] = isShared ? 0 : file.allocated
        }
        return savings
    }

    /// The group without the given paths; nil once no duplicates are left.
    public func removing(_ paths: Set<String>) -> DuplicateGroup? {
        let left = files.filter { !paths.contains($0.id) }
        return left.count > 1 ? DuplicateGroup(id: id, fileSize: fileSize, files: left) : nil
    }

    /// Whether this copy shares its storage with another one here.
    public func sharesStorage(_ file: DuplicateFile) -> Bool {
        file.cloneID != nil && files.contains { $0.id != file.id && $0.cloneID == file.cloneID }
    }
}

/// Finds identical files by comparing contents, never names or dates alone.
public enum DuplicateFinder {
    public enum Progress: Sendable, Equatable {
        case listing(files: Int)
        case comparing(done: Int, total: Int)
    }

    /// Enough to notice that a file is not the one that was compared.
    struct Fingerprint: Sendable, Equatable {
        let inode: UInt64
        let device: Int32
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int

        init(_ info: stat) {
            inode = info.st_ino
            device = info.st_dev
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }

        static func current(of url: URL) -> Fingerprint? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return Fingerprint(info)
        }
    }

    /// Protected folders whose files count as copies but are never offered.
    static let referenceFolders = ["Documents", "Desktop", "Pictures", "Movies", "Music"]

    /// `includeReferences` needs Full Disk Access, or macOS asks for each folder.
    public static func find(
        root: URL, minSize: Int64, policy: SafetyPolicy, whitelist: [String] = [], includeReferences: Bool,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async -> [DuplicateGroup] {
        let task = Task.detached(priority: .userInitiated) { () -> [DuplicateGroup] in
            let files = list(root: root, minSize: minSize, policy: policy, whitelist: whitelist,
                             includeReferences: includeReferences, progress: progress)
            // Same size, then same ends, then same everything: each step reads
            // more, for far fewer files.
            var candidates = sharing(files.map { ($0, "\($0.fingerprint.size)") })
            candidates = sharing(await hashed(candidates, whole: false) { _, _ in })
            let total = candidates.count
            let digests = await hashed(candidates, whole: true) { done, _ in progress(.comparing(done: done, total: total)) }
            guard !Task.isCancelled else { return [] }
            return Dictionary(grouping: digests, by: \.1).compactMap { digest, matches in
                group(digest: digest, files: matches.map(\.0))
            }.sorted { ($0.reclaimable, $0.fileSize, $1.id) > ($1.reclaimable, $1.fileSize, $0.id) }
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// The selected copies that may be deleted right now. Everything is checked
    /// again here, because the comparison may be minutes old: each file must be
    /// untouched, and an untouched copy that is not selected must remain.
    public static func approved(selection: Set<String>, in group: DuplicateGroup) -> [DuplicateFile] {
        let unchanged = group.files.filter { Fingerprint.current(of: $0.url) == $0.fingerprint }
        guard unchanged.contains(where: { !selection.contains($0.id) }) else { return [] }
        return unchanged.filter { selection.contains($0.id) && $0.removable }
    }

    // MARK: - Steps

    private static func list(
        root: URL, minSize: Int64, policy: SafetyPolicy, whitelist: [String], includeReferences: Bool,
        progress: (Progress) -> Void
    ) -> [DuplicateFile] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .creationDateKey, .isVolumeKey]
        let keySet = Set(keys)
        let references = includeReferences
            ? Set(referenceFolders.map { SafetyPolicy.canonical(policy.home.appending(path: $0).path) }) : []
        let library = SafetyPolicy.canonical(policy.home.appending(path: "Library").path)
        guard let enumerator = FileManager().enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants, .skipsHiddenFiles], errorHandler: { _, _ in true }
        ) else { return [] }

        var files: [DuplicateFile] = []
        var seen = Set<String>()
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited % 512 == 0 {
                if Task.isCancelled { return [] }
                progress(.listing(files: visited))
            }
            guard let values = try? url.resourceValues(forKeys: keySet) else { continue }
            if values.isDirectory == true {
                let path = SafetyPolicy.canonical(url.path)
                let isReference = references.contains { path == $0 || path.hasPrefix($0 + "/") }
                if values.isVolume == true || path == library
                    || LargeFileScanner.pruneDirNames.contains(url.lastPathComponent)
                    || (policy.isProtected(url) && !isReference && path != library
                        && !policy.protectedExactNodes.contains(path)) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, Int64(values.fileSize ?? 0) >= max(1, minSize) else { continue }
            var info = stat()
            // Online-only files have no contents here, and reading one downloads it.
            guard lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { continue }
            let fingerprint = Fingerprint(info)
            // Hard links are one file with several names, not copies.
            guard seen.insert("\(fingerprint.device):\(fingerprint.inode)").inserted else { continue }
            files.append(DuplicateFile(
                url: url,
                allocated: Int64(info.st_blocks) * 512,
                cloneID: cloneID(of: url),
                created: values.creationDate,
                removable: !policy.isProtectedOrRedirected(url) && !SafetyPolicy.isWhitelisted(url, whitelist: whitelist),
                fingerprint: fingerprint
            ))
        }
        return files
    }

    /// Keeps the files whose key another file has too.
    private static func sharing(_ keyed: [(DuplicateFile, String)]) -> [DuplicateFile] {
        Dictionary(grouping: keyed, by: \.1).values.filter { $0.count > 1 }.flatMap { $0.map(\.0) }
    }

    private static func hashed(
        _ files: [DuplicateFile], whole: Bool, progress: (Int, Int) -> Void
    ) async -> [(DuplicateFile, String)] {
        await withTaskGroup(of: (DuplicateFile, String)?.self) { group in
            var next = files.makeIterator()
            func add() {
                guard !Task.isCancelled, let file = next.next() else { return }
                group.addTask { digest(of: file, whole: whole).map { (file, $0) } }
            }
            for _ in 0 ..< 6 { add() }
            var results: [(DuplicateFile, String)] = []
            var done = 0
            for await result in group {
                done += 1
                if let result { results.append(result) }
                progress(done, files.count)
                add()
            }
            return results
        }
    }

    private static func group(digest: String, files: [DuplicateFile]) -> DuplicateGroup? {
        guard files.count > 1, files.contains(where: \.removable) else { return nil }
        let ordered = files.sorted {
            if $0.removable != $1.removable { return !$0.removable }
            let (a, b) = ($0.created ?? .distantFuture, $1.created ?? .distantFuture)
            return a != b ? a < b : $0.url.path < $1.url.path
        }
        return DuplicateGroup(id: digest, fileSize: files[0].fingerprint.size, files: ordered)
    }

    /// SHA-256 of the contents, or of the first and last 64 KB. nil when the
    /// file cannot be read completely or is not the one that was listed.
    static func digest(of file: DuplicateFile, whole: Bool) -> String? {
        let fd = open(file.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        // Don't push the user's own files out of the disk cache.
        _ = fcntl(fd, F_NOCACHE, 1)
        func isUnchanged() -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && Fingerprint(info) == file.fingerprint && info.st_flags & UInt32(SF_DATALESS) == 0
        }
        guard isUnchanged() else { return nil }

        let size = file.fingerprint.size
        let sample: Int64 = 65_536
        let ranges = whole || size <= sample * 2 ? [0 ..< size] : [0 ..< sample, size - sample ..< size]
        var hasher = SHA256()
        // The size is part of the key: two files with equal ends can differ in length.
        withUnsafeBytes(of: size) { hasher.update(bufferPointer: $0) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        defer { buffer.deallocate() }
        for range in ranges {
            var offset = range.lowerBound
            while offset < range.upperBound {
                if Task.isCancelled { return nil }
                let count = pread(fd, buffer.baseAddress!, min(buffer.count, Int(range.upperBound - offset)), offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return nil }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0 ..< count]))
                offset += Int64(count)
            }
        }
        guard isUnchanged() else { return nil }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Equal for files that share all their storage. The more obvious "private
    /// size" is no use here: blocks held by a local Time Machine snapshot are
    /// not private, so it reads 0 for most files older than a day.
    static func cloneID(of url: URL) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = 0x8000_0000   // ATTR_CMN_RETURNED_ATTRS
        request.forkattr = 0x0000_0100     // ATTR_CMNEXT_CLONEID
        var reply = [UInt8](repeating: 0, count: 64)
        let options = UInt32(FSOPT_NOFOLLOW) | 0x20   // FSOPT_ATTR_CMN_EXTENDED
        guard getattrlist(url.path, &request, &reply, reply.count, options) == 0 else { return nil }
        // Length, the five sets of returned attributes, then the value.
        return reply.withUnsafeBytes { bytes in
            guard bytes.loadUnaligned(fromByteOffset: 20, as: UInt32.self) & 0x100 != 0 else { return nil }
            return bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self)
        }
    }
}

import Foundation
import Darwin

/// Sizes a folder tree with `getattrlistbulk`, which returns the attributes of
/// many entries per system call. Asking for a `URL`'s resource values one entry
/// at a time costs several times as much, and sizing is where a scan spends
/// nearly all of its time.
///
/// Same contract as `DirectorySizer`: symlinks are not followed, mount points
/// are not crossed, multiply-linked files count once.
enum BulkDirectoryWalk {

    private typealias Folder = (path: String, hidden: Bool)

    /// What one worker found. Multiply-linked files are kept aside by file id,
    /// since another worker may have met the same file.
    private struct Partial {
        var stats = DirectoryStats()
        var linked: [UInt64: Int64] = [:]
        var pending: [Folder] = []
        var unsupported = false

        mutating func merge(_ other: Partial) {
            stats.size += other.stats.size
            stats.fileCount += other.stats.fileCount
            stats.unreadableEntries += other.stats.unreadableEntries
            stats.containsGitMetadata = stats.containsGitMetadata || other.stats.containsGitMetadata
            stats.containsSocket = stats.containsSocket || other.stats.containsSocket
            if let date = other.stats.newestModification, date > (stats.newestModification ?? .distantPast) {
                stats.newestModification = date
            }
            linked.merge(other.linked) { current, _ in current }
            unsupported = unsupported || other.unsupported
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var total: Partial
        init(_ initial: Partial) { total = initial }
        func add(_ partial: Partial) { lock.lock(); total.merge(partial); lock.unlock() }
        var result: Partial { lock.lock(); defer { lock.unlock() }; return total }
    }

    /// Folders waiting before a tree is worth splitting across cores. Most
    /// folders never get there and stay on one thread.
    private static let splitThreshold = 48

    /// nil when the volume does not support bulk reads, or its answer cannot be
    /// parsed; the caller then falls back to the per-entry walk.
    static func stats(ofDirectory root: String, ignoringHiddenEntries: Bool) -> DirectoryStats? {
        withUnsafeCurrentTask { task in
            // Workers run outside the task, where `Task.isCancelled` is always
            // false. The handle outlives them: concurrentPerform returns first.
            nonisolated(unsafe) let task = task
            let isCancelled: @Sendable () -> Bool = { task?.isCancelled ?? false }

            var total = walk([(root, false)], splitAt: splitThreshold,
                             ignoringHiddenEntries: ignoringHiddenEntries, isCancelled: isCancelled)
            let folders = total.pending
            total.pending = []
            if !folders.isEmpty, !total.unsupported {
                let collector = Collector(total)
                DispatchQueue.concurrentPerform(iterations: folders.count) { index in
                    guard !isCancelled() else { return }
                    collector.add(walk([folders[index]], splitAt: nil,
                                       ignoringHiddenEntries: ignoringHiddenEntries, isCancelled: isCancelled))
                }
                total = collector.result
            }
            guard !total.unsupported else { return nil }
            total.stats.size += total.linked.values.reduce(0, +)
            return total.stats
        }
    }

    /// Walks `folders` to the bottom, or until `splitAt` folders are waiting,
    /// which are then returned in `pending`.
    private static func walk(
        _ folders: [Folder], splitAt: Int?, ignoringHiddenEntries: Bool, isCancelled: () -> Bool
    ) -> Partial {
        // Listing an online-only cloud folder downloads its contents. Measuring
        // must never do that, so such folders fail to open instead (EDEADLK).
        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                       IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer {
            if previousPolicy >= 0 {
                setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previousPolicy)
            }
        }

        var found = Partial()
        found.pending = folders
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
        defer { buffer.deallocate() }

        while let directory = found.pending.popLast() {
            if isCancelled() { found.pending = []; break }
            let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                // Vanished since it was listed, or online-only: nothing here to
                // count. Anything else is a hole in the measurement.
                if errno != ENOENT && errno != EDEADLK { found.stats.unreadableEntries += 1 }
                continue
            }
            defer { close(fd) }

            var request = attrlist()
            request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            request.commonattr = Attr.returned | Attr.error | Attr.name | Attr.objectType | Attr.modified | Attr.fileID
            request.dirattr = Attr.mountStatus
            request.fileattr = Attr.linkCount | Attr.allocatedSize

            while true {
                let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, 0)
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno == ENOTSUP || errno == EINVAL { found.unsupported = true; return found }
                    found.stats.unreadableEntries += 1
                    break
                }
                var offset = 0
                for _ in 0 ..< count {
                    guard offset + 4 <= buffer.count else { found.unsupported = true; return found }
                    let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length >= 24, offset + length <= buffer.count else { found.unsupported = true; return found }
                    guard let entry = Entry(UnsafeRawBufferPointer(rebasing: buffer[offset ..< offset + length])) else {
                        found.stats.unreadableEntries += 1
                        offset += length
                        continue
                    }
                    offset += length
                    add(entry, in: directory, ignoringHiddenEntries: ignoringHiddenEntries, to: &found)
                }
            }
            if let splitAt, found.pending.count >= splitAt { break }
        }
        return found
    }

    private static func add(
        _ entry: Entry, in directory: Folder, ignoringHiddenEntries: Bool, to found: inout Partial
    ) {
        if entry.name == ".git" { found.stats.containsGitMetadata = true }
        let hidden = directory.hidden || entry.name.hasPrefix(".")
        switch entry.type {
        case VDIR.rawValue:
            // Another volume mounted here is not part of this folder.
            guard !entry.isMountPoint else { return }
            found.pending.append((directory.path + "/" + entry.name, hidden))
        case VREG.rawValue:
            found.stats.fileCount += 1
            if entry.linkCount > 1 {
                found.linked[entry.fileID] = entry.allocatedSize
            } else {
                found.stats.size += entry.allocatedSize
            }
        case VSOCK.rawValue:
            found.stats.containsSocket = true
        default:
            break
        }
        if ignoringHiddenEntries, hidden || entry.type != VREG.rawValue { return }
        if let modified = entry.modified, modified > (found.stats.newestModification ?? .distantPast) {
            found.stats.newestModification = modified
        }
    }

    // MARK: - Record parsing

    /// The attribute bits, as the unsigned type `attrlist` wants. The C macros
    /// import with mixed signedness.
    private enum Attr {
        static let returned: attrgroup_t = 0x8000_0000
        static let error: attrgroup_t = 0x2000_0000
        static let name: attrgroup_t = 0x0000_0001
        static let objectType: attrgroup_t = 0x0000_0008
        static let modified: attrgroup_t = 0x0000_0400
        static let fileID: attrgroup_t = 0x0200_0000
        static let mountStatus: attrgroup_t = 0x0000_0004
        static let linkCount: attrgroup_t = 0x0000_0001
        static let allocatedSize: attrgroup_t = 0x0000_0004
    }

    /// One packed record: length, the set of attributes actually returned, then
    /// each returned attribute in bit order (the error first).
    private struct Entry {
        var name = ""
        var type: UInt32 = 0
        var modified: Date?
        var fileID: UInt64 = 0
        var isMountPoint = false
        var linkCount: UInt32 = 1
        var allocatedSize: Int64 = 0

        init?(_ record: UnsafeRawBufferPointer) {
            var cursor = 4
            func read<T: BitwiseCopyable>(_ type: T.Type) -> T? {
                guard cursor + MemoryLayout<T>.size <= record.count else { return nil }
                defer { cursor += MemoryLayout<T>.size }
                return record.loadUnaligned(fromByteOffset: cursor, as: type)
            }
            guard let returned = read(attribute_set_t.self) else { return nil }
            if returned.commonattr & Attr.error != 0 {
                guard let error = read(UInt32.self), error == 0 else { return nil }
            }
            guard returned.commonattr & Attr.name != 0 else { return nil }
            let nameField = cursor
            guard let reference = read(attrreference_t.self) else { return nil }
            let start = nameField + Int(reference.attr_dataoffset)
            let end = start + Int(reference.attr_length)
            guard start >= 0, start < end, end <= record.count else { return nil }
            name = String(decoding: record[start ..< end - 1], as: UTF8.self)   // drops the NUL

            if returned.commonattr & Attr.objectType != 0 {
                guard let value = read(UInt32.self) else { return nil }
                type = value
            }
            if returned.commonattr & Attr.modified != 0 {
                guard let value = read(timespec.self) else { return nil }
                modified = Date(timeIntervalSince1970: Double(value.tv_sec) + Double(value.tv_nsec) / 1e9)
            }
            if returned.commonattr & Attr.fileID != 0 {
                guard let value = read(UInt64.self) else { return nil }
                fileID = value
            }
            if returned.dirattr & Attr.mountStatus != 0 {
                guard let value = read(UInt32.self) else { return nil }
                isMountPoint = value & 0x1 != 0   // DIR_MNTSTATUS_MNTPT
            }
            if returned.fileattr & Attr.linkCount != 0 {
                guard let value = read(UInt32.self) else { return nil }
                linkCount = value
            }
            if returned.fileattr & Attr.allocatedSize != 0 {
                guard let value = read(Int64.self) else { return nil }
                allocatedSize = value
            }
        }
    }
}

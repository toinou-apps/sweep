import Foundation

/// What a liveness probe concluded about a path.
///
/// Three states, not two, and the distinction is load-bearing: "nothing holds
/// this open" and "I could not find out" must never collapse into the same
/// answer, because only the first one may authorize a deletion.
public enum LivenessVerdict: Sendable, Equatable {
    /// A process holds this path (or something inside it) open.
    case inUse(command: String?)
    /// Nothing holds it open. `completeProcessView` records whether the probe
    /// could see other users' processes; when false, a *root* daemon holding
    /// the file would not have been noticed.
    case idle(completeProcessView: Bool)
    /// The probe could not answer — missing tool, timeout, unreadable output.
    case unknown(reason: String)

    public var isInUse: Bool {
        if case .inUse = self { return true }
        return false
    }

    public var isConclusivelyIdle: Bool {
        if case .idle = self { return true }
        return false
    }

    public var describedBlocker: String? {
        if case .inUse(let command) = self { return command }
        return nil
    }
}

/// Which paths are currently held open. Injected so tests never shell out.
public protocol OpenHandleProbing: Sendable {
    /// Paths held open, mapped to the command holding them. `files` are matched
    /// exactly; `directories` are matched recursively (a handle on anything
    /// inside counts).
    func openPaths(files: [URL], directories: [URL]) async -> ProbeOutcome

    /// Whether the probe can observe processes belonging to other users.
    func processViewIsComplete() async -> Bool
}

public struct ProbeOutcome: Sendable {
    /// Canonical open path -> command name.
    public var openPaths: [String: String]
    /// Set when the probe could not be trusted to have answered fully.
    public var failureReason: String?

    public init(openPaths: [String: String] = [:], failureReason: String? = nil) {
        self.openPaths = openPaths
        self.failureReason = failureReason
    }
}

/// `lsof`-backed probe.
public struct LsofProbe: OpenHandleProbing {
    public static let executable = "/usr/sbin/lsof"
    public let timeout: TimeInterval

    /// Usually about a second. Files open on a network drive can each need a
    /// round trip, and a few thousand of them take 20 seconds or more.
    public init(timeout: TimeInterval = 60) {
        self.timeout = timeout
    }

    /// An unprivileged `lsof` on macOS silently omits other users' processes
    /// and still exits 0, so "no records" is ambiguous unless we first confirm
    /// we can see a process we know exists and is root-owned: launchd, pid 1.
    public func processViewIsComplete() async -> Bool {
        guard FileManager().isExecutableFile(atPath: Self.executable) else { return false }
        let result = await ProcessRunner.run(Self.executable, ["-F", "pu", "-p", "1"], timeout: timeout)
        guard result.status == 0 else { return false }
        // Field output for a root process carries a "u0" (uid 0) record.
        return result.stdout.split(separator: "\n").contains { $0 == "u0" }
    }

    public func openPaths(files: [URL], directories: [URL]) async -> ProbeOutcome {
        guard FileManager().isExecutableFile(atPath: Self.executable) else {
            return ProbeOutcome(failureReason: "lsof is not available")
        }
        // One pass over every open file, matched against the paths afterwards.
        // Asking lsof about a folder (`+D`) makes it walk the whole tree first:
        // seconds per large cache, past the time limit on the biggest ones, and
        // a probe that times out is a probe that did not check.
        // -n and -P skip the host and port lookups, -w the mount warnings.
        return await invoke(["-n", "-P", "-w", "-F", "pcn"])
    }

    private func invoke(_ arguments: [String]) async -> ProbeOutcome {
        // The C locale makes the output plain ASCII whatever the app inherited,
        // with every other byte escaped; `unescape` turns the names back.
        let result = await ProcessRunner.run(Self.executable, arguments, timeout: timeout,
                                             environment: ["LC_ALL": "C"])
        // 124 = our own timeout; >=128 = killed by a signal. Neither is an
        // answer, and treating them as "nothing is open" is how a clean tool
        // deletes a file out from under a live process.
        if result.status == ProcessRunner.timedOutStatus || result.status >= 128 {
            return ProbeOutcome(failureReason: "lsof did not finish in time")
        }
        // lsof exits 1 both for "no match" and for real errors, so the
        // distinction has to come from the output: field records mean matches,
        // anything on stderr means we cannot trust an empty result.
        if result.status != 0, result.stdout.isEmpty, !result.stderr.isEmpty {
            return ProbeOutcome(failureReason: "lsof reported: \(result.stderr)")
        }
        // Some process always has a file open, so an empty list is a probe that
        // did not work, never a sign that nothing is in use.
        guard !result.stdout.isEmpty else {
            return ProbeOutcome(failureReason: "lsof returned nothing")
        }
        return ProbeOutcome(openPaths: Self.parse(result.stdout))
    }

    /// lsof writes the bytes of accented and other non-ASCII names as `\xc3\xa9`.
    /// Left as they are, those paths match nothing and an open file looks idle.
    static func unescape(_ path: String) -> String {
        guard path.contains("\\x") else { return path }
        let source = Array(path.utf8)
        var bytes: [UInt8] = []
        var index = 0
        while index < source.count {
            if source[index] == UInt8(ascii: "\\"), index + 3 < source.count, source[index + 1] == UInt8(ascii: "x"),
               let byte = UInt8(String(decoding: source[(index + 2)...(index + 3)], as: UTF8.self), radix: 16) {
                bytes.append(byte)
                index += 4
            } else {
                bytes.append(source[index])
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Parses `-F pcn` output: one field per line, `p<pid>` / `c<command>` /
    /// `n<path>`, with the process fields preceding the files they own.
    static func parse(_ output: String) -> [String: String] {
        var open: [String: String] = [:]
        var seen = Set<Substring>()
        var command = ""
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let tag = line.first else { continue }
            let value = String(line.dropFirst())
            switch tag {
            case "c": command = value
            // Shared libraries repeat once per process; canonicalize each once.
            case "n" where value.hasPrefix("/") && seen.insert(line).inserted:
                open[SafetyPolicy.canonical(unescape(value))] = command
            default: break
            }
        }
        return open
    }
}

/// Decides whether paths are safe to delete right now.
///
/// Sweep's own history is the argument for this existing: a Figma leftover was
/// found with `figma_agent` still executing from inside it, and Homebrew and
/// browser partial downloads are routinely deleted by cleaners while the
/// transfer that owns them is still running.
public struct FileLiveness: Sendable {
    public let probe: OpenHandleProbing

    public init(probe: OpenHandleProbing = LsofProbe()) {
        self.probe = probe
    }

    /// A verdict per requested URL. Directories are probed recursively.
    public func verdicts(for urls: [URL]) async -> [String: LivenessVerdict] {
        guard !urls.isEmpty else { return [:] }
        let fm = FileManager()
        var files: [URL] = []
        var directories: [URL] = []
        var present: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            present.append(url)
            if isDirectory.boolValue { directories.append(url) } else { files.append(url) }
        }
        // A SQLite database is three files. The -shm only exists while a
        // connection is open, but a stale one survives an unclean exit, so its
        // presence proves nothing on its own — the handle check does. Probing
        // the siblings is what stops a live database being judged by its main
        // file alone.
        let probedFiles = files + files.flatMap(Self.sqliteSiblings).filter {
            fm.fileExists(atPath: $0.path)
        }

        let complete = await probe.processViewIsComplete()
        let outcome = await probe.openPaths(files: probedFiles, directories: directories)

        let requested = Set(present.flatMap { [$0] + Self.sqliteSiblings(of: $0) }.map { SafetyPolicy.canonical($0.path) })
        let holders = Self.holders(of: requested, in: outcome.openPaths)

        // A path that no longer exists gets no verdict at all: reporting it as
        // idle would read as "checked and safe" for something we never saw.
        var verdicts: [String: LivenessVerdict] = [:]
        for url in present {
            let canonical = SafetyPolicy.canonical(url.path)
            if let command = blocker(for: url, canonical: canonical, in: holders) {
                verdicts[url.path] = .inUse(command: command)
            } else if let reason = outcome.failureReason {
                verdicts[url.path] = .unknown(reason: reason)
            } else {
                verdicts[url.path] = .idle(completeProcessView: complete)
            }
        }
        return verdicts
    }

    /// The command holding this URL, itself or anything beneath it, or one of
    /// its SQLite siblings.
    private func blocker(for url: URL, canonical: String, in open: [String: String]) -> String? {
        if let command = open[canonical] { return command }
        for sibling in Self.sqliteSiblings(of: url) {
            if let command = open[SafetyPolicy.canonical(sibling.path)] { return command }
        }
        return nil
    }

    /// Which requested paths are open, or have something open beneath them.
    /// Walks up from each open path, so the cost does not multiply with the
    /// number of items being cleaned.
    static func holders(of requested: Set<String>, in open: [String: String]) -> [String: String] {
        var holders: [String: String] = [:]
        for (path, command) in open {
            var current = Substring(path)
            while !current.isEmpty {
                let node = String(current)
                if requested.contains(node) { holders[node] = command }
                guard let slash = current.lastIndex(of: "/") else { break }
                current = current[..<slash]
            }
        }
        return holders
    }

    static func sqliteSiblings(of url: URL) -> [URL] {
        let base = url.path
        // Cover both directions: given "x.db" also probe the journals, and
        // given "x.db-wal" also probe the database itself.
        for suffix in ["-wal", "-shm"] where base.hasSuffix(suffix) {
            let root = URL(fileURLWithPath: String(base.dropLast(suffix.count)))
            return [root, root.appendingPathExtension2("-wal"), root.appendingPathExtension2("-shm")]
                .filter { $0.path != base }
        }
        return [url.appendingPathExtension2("-wal"), url.appendingPathExtension2("-shm")]
    }
}

extension URL {
    /// Appends a raw suffix to the last path component. `appendingPathExtension`
    /// would insert a dot, which is wrong for SQLite's "-wal"/"-shm".
    func appendingPathExtension2(_ suffix: String) -> URL {
        URL(fileURLWithPath: path + suffix)
    }
}

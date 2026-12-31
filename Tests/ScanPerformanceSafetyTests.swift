import XCTest
import Darwin
@testable import SweepCore

/// The bulk tree reader must agree with the per-entry walk, and running rules
/// in parallel must not change what a scan reports. Plus the data a scan has to
/// leave alone. Fixtures only.
final class ScanPerformanceSafetyTests: XCTestCase {
    var home: URL!
    let fm = FileManager()

    override func setUpWithError() throws {
        // Short name: a Unix socket path may not exceed 104 bytes.
        home = fm.temporaryDirectory.appending(path: "sw-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: home)
    }

    @discardableResult
    private func file(_ relative: String, bytes: Int = 8192, ageDays: Double = 0) throws -> URL {
        let url = home.appending(path: relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xCD, count: bytes).write(to: url)
        if ageDays > 0 {
            let date = Date().addingTimeInterval(-ageDays * 86_400)
            var node = url
            while node.path.count > home.path.count {
                try fm.setAttributes([.modificationDate: date], ofItemAtPath: node.path)
                node = node.deletingLastPathComponent()
            }
        }
        return url
    }

    private func bindSocket(at url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }   // the file outlives the descriptor
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = Array(url.path.utf8)
        try XCTSkipIf(path.count >= MemoryLayout.size(ofValue: address.sun_path), "temp path too long for a socket")
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(result, 0, "bind failed: \(errno)")
    }

    private func scan(_ ids: Set<String>, running: Set<String> = [], whitelist: [String] = []) async -> [ScanItem] {
        let engine = ScanEngine(policy: SafetyPolicy(home: home), whitelist: whitelist, runningExecutableNames: running)
        let rules = RuleCatalog.rules(home: home, includeSystemDomain: false).filter { ids.contains($0.id) }
        return await engine.scanReport(rules: rules).items
    }

    // MARK: - Bulk reader

    func testBulkReaderMatchesThePerEntryWalk() throws {
        // Wide enough to be split across threads.
        for index in 0 ..< 120 {
            try file("tree/d\(index)/sub/a.bin", bytes: 5000 + index, ageDays: Double(index % 9 + 1))
            try file("tree/d\(index)/.hidden/b.bin", bytes: 3000)
        }
        let original = try file("tree/d0/linked.bin", bytes: 400_000)
        try fm.linkItem(at: original, to: home.appending(path: "tree/d119/linked-again.bin"))
        try file("tree/été 🎉/ñ.bin")
        try fm.createSymbolicLink(at: home.appending(path: "tree/link"), withDestinationURL: home)
        try file("tree/vendor/.git/HEAD", bytes: 10)

        let tree = home.appending(path: "tree")
        for ignoring in [false, true] {
            let bulk = try XCTUnwrap(BulkDirectoryWalk.stats(ofDirectory: tree.path, ignoringHiddenEntries: ignoring))
            let slow = DirectorySizer.enumeratedStats(of: tree, ignoringHiddenEntries: ignoring)
            XCTAssertEqual(bulk.size, slow.size)
            XCTAssertEqual(bulk.fileCount, slow.fileCount)
            XCTAssertEqual(bulk.unreadableEntries, 0)
            XCTAssertTrue(bulk.containsGitMetadata && slow.containsGitMetadata)
            XCTAssertEqual(try XCTUnwrap(bulk.newestModification).timeIntervalSince1970,
                           try XCTUnwrap(slow.newestModification).timeIntervalSince1970, accuracy: 0.001)
        }
    }

    func testCancelledWalkStopsEarly() async throws {
        for index in 0 ..< 200 { try file("tree/d\(index)/a.bin", bytes: 10) }
        let path = home.appending(path: "tree").path
        let task = Task.detached { () -> Int? in
            while !Task.isCancelled { await Task.yield() }
            return BulkDirectoryWalk.stats(ofDirectory: path, ignoringHiddenEntries: false)?.fileCount
        }
        task.cancel()
        let count = await task.value
        XCTAssertEqual(count, 0)
    }

    func testOverlappingRulesReportInCatalogOrder() async throws {
        for index in 0 ..< 60 { try file("slow/d\(index)/a.bin") }
        try file("fast/a.bin")
        let paths = [home.appending(path: "slow"), home.appending(path: "fast")]
        let rules = [
            CleaningRule(id: "first", category: .developer, title: "", paths: paths, contentsOnly: false, tier: .review),
            CleaningRule(id: "second", category: .developer, title: "", paths: [paths[1]], contentsOnly: false, tier: .safe),
        ]
        for _ in 0 ..< 10 {
            let items = await ScanEngine(policy: SafetyPolicy(home: home)).scanReport(rules: rules).items
            XCTAssertEqual(items.map(\.ruleID), ["first", "first", "second"])
        }
    }

    // MARK: - Data a scan leaves alone

    func testCacheHoldingADaemonSocketIsKept() async throws {
        try file("Library/Caches/some-daemon/data.bin")
        try bindSocket(at: home.appending(path: "Library/Caches/some-daemon/engine.sock"))
        try file("Library/Caches/plain/data.bin")
        let names = await scan(["user-caches"]).map(\.url.lastPathComponent)
        XCTAssertEqual(names, ["plain"])
    }

    func testAssistantStateAndLocalHistoryAreKept() async throws {
        try file("Library/Caches/com.apple.siri.flowtools/state.db")
        try file("Library/Caches/com.apple.VisualIntelligence/model.bin")
        try file("Library/Caches/Coursier/arc/jdk/bin/java")
        try file("Library/Caches/pdm/packages/numpy/x.so")
        try file("Library/Caches/JetBrains/IntelliJIdea2026.2/LocalHistory/changes.storageData")
        try file("Library/Caches/Google/AndroidStudio2026.1/LocalHistory/changes.storageData")
        try file("Library/Caches/com.example.app/cache.bin")
        try file("Library/Containers/com.apple.mediaanalysisd/Data/Library/Caches/m/big.bin", bytes: 2_000_000)
        try file("Library/Containers/com.apple.mediaanalysisd/Data/tmp/big.bin", bytes: 6_000_000, ageDays: 30)
        let items = await scan(["user-caches", "container-caches", "container-tmp"])
        XCTAssertEqual(items.map(\.url.lastPathComponent), ["com.example.app"])
    }

    func testWhitelistedItemProtectsTheFolderAroundIt() async throws {
        let kept = try file("Library/Caches/com.example.app/keep/file.bin")
        XCTAssertTrue(SafetyPolicy.isWhitelisted(home.appending(path: "Library/Caches/com.example.app"), whitelist: [kept.path]))
        XCTAssertFalse(SafetyPolicy.isWhitelisted(home.appending(path: "Library/Caches/com.example"), whitelist: [kept.path]))
        let items = await scan(["user-caches"], whitelist: [kept.path])
        XCTAssertTrue(items.isEmpty)
    }

    func testAutoTrimKeepsTheRunningToolGuard() {
        let full = Dictionary(uniqueKeysWithValues: RuleCatalog.rules(home: home).map { ($0.id, $0.skipWhileRunning) })
        let trim = RuleCatalog.autoTrimRules(home: home, minAgeDays: 30)
        XCTAssertTrue(trim.contains { $0.id == "uv-cache" && $0.skipWhileRunning == ["uv", "uvx"] })
        for rule in trim { XCTAssertEqual(rule.skipWhileRunning, full[rule.id], rule.id) }
    }

    func testObsoleteExtensionsWaitForTheEditorToQuit() async throws {
        try file(".vscode/extensions/a.b-1.0.0/x.js")
        try Data(#"{"a.b-1.0.0":true}"#.utf8).write(to: home.appending(path: ".vscode/extensions/.obsolete"))
        let open = await scan(["editor-obsolete-extensions"], running: ["code helper"])
        XCTAssertTrue(open.isEmpty)
        let closed = await scan(["editor-obsolete-extensions"])
        XCTAssertEqual(closed.count, 1)
    }

    func testProjectNamedLikeOutputAndLaunchAgentVenvAreKept() throws {
        try file("Dev/app/target/Cargo.toml")
        try file("Dev/service/venv/bin/python")
        try file("Dev/other/venv/bin/python")
        let agents = home.appending(path: "Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["Label": "me.service",
                                    "ProgramArguments": [home.appending(path: "Dev/service/venv/bin/python").path, "run.py"]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: agents.appending(path: "me.service.plist"))
        let found = ProjectArtifactScanner.scan(devFolders: [home.appending(path: "Dev")], minAgeDays: 0,
                                                policy: SafetyPolicy(home: home), git: nil)
        XCTAssertEqual(found.map(\.displayName), ["other/venv"])
    }

    // MARK: - In-use check and DNS flush

    func testHoldersMatchWholePathComponents() {
        let open = ["/a/cache/deep/file": "tool", "/a/cachet/file": "other"]
        XCTAssertEqual(FileLiveness.holders(of: ["/a/cache", "/a/cach", "/b"], in: open), ["/a/cache": "tool"])
    }

    func testRealProbeSeesAnOpenFileWithAnAccentedName() async throws {
        let url = try file("Library/Caches/Café 🎉/données.db")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let folder = url.deletingLastPathComponent()
        let verdict = await FileLiveness().verdicts(for: [folder])[folder.path]
        guard case .inUse = verdict else { return XCTFail("open file not seen: \(String(describing: verdict))") }
    }

    func testUnescapeLeavesOrdinaryPathsAlone() {
        XCTAssertEqual(LsofProbe.unescape(#"/a/\xc3\xa9t\xc3\xa9"#), "/a/été")
        XCTAssertEqual(LsofProbe.unescape(#"/a/b\xzz\x"#), #"/a/b\xzz\x"#)
    }

    /// The shell text is run with every privileged tool replaced by a stub.
    func testRefusedResolverSignalIsANoteNotAFailure() {
        func run(flush: String, signal: String) -> ProcessResult {
            var command = PrivilegeBroker.dnsFlushCommand
            command = command.replacingOccurrences(of: "'/usr/bin/dscacheutil'", with: flush)
            for tool in ["killall", "sudo"] {
                command = command.replacingOccurrences(of: "'/usr/bin/\(tool)' '-", with: "\(signal) '-")
            }
            XCTAssertFalse(command.hasPrefix("'/usr/bin"))
            return ProcessRunner.runBlocking("/bin/sh", ["-c", command], timeout: 5)
        }
        let refused = run(flush: "/usr/bin/true", signal: "/usr/bin/false")
        XCTAssertEqual(refused.status, 0)
        XCTAssertEqual(refused.stdout, DNSFlush.refusedNote)
        let accepted = run(flush: "/usr/bin/true", signal: "/usr/bin/true")
        XCTAssertEqual(accepted.status, 0)
        XCTAssertEqual(accepted.stdout, "")
        XCTAssertNotEqual(run(flush: "/usr/bin/false", signal: "/usr/bin/true").status, 0)
    }
}

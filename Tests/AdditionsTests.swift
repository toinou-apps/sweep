import XCTest
import Darwin
@testable import SweepCore

final class AdditionsTests: XCTestCase {
    var home: URL!
    let fm = FileManager()

    override func setUpWithError() throws {
        home = fm.temporaryDirectory.appending(path: "sweep-add-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        home = home.resolvingSymlinksInPath()
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: home) }

    @discardableResult
    private func file(_ relative: String, _ data: Data) throws -> URL {
        let url = home.appending(path: relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func random(_ count: Int) -> Data { Data((0 ..< count).map { _ in UInt8.random(in: 0 ... 255) }) }

    // MARK: - Schedule

    private func decide(hours: Double, lowDisk: Bool = false, _ conditions: BackgroundConditions, respect: Bool = true)
        -> BackgroundSchedule.Decision {
        let now = Date()
        return BackgroundSchedule.decide(now: now, last: now.addingTimeInterval(-hours * 3600), interval: 24 * 3600,
                                         lowDisk: lowDisk, conditions: conditions, respectConditions: respect)
    }

    func testScheduleWaitsForPowerAndHeat() {
        let battery = BackgroundConditions(onBattery: true)
        XCTAssertEqual(decide(hours: 23, .init()), .notDue)
        XCTAssertEqual(decide(hours: 25, .init()), .run(reason: "scheduled"))
        XCTAssertEqual(decide(hours: 25, battery), .wait(reason: "your Mac is on battery"))
        XCTAssertEqual(decide(hours: 25, .init(lowPowerMode: true)), .wait(reason: "Low Power Mode is on"))
        XCTAssertEqual(decide(hours: 25, battery, respect: false), .run(reason: "scheduled"))
    }

    func testScheduleDoesNotWaitForeverExceptForHeat() {
        XCTAssertEqual(decide(hours: 73, .init(onBattery: true)), .run(reason: "scheduled"))
        XCTAssertEqual(decide(hours: 73, .init(hot: true)), .wait(reason: "your Mac is running hot"))
        XCTAssertEqual(decide(hours: 7, lowDisk: true, .init(onBattery: true)), .run(reason: "low disk space"))
        XCTAssertEqual(decide(hours: 7, lowDisk: true, .init(hot: true)), .wait(reason: "your Mac is running hot"))
        XCTAssertEqual(decide(hours: 5, lowDisk: true, .init()), .notDue)
    }

    // MARK: - Storage history

    private func snapshot(_ daysAgo: Double, used: Int64 = 0, _ folders: [String: Int64]) -> StorageSnapshot {
        StorageSnapshot(date: Date(timeIntervalSince1970: 1_800_000_000 - daysAgo * 86_400), used: used, folders: folders)
    }

    func testComparisonPicksTheRightBaselineAndIgnoresNoise() throws {
        let gb: Int64 = 1_000_000_000
        let snapshots = [
            snapshot(20, used: 1 * gb, ["/a": 1 * gb]),
            snapshot(7, used: 10 * gb, ["/a": 2 * gb, "/b": 5 * gb, "/quiet": gb]),
            snapshot(1, used: 11 * gb, ["/a": 3 * gb, "/b": 5 * gb]),
            snapshot(0, used: 15 * gb, ["/a": 9 * gb, "/new": gb, "/quiet": gb + 1000]),
        ]
        let week = try XCTUnwrap(StorageComparison(snapshots: snapshots, days: 7))
        XCTAssertEqual(week.usedChange, 5 * gb)
        XCTAssertEqual(week.grown.map(\.path), ["/a", "/new"])
        XCTAssertEqual(week.grown.first?.change, 7 * gb)
        XCTAssertEqual(week.shrunk.map(\.path), ["/b"])
        XCTAssertEqual(StorageComparison(snapshots: snapshots, days: 1)?.grown.first?.change, 6 * gb)
        // Older than anything recorded: the oldest is used, and `from` says so.
        XCTAssertEqual(StorageComparison(snapshots: snapshots, days: 90)?.from, snapshots[0].date)
        XCTAssertNil(StorageComparison(snapshots: [snapshots[0]], days: 7))
    }

    func testMeasuredFoldersNeverContainOneAnother() async throws {
        let big = Data(repeating: 1, count: 12_000_000)
        try file("Library/Containers/com.example/x.bin", big)
        try file("Library/Caches/app/x.bin", big)
        try file("Code/project/x.bin", big)
        try file("Code/tiny/x.bin", Data(repeating: 1, count: 10))
        try file("Movies/x.bin", big)
        try fm.createSymbolicLink(at: home.appending(path: "Link"), withDestinationURL: home.appending(path: "Movies"))
        let result = await StorageMeter.measure(home: home, expanding: [home.appending(path: "Code")], shared: [])
        let paths = try XCTUnwrap(result).folders.keys.map { String($0.dropFirst(home.path.count + 1)) }.sorted()
        XCTAssertEqual(paths, ["Code/project", "Library/Caches/app", "Library/Containers/com.example", "Movies"])
    }

    func testStoreKeepsOnePerDayFor90DaysAndSurvivesReload() async {
        let url = home.appending(path: "history.json")
        let store = StorageHistoryStore(fileURL: url)
        await store.add(snapshot(120, ["/old": 1]))
        await store.add(snapshot(1, ["/a": 1]))
        await store.add(snapshot(0, ["/a": 2]))
        await store.add(snapshot(-0.0001, ["/a": 3]))
        let reloaded = await StorageHistoryStore(fileURL: url).snapshots()
        XCTAssertEqual(reloaded.map(\.folders), [["/a": 1], ["/a": 3]])
    }

    // MARK: - Duplicates

    private func find(references: Bool = true, whitelist: [String] = []) async -> [DuplicateGroup] {
        await DuplicateFinder.find(root: home, minSize: 1000, policy: SafetyPolicy(home: home), whitelist: whitelist,
                                   includeReferences: references)
    }

    private func names(_ files: [DuplicateFile]) -> [String] {
        files.map { String($0.url.resolvingSymlinksInPath().path.dropFirst(home.path.count + 1)) }
    }

    func testOnlyIdenticalContentsMatch() async throws {
        let data = random(400_000)
        try file("Downloads/a.bin", data)
        try file("Downloads/other name.dat", data)
        var middle = data
        middle[200_000] ^= 1   // same size, same ends, one byte apart
        try file("Downloads/almost.bin", middle)
        try file("Downloads/small1", Data(repeating: 1, count: 10))
        try file("Downloads/small2", Data(repeating: 1, count: 10))
        try file("Code/node_modules/x/a.bin", data)
        try file("Library/x/a.bin", data)
        try file(".hidden/a.bin", data)
        let groups = await find()
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(Set(names(groups.first?.files ?? [])), ["Downloads/a.bin", "Downloads/other name.dat"])
    }

    func testHardLinksAndClonesAreNotCountedAsSavings() async throws {
        let original = try file("Downloads/a.bin", random(2_000_000))
        try fm.linkItem(at: original, to: home.appending(path: "Downloads/hardlink.bin"))
        let onlyLinks = await find()
        XCTAssertTrue(onlyLinks.isEmpty)

        let clone = home.appending(path: "Downloads/clone.bin")
        try XCTSkipIf(clonefile(original.path, clone.path, 0) != 0, "volume has no clones")
        var groups = await find()
        var group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.files.count, 2)
        XCTAssertEqual(group.reclaimable, 0)

        // A real copy beside the clones: the shared storage counts once.
        try file("Downloads/copy.bin", try Data(contentsOf: original))
        groups = await find()
        group = try XCTUnwrap(groups.first)
        let copy = try XCTUnwrap(group.files.first { $0.url.lastPathComponent == "copy.bin" })
        XCTAssertEqual(group.savings(removing: [copy.id]).values.reduce(0, +), copy.allocated)
        let clones = Set(group.files.map(\.id)).subtracting([copy.id])
        XCTAssertEqual(group.savings(removing: clones).values.reduce(0, +), copy.allocated)
    }

    func testProtectedCopyIsKeptAndNeverOffered() async throws {
        let data = random(50_000)
        try file("Downloads/report.pdf", data)
        try file("Documents/report.pdf", data)
        let groups = await find()
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(names(group.files), ["Documents/report.pdf", "Downloads/report.pdf"])
        XCTAssertEqual(names(group.extras), ["Downloads/report.pdf"])
        let everything = DuplicateFinder.approved(selection: Set(group.files.map(\.id)), in: group)
        XCTAssertTrue(everything.isEmpty, "every copy selected must delete nothing")
        let documents = DuplicateFinder.approved(selection: [group.files[0].id], in: group)
        XCTAssertTrue(documents.isEmpty)

        let withoutAccess = await find(references: false)
        XCTAssertTrue(withoutAccess.isEmpty)
        let whitelisted = await find(whitelist: [home.appending(path: "Downloads").path])
        XCTAssertTrue(whitelisted.isEmpty)
    }

    func testNothingIsDeletedOnceTheKeptCopyChanged() async throws {
        let data = random(50_000)
        try file("Downloads/a.bin", data)
        try file("Downloads/b.bin", data)
        let groups = await find()
        let group = try XCTUnwrap(groups.first)
        let extra = Set(group.extras.map(\.id))
        XCTAssertEqual(DuplicateFinder.approved(selection: extra, in: group).count, 1)
        // The cleaner refuses an item whose identity does not match the disk.
        for file in group.files { XCTAssertEqual(FileIdentity.current(of: file.url), file.identity) }

        try Data(repeating: 0, count: 50_000).write(to: group.files[0].url)
        XCTAssertTrue(DuplicateFinder.approved(selection: extra, in: group).isEmpty)
        try fm.removeItem(at: group.files[0].url)
        XCTAssertTrue(DuplicateFinder.approved(selection: extra, in: group).isEmpty)
    }
}

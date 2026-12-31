import Foundation
import AppKit
import SweepCore

/// Background auto-trim: while Sweep runs (menu bar / launch-at-login), checks
/// hourly whether a trim is due — either the regular interval elapsed or disk
/// space dropped below the threshold. Only Safe-tier, user-domain rules with
/// the age gate raised to the user's setting; always Trash-first; always
/// logged to History; notifies with the result.
@MainActor
final class AutoTrimScheduler {
    private weak var model: AppModel?
    private var loop: Task<Void, Never>?
    private(set) var running = false

    init(model: AppModel) {
        self.model = model
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            // First check shortly after launch, then hourly.
            try? await Task.sleep(for: .seconds(90))
            while !Task.isCancelled {
                let waiting = await self?.tickIfDue() ?? false
                await self?.recordStorageIfDue()
                // Work that is only waiting for power gets another look sooner.
                try? await Task.sleep(for: .seconds(waiting ? 900 : 3600))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
    }

    /// Returns true when a trim is due but waiting for better conditions.
    private func tickIfDue() async -> Bool {
        guard let model else { return false }
        model.autoTrimWaitReason = nil
        guard model.settings.autoTrimEnabled, !running else { return false }
        // Never trim before the user has been through onboarding.
        guard model.settings.hasCompletedOnboarding else { return false }
        // Never race a user-driven scan or clean.
        guard model.smartClean.phase == .idle || model.smartClean.phase == .results else { return false }

        model.refreshDisk()
        let interval = TimeInterval(model.settings.autoTrimIntervalHours) * 3600
        // Fresh install: anchor the schedule now so the first background trim
        // happens one full interval after setup, not immediately.
        if model.settings.lastAutoTrim == nil {
            model.settings.lastAutoTrim = Date()
            return false
        }
        switch BackgroundSchedule.decide(
            last: model.settings.lastAutoTrim ?? .distantPast, interval: interval, lowDisk: model.lowDiskSpace,
            conditions: .current(), respectConditions: model.settings.waitForGoodConditions
        ) {
        case .notDue:
            return false
        case .wait(let reason):
            model.autoTrimWaitReason = reason
            return true
        case .run(let reason):
            await run(reason: reason)
            return false
        }
    }

    /// One storage snapshot a day, for the What's Growing screen.
    private func recordStorageIfDue() async {
        guard let model, model.settings.storageHistoryEnabled, model.settings.hasCompletedOnboarding else { return }
        await model.storage.load()
        let decision = BackgroundSchedule.decide(
            last: model.storage.snapshots.last?.date ?? .distantPast, interval: 20 * 3600,
            conditions: .current(), respectConditions: model.settings.waitForGoodConditions
        )
        guard case .run = decision else { return }
        await model.storage.measure(model: model, priority: .utility)
    }

    func run(reason: String) async {
        guard let model, !running else { return }
        running = true
        model.autoTrimWaitReason = nil
        defer { running = false }

        let running = RunningApps.snapshot()
        let engine = ScanEngine(policy: model.policy, whitelist: model.settings.whitelist,
                                runningBundleIDs: running.bundleIDs, runningAppNames: running.names)
        let rules = await RuleCatalog.loadAutoTrim(minAgeDays: model.settings.autoTrimMinAgeDays, priority: .utility)
        let report = await engine.scanReport(rules: rules, priority: .utility)
        model.settings.lastAutoTrim = Date()

        guard !report.items.isEmpty else { return }
        let cleaner = Cleaner(policy: model.policy, whitelist: model.settings.whitelist)
        let session = await cleaner.clean(items: report.items, source: .autoTrim, permanentDelete: false)
        await model.history.add(session)
        await model.refreshHistorySummary()
        model.refreshDisk()

        if model.settings.notificationsEnabled, session.totalFreed > 0 {
            Notifier.post(
                title: "Sweep auto-trim (\(reason))",
                body: "Moved \(session.totalFreed.sweepBytes) of stale junk to the Trash. Undo any time from History."
            )
        }
    }
}

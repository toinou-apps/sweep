import Foundation
import IOKit.ps

/// Whether now is a good moment for work nobody is waiting for.
public struct BackgroundConditions: Sendable, Equatable {
    public var onBattery: Bool
    public var lowPowerMode: Bool
    public var hot: Bool

    public init(onBattery: Bool = false, lowPowerMode: Bool = false, hot: Bool = false) {
        self.onBattery = onBattery
        self.lowPowerMode = lowPowerMode
        self.hot = hot
    }

    public static func current() -> BackgroundConditions {
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = info.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
        let thermal = ProcessInfo.processInfo.thermalState
        return BackgroundConditions(
            onBattery: source == kIOPSBatteryPowerValue,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            hot: thermal == .serious || thermal == .critical
        )
    }

    /// Why to wait, in words that finish "Waiting: …". nil when conditions are fine.
    public var reasonToWait: String? {
        if hot { return "your Mac is running hot" }
        if lowPowerMode { return "Low Power Mode is on" }
        if onBattery { return "your Mac is on battery" }
        return nil
    }
}

/// When periodic background work runs. Pure, so every case can be tested.
public enum BackgroundSchedule {
    public enum Decision: Equatable, Sendable {
        case notDue
        case wait(reason: String)
        case run(reason: String)
    }

    /// Work this many intervals late runs on battery too: a laptop that is
    /// never plugged in while Sweep looks would otherwise never be trimmed.
    static let patience = 3.0
    /// The low-disk trigger re-arms at most this often, so it cannot loop.
    static let lowDiskInterval: TimeInterval = 6 * 3600

    public static func decide(
        now: Date = Date(), last: Date, interval: TimeInterval, lowDisk: Bool = false,
        conditions: BackgroundConditions, respectConditions: Bool = true
    ) -> Decision {
        let elapsed = now.timeIntervalSince(last)
        let lowDiskDue = lowDisk && elapsed >= lowDiskInterval
        guard elapsed >= interval || lowDiskDue else { return .notDue }
        let run = Decision.run(reason: elapsed >= interval ? "scheduled" : "low disk space")
        guard respectConditions, let reason = conditions.reasonToWait else { return run }
        // Heat always waits. Saving power gives way to a full disk, and to work
        // that has already waited long enough.
        if !conditions.hot, lowDiskDue || elapsed >= interval * patience { return run }
        return .wait(reason: reason)
    }
}

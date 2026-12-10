import Foundation
import os

public enum ImportStage: Int, CaseIterable, Sendable, Codable {
    case unpacking
    case records
    case workoutsAndRoutes
    case merging
    case summaries

    public var title: String {
        switch self {
        case .unpacking: "Unpacking the export"
        case .records: "Reading and storing records"
        case .workoutsAndRoutes: "Reading workouts and routes"
        case .merging: "Merging sources for each measure"
        case .summaries: "Preparing summaries so charts open quickly"
        }
    }
}

public enum StageState: String, Sendable, Codable {
    case waiting, working, done
}

/// A snapshot of a running import, safe to read from the interface at any time.
public struct ImportSnapshot: Sendable {
    public var importID: Int64?
    public var stages: [ImportStage: StageState] = Dictionary(uniqueKeysWithValues: ImportStage.allCases.map { ($0, .waiting) })
    public var bytesRead: Int64 = 0
    public var bytesTotal: Int64 = 0
    public var recordsRead = 0
    public var recordsAdded = 0
    public var recordsHeld = 0
    public var measuresFound = 0
    public var sourcesFound = 0
    public var workoutsRead = 0
    public var routesDone = 0
    public var routesTotal = 0
    /// The year of the record most recently read, for "Currently in 2021".
    public var currentYear: Int?
    public var startedAt = Date()
    /// Bytes already read by an interrupted run that this one is carrying on from.
    public var resumedBytes: Int64 = 0

    public init() {}

    /// Fraction of the whole import done, 0 to 1. Reading export.xml is most of the work.
    public var fraction: Double {
        guard bytesTotal > 0 else { return 0 }
        var f = Double(bytesRead) / Double(bytesTotal) * 0.94
        if stages[.records] == .done { f = 0.94 }
        if stages[.summaries] == .working { f = 0.97 }
        if stages[.summaries] == .done { f = 1 }
        return min(f, 1)
    }

    /// Estimated seconds left, once there is enough to go on.
    public var secondsLeft: Double? {
        let elapsed = Date().timeIntervalSince(startedAt)
        let done = Double(bytesRead - resumedBytes)
        guard elapsed > 3, done > 0, bytesTotal > 0 else { return nil }
        let rate = done / elapsed
        let remaining = Double(bytesTotal - bytesRead) / rate
        return remaining + 10 // finishing steps
    }
}

/// Shared between the import threads and the interface.
public final class ImportProgress: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: ImportSnapshot())
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    public var snapshot: ImportSnapshot { lock.withLock { $0 } }

    func update(_ body: (inout ImportSnapshot) -> Void) {
        lock.withLock { body(&$0) }
    }

    func setStage(_ stage: ImportStage, _ state: StageState) {
        update { $0.stages[stage] = state }
    }

    public func cancel() { cancelled.withLock { $0 = true } }
    public var isCancelled: Bool { cancelled.withLock { $0 } }
}

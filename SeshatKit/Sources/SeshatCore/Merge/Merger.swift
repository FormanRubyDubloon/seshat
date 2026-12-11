import Foundation
import GRDB

/// The measures the prototype merges properly. Every other measure shows its first source only.
public enum MergedMeasure: String, CaseIterable, Sendable, Identifiable {
    case steps = "HKQuantityTypeIdentifierStepCount"
    case restingHeartRate = "HKQuantityTypeIdentifierRestingHeartRate"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .steps: "Steps"
        case .restingHeartRate: "Resting Heart Rate"
        }
    }
    public var unit: String {
        switch self {
        case .steps: "steps"
        case .restingHeartRate: "bpm"
        }
    }
}

/// Merges sources into one series per measure, as Apple Health does, using the one priority order
/// turned into a flat list of devices (`SourceOrder.flatOrder`).
///
/// Steps (a running total): time is cut into quarter hours. Each quarter hour takes the highest
/// source with a record touching it, and counts only that source's steps there, each record in
/// proportion to how much of it falls inside. This matched the Health app to the step on five
/// checked days; an exact-overlap version was off by up to 25%.
///
/// Resting heart rate (a daily reading): each local day takes the reading from the highest source
/// that has one that day (the average, if that source has several).
public enum Merger {
    /// The calendar whose days the merge and daily totals use. Apple Health uses the phone's
    /// current time zone for all history, so this is the Mac's current time zone.
    public static var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.firstWeekday = Calendar.current.firstWeekday
        return c
    }()

    // MARK: Order

    /// The sources with records for a measure, in the one order.
    public static func priorities(measureID: Int64, in database: AppDatabase) throws -> [PriorityRow] {
        try database.pool.read { db in try SourceOrder.order(db, measureID: measureID) }
    }

    // MARK: Merging

    /// Merges every merged measure by the one order. Called at the end of each import and after
    /// any change to the order.
    public static func mergeAll(_ db: Database) throws {
        let order = try SourceOrder.flatOrder(db)
        for m in MergedMeasure.allCases { try merge(m, order: order, db) }
    }

    public static func merge(_ measure: MergedMeasure, in database: AppDatabase) throws {
        try database.pool.write { db in try merge(measure, order: try SourceOrder.flatOrder(db), db) }
    }

    static func merge(_ measure: MergedMeasure, _ db: Database) throws {
        try merge(measure, order: try SourceOrder.flatOrder(db), db)
    }

    /// Merges one measure by `order`, a flat list of devices, highest first (section 5 of the second
    /// brief). Devices left out of the list are left out of the merge.
    static func merge(_ measure: MergedMeasure, order: [Int64], _ db: Database) throws {
        guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
        try db.execute(sql: "DELETE FROM merged WHERE measure_id = ?", arguments: [measureID])
        let withRecords = Set(try Int64.fetchAll(db, sql: "SELECT device_id FROM measure_devices WHERE measure_id = ?", arguments: [measureID]))
        let devices = order.filter(withRecords.contains)
        let sourceOf = try Devices.sourceOf(db)
        switch measure {
        case .steps: try mergeTotal(measureID: measureID, devices: devices, sourceOf: sourceOf, db)
        case .restingHeartRate: try mergeDaily(measureID: measureID, devices: devices, sourceOf: sourceOf, db)
        }
    }

    /// The merge works in quarter hours, as Apple Health does: each 15-minute slot of the clock goes to
    /// the highest source with any record touching it, and only that source's records count there,
    /// each in proportion to how much of it falls in the slot. Every time zone's offset is a whole
    /// number of quarter hours, so slots counted from the epoch line up with the local clock.
    public static let slotLength: Int64 = 900

    static func slots(_ start: Int64, _ end: Int64) -> ClosedRange<Int64> {
        let first = floorDiv(start, slotLength)
        let last = end > start ? floorDiv(end - 1, slotLength) : first
        return first...last
    }

    static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 { a >= 0 ? a / b : -((-a + b - 1) / b) }

    private static func mergeTotal(measureID: Int64, devices: [Int64], sourceOf: [Int64: Int64], _ db: Database) throws {
        var owner: [Int64: Int] = [:]   // slot -> rank of the device that has it
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id, device_id, record_id) VALUES (?,?,?,?,?,?,?)")
        for (rank, device) in devices.enumerated() {
            let source = sourceOf[device] ?? device
            let records = try Row.fetchAll(db, sql: """
                SELECT id, start, end, value FROM records
                WHERE measure_id = ? AND device_id = ? AND typeof(value) IN ('real', 'integer')
                ORDER BY start
                """, arguments: [measureID, device]).map { (id: $0[0] as Int64, start: $0[1] as Int64, end: $0[2] as Int64, value: $0[3] as Double) }
            // Claim every free slot this source touches. Higher sources have already claimed theirs.
            for r in records {
                for k in slots(r.start, max(r.start, r.end)) where owner[k] == nil { owner[k] = rank }
            }
            // Count each record in the slots this source holds, joining neighbouring slots into one row.
            for r in records {
                let length = r.end - r.start
                if length <= 0 {
                    if owner[floorDiv(r.start, slotLength)] == rank {
                        try insert.execute(arguments: [measureID, r.start, r.start, r.value, source, device, r.id])
                    }
                    continue
                }
                var runStart: Int64? = nil
                var runEnd: Int64 = 0
                func flush() throws {
                    guard let a = runStart, runEnd > a else { runStart = nil; return }
                    try insert.execute(arguments: [measureID, a, runEnd, r.value * Double(runEnd - a) / Double(length), source, device, r.id])
                    runStart = nil
                }
                for k in slots(r.start, r.end) {
                    let a = max(r.start, k * slotLength), b = min(r.end, (k + 1) * slotLength)
                    if owner[k] == rank {
                        if runStart == nil { runStart = a }
                        runEnd = b
                    } else {
                        try flush()
                    }
                }
                try flush()
            }
        }
    }

    private static func mergeDaily(measureID: Int64, devices: [Int64], sourceOf: [Int64: Int64], _ db: Database) throws {
        let rank = Dictionary(uniqueKeysWithValues: devices.enumerated().map { ($1, $0) })
        // day start -> (rank, device, sum, count)
        var best: [Int64: (rank: Int, device: Int64, sum: Double, count: Int)] = [:]
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT device_id, start, value FROM records WHERE measure_id = ? AND typeof(value) IN ('real', 'integer')
            """, arguments: [measureID])
        while let row = try cursor.next() {
            let device: Int64 = row[0], start: Int64 = row[1], value: Double = row[2]
            guard let r = rank[device] else { continue }
            let day = dayStart(start)
            if let b = best[day] {
                if r < b.rank { best[day] = (r, device, value, 1) } else if r == b.rank { best[day] = (r, device, b.sum + value, b.count + 1) }
            } else {
                best[day] = (r, device, value, 1)
            }
        }
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id, device_id) VALUES (?,?,?,?,?,?)")
        for (day, b) in best.sorted(by: { $0.key < $1.key }) {
            try insert.execute(arguments: [measureID, day, dayEnd(day), b.sum / Double(b.count), sourceOf[b.device] ?? b.device, b.device])
        }
    }

    // MARK: Days

    public static func dayStart(_ t: Int64) -> Int64 {
        Int64(calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(t))).timeIntervalSince1970)
    }

    static func dayEnd(_ dayStart: Int64) -> Int64 {
        let d = Date(timeIntervalSince1970: TimeInterval(dayStart))
        return Int64(calendar.date(byAdding: .day, value: 1, to: d)!.timeIntervalSince1970)
    }

    /// "2026-12-05" for the local day containing `t`.
    public static func dayKey(_ t: Int64) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(t)))
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    public static func dayStart(key: String) -> Int64? {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, let d = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2])) else { return nil }
        return Int64(d.timeIntervalSince1970)
    }
}

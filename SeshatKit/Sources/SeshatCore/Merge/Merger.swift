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

/// One source's place in a measure's priority order.
public struct PriorityRow: Sendable, Identifiable, Hashable {
    public var id: Int64 { sourceID }
    public var sourceID: Int64
    public var name: String
    public var kind: String
    public var position: Int
    public var used: Bool
    public var recordCount: Int
    public var first: Date?
    public var last: Date?
}

/// Merges sources into one series per measure, as Apple Health does, using a priority order.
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

    // MARK: Priorities

    /// Wearables that are not Apple Watches. Used only for the starting order.
    static let knownWearables = ["whoop", "oura", "garmin", "fitbit", "polar", "coros", "suunto", "withings", "amazfit", "ultrahuman"]

    /// The starting order: watches first, then phones, then other wearables, then other apps.
    /// Apple Health puts Apple devices above apps; a real export checked against the Health app
    /// matched only with the fitness band below the phone.
    /// Within each group, the source with the most recent records comes first.
    static func defaultOrder(_ rows: [PriorityRow]) -> [PriorityRow] {
        func group(_ r: PriorityRow) -> Int {
            if r.kind == "watch" { return 0 }
            let lower = r.name.lowercased()
            if r.kind == "phone" { return 1 }
            if knownWearables.contains(where: { lower.contains($0) }) { return 2 }
            return 3
        }
        return rows.sorted {
            let (a, b) = (group($0), group($1))
            if a != b { return a < b }
            let (la, lb) = ($0.last ?? .distantPast, $1.last ?? .distantPast)
            if la != lb { return la > lb }
            return $0.recordCount > $1.recordCount
        }
    }

    /// The order for a measure, creating it (or adding newly seen sources at the end) if needed.
    public static func priorities(_ measure: MergedMeasure, in database: AppDatabase) throws -> [PriorityRow] {
        try database.pool.write { db in try ensurePriorities(measure, db) }
    }

    @discardableResult
    static func ensurePriorities(_ measure: MergedMeasure, _ db: Database) throws -> [PriorityRow] {
        guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else {
            return []
        }
        return try ensurePriorities(measureID: measureID, db)
    }

    /// The order for any measure. Measures the prototype doesn't merge use it to pick a source.
    public static func priorities(measureID: Int64, in database: AppDatabase) throws -> [PriorityRow] {
        try database.pool.write { db in try ensurePriorities(measureID: measureID, db) }
    }

    @discardableResult
    static func ensurePriorities(measureID: Int64, _ db: Database) throws -> [PriorityRow] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT coalesce(d.source_id, d.id) AS id, d.name, d.kind, ms.record_count, ms.first, ms.last, p.position, p.used
            FROM measure_devices ms
            JOIN devices d ON d.id = ms.device_id
            LEFT JOIN priorities p ON p.measure_id = ms.measure_id AND p.source_id = coalesce(d.source_id, d.id)
            WHERE ms.measure_id = ?
            """, arguments: [measureID])
        func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        var placed: [PriorityRow] = []
        var unplaced: [PriorityRow] = []
        for row in rows {
            let p = PriorityRow(sourceID: row["id"], name: (row["name"] as String).trimmingCharacters(in: .whitespaces),
                                kind: row["kind"] ?? "app", position: row["position"] ?? Int.max,
                                used: (row["used"] as Int?).map { $0 != 0 } ?? true,
                                recordCount: row["record_count"], first: date(row["first"]), last: date(row["last"]))
            if row["position"] as Int? == nil { unplaced.append(p) } else { placed.append(p) }
        }
        guard !unplaced.isEmpty else { return placed.sorted { $0.position < $1.position } }
        // First time: the whole default order. Later imports: new sources join at the end, in default order.
        let ordered = placed.isEmpty ? defaultOrder(unplaced) : placed.sorted { $0.position < $1.position } + defaultOrder(unplaced)
        try savePriorities(measureID: measureID, ordered, db)
        return ordered.enumerated().map { i, r in var r = r; r.position = i; return r }
    }

    static func savePriorities(measureID: Int64, _ rows: [PriorityRow], _ db: Database) throws {
        try db.execute(sql: "DELETE FROM priorities WHERE measure_id = ?", arguments: [measureID])
        for (i, r) in rows.enumerated() {
            try db.execute(sql: "INSERT INTO priorities (measure_id, source_id, position, used) VALUES (?,?,?,?)",
                           arguments: [measureID, r.sourceID, i, r.used])
        }
    }

    /// Saves a new order (and "used" ticks) and re-merges that measure only.
    public static func setPriorities(_ measure: MergedMeasure, _ rows: [PriorityRow], in database: AppDatabase) throws {
        try database.pool.write { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
            try savePriorities(measureID: measureID, rows, db)
            try merge(measure, db)
            try Summaries.build(measureID: measureID, db)
        }
    }

    /// Puts a measure back to the starting order, with every source used.
    public static func resetPriorities(_ measure: MergedMeasure, in database: AppDatabase) throws {
        try database.pool.write { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
            try db.execute(sql: "DELETE FROM priorities WHERE measure_id = ?", arguments: [measureID])
            try ensurePriorities(measure, db)
            try merge(measure, db)
            try Summaries.build(measureID: measureID, db)
        }
    }

    // MARK: Merging

    /// Merges every merged measure. Called at the end of each import.
    public static func mergeAll(_ db: Database) throws {
        for m in MergedMeasure.allCases { try merge(m, db) }
    }

    public static func merge(_ measure: MergedMeasure, in database: AppDatabase) throws {
        try database.pool.write { db in try merge(measure, db) }
    }

    static func merge(_ measure: MergedMeasure, _ db: Database) throws {
        let order = try ensurePriorities(measure, db)
        guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
        try db.execute(sql: "DELETE FROM merged WHERE measure_id = ?", arguments: [measureID])
        let used = order.filter(\.used)
        switch measure {
        case .steps: try mergeTotal(measureID: measureID, sources: used.map(\.sourceID), db)
        case .restingHeartRate: try mergeDaily(measureID: measureID, sources: used.map(\.sourceID), db)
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

    private static func mergeTotal(measureID: Int64, sources: [Int64], _ db: Database) throws {
        var owner: [Int64: Int] = [:]   // slot -> rank of the source that has it
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id, record_id) VALUES (?,?,?,?,?,?)")
        for (rank, source) in sources.enumerated() {
            let records = try Row.fetchAll(db, sql: """
                SELECT id, start, end, value FROM records
                WHERE measure_id = ? AND device_id IN (SELECT id FROM devices WHERE source_id = ?)
                  AND typeof(value) IN ('real', 'integer')
                ORDER BY start
                """, arguments: [measureID, source]).map { (id: $0[0] as Int64, start: $0[1] as Int64, end: $0[2] as Int64, value: $0[3] as Double) }
            // Claim every free slot this source touches. Higher sources have already claimed theirs.
            for r in records {
                for k in slots(r.start, max(r.start, r.end)) where owner[k] == nil { owner[k] = rank }
            }
            // Count each record in the slots this source holds, joining neighbouring slots into one row.
            for r in records {
                let length = r.end - r.start
                if length <= 0 {
                    if owner[floorDiv(r.start, slotLength)] == rank {
                        try insert.execute(arguments: [measureID, r.start, r.start, r.value, source, r.id])
                    }
                    continue
                }
                var runStart: Int64? = nil
                var runEnd: Int64 = 0
                func flush() throws {
                    guard let a = runStart, runEnd > a else { runStart = nil; return }
                    try insert.execute(arguments: [measureID, a, runEnd, r.value * Double(runEnd - a) / Double(length), source, r.id])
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

    private static func mergeDaily(measureID: Int64, sources: [Int64], _ db: Database) throws {
        let rank = Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($1, $0) })
        // day start -> (rank, source, sum, count)
        var best: [Int64: (rank: Int, source: Int64, sum: Double, count: Int)] = [:]
        let sourceOf = try Devices.sourceOf(db)
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT device_id, start, value FROM records WHERE measure_id = ? AND typeof(value) IN ('real', 'integer')
            """, arguments: [measureID])
        while let row = try cursor.next() {
            let device: Int64 = row[0], start: Int64 = row[1], value: Double = row[2]
            guard let source = sourceOf[device], let r = rank[source] else { continue }
            let day = dayStart(start)
            if let b = best[day] {
                if r < b.rank { best[day] = (r, source, value, 1) } else if r == b.rank { best[day] = (r, source, b.sum + value, b.count + 1) }
            } else {
                best[day] = (r, source, value, 1)
            }
        }
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id) VALUES (?,?,?,?,?)")
        for (day, b) in best.sorted(by: { $0.key < $1.key }) {
            try insert.execute(arguments: [measureID, day, dayEnd(day), b.sum / Double(b.count), b.source])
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

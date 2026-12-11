import Foundation
import GRDB

/// One day in "Check against Apple Health".
public struct CheckDay: Sendable, Identifiable, Hashable {
    public var id: String { day }
    public var day: String              // yyyy-MM-dd, local
    public var appValue: Double?        // this app's merged figure
    public var appleValue: Double       // what the Health app shows

    public init(day: String, appValue: Double?, appleValue: Double) {
        self.day = day; self.appValue = appValue; self.appleValue = appleValue
    }

    public var difference: Double? { appValue.map { $0 - appleValue } }
    /// Off by this fraction of Apple Health's figure.
    public var relativeDifference: Double? {
        guard let d = difference else { return nil }
        return appleValue == 0 ? (d == 0 ? 0 : 1) : abs(d) / appleValue
    }
    /// Within 1% (running totals, stretches of time, the day's average reading), or within one unit
    /// (a single daily value, which the Health app shows to the whole unit).
    public func isMatch(_ measure: MergedMeasure) -> Bool {
        guard let rel = relativeDifference, let d = difference else { return false }
        if measure.kind == .daily { return abs(d) <= 1 }
        return rel <= 0.01
    }
}

/// One record on a checked day, and how much of it the merge counted.
public struct DayRecord: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var source: String
    /// The device's name as it appears in the export.
    public var device: String
    public var position: Int
    public var start: Date
    public var end: Date
    public var value: Double
    public var counted: Double
}

/// The merged figure for a day, plus the days entered for checking.
public enum MergeCheck {
    /// The merged figure for one local day, by the metric's kind: the day's total, the day's value,
    /// the day's average reading, or minutes asleep for the night ending that morning.
    public static func value(_ measure: MergedMeasure, dayStart: Int64, _ db: Database) throws -> Double? {
        let dayEnd = Merger.dayEnd(dayStart)
        guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return nil }
        switch measure.kind {
        case .daily:
            return try Double.fetchOne(db, sql: "SELECT value FROM merged WHERE measure_id = ? AND start = ?", arguments: [measureID, dayStart])
        case .readings:
            return try Double.fetchOne(db, sql: """
                SELECT avg(value) FROM merged WHERE measure_id = ? AND start >= ? AND start < ? AND category IS NULL
                """, arguments: [measureID, dayStart, dayEnd])
        case .stretch:
            // Minutes asleep in the night ending that morning: pieces ending from 18:00 the day
            // before until 18:00 on the day, as the charts count them.
            let stages = Summaries.asleep.map { "'\($0)'" }.joined(separator: ",")
            let from = Merger.dayStart(dayStart - 1) + Summaries.sleepDayStartsAt
            let to = dayStart + Summaries.sleepDayStartsAt
            return try Double.fetchOne(db, sql: """
                SELECT sum(value) FROM merged WHERE measure_id = ? AND end > ? AND end <= ? AND category IN (\(stages))
                """, arguments: [measureID, from, to])
        case .total:
            // Pieces that cross midnight count in proportion to the part inside the day.
            let rows = try Row.fetchAll(db, sql: """
                SELECT start, end, value FROM merged
                WHERE measure_id = ? AND start < ? AND end >= ? AND start >= ? - 864000
                """, arguments: [measureID, dayEnd, dayStart, dayStart])
            var total = 0.0
            var any = false
            for row in rows {
                let s: Int64 = row[0], e: Int64 = row[1], v: Double = row[2]
                if e == s {
                    if s >= dayStart && s < dayEnd { total += v; any = true }
                    continue
                }
                let overlap = min(e, dayEnd) - max(s, dayStart)
                if overlap > 0 { total += v * Double(overlap) / Double(e - s); any = true }
            }
            return any ? total : nil
        }
    }

    /// For readings, the day's average with every reading from every used device kept: the
    /// alternative to the proposed rule, for comparing against Apple Health.
    public static func averageKeepingEveryReading(_ measure: MergedMeasure, dayStart: Int64, _ db: Database) throws -> Double? {
        guard measure.kind == .readings,
              let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return nil }
        let used = try SourceOrder.flatOrder(db).map(String.init).joined(separator: ",")
        return try Double.fetchOne(db, sql: """
            SELECT avg(value) FROM records WHERE measure_id = ? AND start >= ? AND start < ? AND device_id IN (\(used))
              AND typeof(value) IN ('real', 'integer')
            """, arguments: [measureID, dayStart, Merger.dayEnd(dayStart)])
    }

    public static func days(_ measure: MergedMeasure, in database: AppDatabase) throws -> [CheckDay] {
        try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return [] }
            return try Row.fetchAll(db, sql: "SELECT day, apple_value FROM checks WHERE measure_id = ? ORDER BY day", arguments: [measureID]).map { row in
                let day: String = row[0]
                let value = try Merger.dayStart(key: day).flatMap { try Self.value(measure, dayStart: $0, db) }
                return CheckDay(day: day, appValue: value, appleValue: row[1])
            }
        }
    }

    public static func setDay(_ measure: MergedMeasure, day: String, appleValue: Double, in database: AppDatabase) throws {
        try database.pool.write { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
            try db.execute(sql: """
                INSERT INTO checks (measure_id, day, apple_value) VALUES (?,?,?)
                ON CONFLICT(measure_id, day) DO UPDATE SET apple_value = excluded.apple_value
                """, arguments: [measureID, day, appleValue])
        }
    }

    public static func removeDay(_ measure: MergedMeasure, day: String, in database: AppDatabase) throws {
        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM checks WHERE day = ? AND measure_id = (SELECT id FROM measures WHERE identifier = ?)",
                           arguments: [day, measure.rawValue])
        }
    }

    /// Every source's records on a day, with how much of each the merge used.
    public static func records(_ measure: MergedMeasure, day: String, in database: AppDatabase) throws -> [DayRecord] {
        guard let dayStart = Merger.dayStart(key: day) else { return [] }
        let dayEnd = Merger.dayEnd(dayStart)
        return try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT r.id, s.name, d.name AS device, s.position AS position, d.position AS inner, r.start, r.end, r.value,
                       (SELECT sum(m.value) FROM merged m WHERE m.record_id = r.id) AS counted,
                       (SELECT count(*) FROM merged m WHERE m.record_id = r.id) AS kept,
                       (SELECT count(*) FROM merged m WHERE m.measure_id = r.measure_id AND m.start = ? AND m.device_id = r.device_id) AS daily_used
                FROM records r
                JOIN devices d ON d.id = r.device_id
                JOIN sources s ON s.id = d.source_id
                WHERE r.measure_id = ? AND r.start < ? AND r.end >= ? AND r.start >= ? - 864000
                ORDER BY position, inner, r.start
                """, arguments: [dayStart, measureID, dayEnd, dayStart, dayStart])
            return rows.map { row in
                let start: Int64 = row["start"], end: Int64 = row["end"]
                // A stretch's value is its length in minutes; a text reading counts as 1.
                let value: Double = measure.kind == .stretch ? Double(end - start) / 60 : (Double.fromDatabaseValue(row["value"]) ?? 1)
                let counted: Double
                switch measure.kind {
                case .daily: counted = (row["daily_used"] as Int) > 0 ? value : 0
                case .readings: counted = (row["kept"] as Int) > 0 ? value : 0
                case .total, .stretch: counted = row["counted"] ?? 0
                }
                return DayRecord(id: row["id"], source: (row["name"] as String).trimmingCharacters(in: .whitespaces),
                                 device: (row["device"] as String).trimmingCharacters(in: .whitespaces),
                                 position: row["position"],
                                 start: Date(timeIntervalSince1970: TimeInterval(row["start"] as Int64)),
                                 end: Date(timeIntervalSince1970: TimeInterval(row["end"] as Int64)),
                                 value: value, counted: counted)
            }
        }
    }

    /// Recent days that are worth checking because more than one source recorded steps on them.
    public static func suggestedDays(_ measure: MergedMeasure, count: Int = 5, in database: AppDatabase) throws -> [(day: String, sources: Int, value: Double)] {
        try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]),
                  let last = try Int64.fetchOne(db, sql: "SELECT max(start) FROM records WHERE measure_id = ?", arguments: [measureID])
            else { return [] }
            var out: [(String, Int, Double)] = []
            var day = Merger.dayStart(last) - 86400 // yesterday of the last record: the last day may be partial
            var tried = 0
            while out.count < count && tried < 120 {
                let n = try Int.fetchOne(db, sql: """
                    SELECT count(DISTINCT d.source_id) FROM records r JOIN devices d ON d.id = r.device_id
                    WHERE r.measure_id = ? AND r.start >= ? AND r.start < ?
                    """, arguments: [measureID, day, Merger.dayEnd(day)]) ?? 0
                if n >= 2, let v = try value(measure, dayStart: day, db) { out.append((Merger.dayKey(day), n, v)) }
                day = Merger.dayStart(day - 3600)
                tried += 1
            }
            return out
        }
    }
}

/// What "How one afternoon is merged" draws: each source's records over a window, and the merged result.
public struct CoverageSnapshot: Sendable {
    public struct Lane: Sendable, Identifiable {
        public var id: Int64 { sourceID }
        public var sourceID: Int64
        public var name: String
        public var position: Int
        public var spans: [ClosedRange<Double>]          // fractions of the window, 0...1
    }
    public var start: Date
    public var end: Date
    public var lanes: [Lane]
    /// Merged pieces: span and the position of the source it came from.
    public var merged: [(span: ClosedRange<Double>, position: Int)]

    /// The afternoon (12:00 to 18:00) of the most recent day on which at least two used sources overlap.
    public static func load(_ measure: MergedMeasure, in database: AppDatabase) throws -> CoverageSnapshot? {
        try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return nil }
            let order = try Row.fetchAll(db, sql: """
                SELECT s.id, s.name, s.position FROM sources s
                WHERE s.used = 1 AND EXISTS (SELECT 1 FROM devices d JOIN measure_devices md ON md.device_id = d.id
                                             WHERE d.source_id = s.id AND d.used = 1 AND md.measure_id = ?)
                ORDER BY s.position
                """, arguments: [measureID])
            guard order.count >= 2, let last = try Int64.fetchOne(db, sql: "SELECT max(start) FROM records WHERE measure_id = ?", arguments: [measureID]) else { return nil }
            var day = Merger.dayStart(last)
            for _ in 0..<400 {
                let from = day + 12 * 3600, to = day + 18 * 3600
                let n = try Int.fetchOne(db, sql: """
                    SELECT count(DISTINCT d.source_id) FROM records r JOIN devices d ON d.id = r.device_id
                    WHERE r.measure_id = ? AND r.start < ? AND r.end > ?
                    """, arguments: [measureID, to, from]) ?? 0
                if n >= 2 {
                    let width = Double(to - from)
                    func frac(_ s: Int64, _ e: Int64) -> ClosedRange<Double> {
                        let a = max(0, Double(s - from) / width), b = min(1, Double(max(e, s + 30) - from) / width)
                        return a...max(a, b)
                    }
                    var lanes: [Lane] = []
                    for row in order {
                        let source: Int64 = row[0]
                        let spans = try Row.fetchAll(db, sql: """
                            SELECT start, end FROM records WHERE measure_id = ? AND device_id IN (SELECT id FROM devices WHERE source_id = ?)
                              AND start < ? AND end > ? ORDER BY start
                            """, arguments: [measureID, source, to, from]).map { frac($0[0], $0[1]) }
                        lanes.append(Lane(sourceID: source, name: (row[1] as String).trimmingCharacters(in: .whitespaces), position: row[2], spans: spans))
                    }
                    let positions = Dictionary(uniqueKeysWithValues: order.map { ($0[0] as Int64, $0[2] as Int) })
                    let merged = try Row.fetchAll(db, sql: """
                        SELECT start, end, source_id FROM merged WHERE measure_id = ? AND start < ? AND end > ? ORDER BY start
                        """, arguments: [measureID, to, from]).map { (span: frac($0[0], $0[1]), position: positions[$0[2] as Int64] ?? 0) }
                    return CoverageSnapshot(start: Date(timeIntervalSince1970: TimeInterval(from)), end: Date(timeIntervalSince1970: TimeInterval(to)),
                                            lanes: lanes.filter { !$0.spans.isEmpty }, merged: merged)
                }
                day = Merger.dayStart(day - 3600)
            }
            return nil
        }
    }
}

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
    public func isMatch(_ kind: MergeKind) -> Bool {
        guard let rel = relativeDifference, let d = difference else { return false }
        if kind == .daily { return abs(d) <= 1 }
        return rel <= 0.01
    }
    public func isMatch(_ measure: MergedMeasure) -> Bool { isMatch(measure.kind) }
}

/// A metric that can be checked against Apple Health: any merged one (SETT-04).
public struct CheckMetric: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var identifier: String
    public var name: String
    public var group: String
    public var unit: String
    public var kind: MergeKind { MergeKind.of(identifier) }
    public var isSleep: Bool { identifier == Summaries.sleepIdentifier }

    /// The figure compared, as the brief's table puts it.
    public var figure: String {
        switch kind {
        case .total: "the day's total"
        case .stretch: isSleep ? "time asleep, for the night ending that morning" : "the day's total time"
        case .daily: "the day's value"
        case .readings: "the day's average"
        }
    }

    /// The unit as people say it, in the figures compared.
    public var displayUnit: String {
        if kind == .stretch { return "min" }
        switch unit {
        case "count/min": return "bpm"
        case "count": return identifier.contains("StepCount") ? "steps" : identifier.contains("FlightsClimbed") ? "flights" : ""
        case "kcal/hr·kg": return "MET"
        case "dBASPL": return "dB"
        default: return unit
        }
    }

    /// Every metric with merged data, by name.
    public static func all(in database: AppDatabase) throws -> [CheckMetric] {
        try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, identifier, name, group_name, coalesce(unit, '') AS unit FROM measures
                WHERE kind != 'correlation' AND parent_id IS NULL AND id IN (SELECT DISTINCT measure_id FROM merged)
                ORDER BY name
                """).map { CheckMetric(id: $0["id"], identifier: $0["identifier"], name: $0["name"], group: $0["group_name"], unit: $0["unit"]) }
        }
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
    /// From a source kept apart from this metric: left out of its merge, but counted in the
    /// check, as Apple Health counts every source.
    public var isSeparate: Bool = false
    /// Its source is left out of the metric altogether.
    public var isLeftOut: Bool = false
}

/// The merged figure for a day, plus the days entered for checking.
public enum MergeCheck {
    /// The merged figure for one local day, by the metric's kind: the day's total, the day's value,
    /// the day's average reading, or minutes asleep for the night ending that morning.
    public static func value(_ measure: MergedMeasure, dayStart: Int64, _ db: Database) throws -> Double? {
        try value(identifier: measure.rawValue, dayStart: dayStart, db)
    }

    public static func value(identifier: String, dayStart: Int64, _ db: Database) throws -> Double? {
        let dayEnd = Merger.dayEnd(dayStart)
        guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { return nil }
        switch MergeKind.of(identifier) {
        case .daily:
            return try Double.fetchOne(db, sql: "SELECT value FROM merged WHERE measure_id = ? AND start = ?", arguments: [measureID, dayStart])
        case .readings:
            return try Double.fetchOne(db, sql: """
                SELECT avg(value) FROM merged WHERE measure_id = ? AND start >= ? AND start < ? AND category IS NULL
                """, arguments: [measureID, dayStart, dayEnd])
        case .stretch where identifier != Summaries.sleepIdentifier:
            // Minutes inside the day.
            let rows = try Row.fetchAll(db, sql: """
                SELECT start, end FROM merged WHERE measure_id = ? AND start < ? AND end > ? AND start >= ? - 864000
                """, arguments: [measureID, dayEnd, dayStart, dayStart])
            let seconds = rows.reduce(Int64(0)) { $0 + max(0, min($1[1] as Int64, dayEnd) - max($1[0] as Int64, dayStart)) }
            return rows.isEmpty ? nil : Double(seconds) / 60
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
        try days(identifier: measure.rawValue, in: database)
    }

    /// The days entered, each with this app's figure. Where sources are kept apart from the metric,
    /// the figure is the one with them merged back in, as Apple Health merges every source.
    public static func days(identifier: String, in database: AppDatabase) throws -> [CheckDay] {
        // A write, because merging every source in for a day is done in a savepoint that is rolled back.
        try database.pool.write { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { return [] }
            let separate = try !separateSources(measureID: measureID, db).isEmpty
            return try Row.fetchAll(db, sql: "SELECT day, apple_value FROM checks WHERE measure_id = ? ORDER BY day", arguments: [measureID]).map { row in
                let day: String = row[0]
                let value = try Merger.dayStart(key: day).flatMap {
                    separate ? try valueWithEverySource(measureID: measureID, identifier: identifier, dayStart: $0, db)
                             : try Self.value(identifier: identifier, dayStart: $0, db)
                }
                return CheckDay(day: day, appValue: value, appleValue: row[1])
            }
        }
    }

    /// The names of the sources kept apart from a metric, for saying what the check counts.
    public static func separateSourceNames(identifier: String, in database: AppDatabase) throws -> [String] {
        try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { return [] }
            return try separateSources(measureID: measureID, db)
        }
    }

    static func separateSources(measureID: Int64, _ db: Database) throws -> [String] {
        guard try db.tableExists("kept_apart") else { return [] }
        // Sources left out of the metric are counted back in too: Apple Health counts them.
        let leftOut = try KeptApart.hasLeftOut(db)
            ? "UNION SELECT source_id FROM left_out WHERE measure_id = ?" : ""
        return try String.fetchAll(db, sql: """
            SELECT s.name FROM sources s WHERE s.id IN (SELECT source_id FROM kept_apart WHERE measure_id = ? \(leftOut)) ORDER BY s.position
            """, arguments: leftOut.isEmpty ? [measureID] : [measureID, measureID])
    }

    /// The day's figure with every source merged, those kept apart included: merged again for the
    /// days around it only, inside a savepoint that is then rolled back, so nothing is kept.
    static func valueWithEverySource(measureID: Int64, identifier: String, dayStart: Int64, _ db: Database) throws -> Double? {
        // `value` reads pieces from ten days before; sleep reaches back to the evening before.
        let low = dayStart - 864000 - 86400, high = Merger.dayEnd(dayStart) + 86400
        var out: Double?
        try db.inSavepoint {
            try db.execute(sql: "DELETE FROM merged WHERE measure_id = ? AND start <= ? AND end >= ?", arguments: [measureID, high, low])
            try Merger.merge(measureID: measureID, identifier: identifier, order: try SourceOrder.flatOrder(db), clear: false,
                             window: low...high, everySource: true, db)
            out = try value(identifier: identifier, dayStart: dayStart, db)
            return .rollback
        }
        return out
    }

    public static func setDay(_ measure: MergedMeasure, day: String, appleValue: Double, in database: AppDatabase) throws {
        try setDay(identifier: measure.rawValue, day: day, appleValue: appleValue, in: database)
    }

    public static func setDay(identifier: String, day: String, appleValue: Double, in database: AppDatabase) throws {
        try database.pool.write { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { return }
            try db.execute(sql: """
                INSERT INTO checks (measure_id, day, apple_value) VALUES (?,?,?)
                ON CONFLICT(measure_id, day) DO UPDATE SET apple_value = excluded.apple_value
                """, arguments: [measureID, day, appleValue])
        }
    }

    public static func removeDay(identifier: String, day: String, in database: AppDatabase) throws {
        try database.pool.write { db in
            try db.execute(sql: "DELETE FROM checks WHERE day = ? AND measure_id = (SELECT id FROM measures WHERE identifier = ?)",
                           arguments: [day, identifier])
        }
    }

    /// Every source's records on a day, with how much of each the merge used.
    public static func records(_ measure: MergedMeasure, day: String, in database: AppDatabase) throws -> [DayRecord] {
        try records(identifier: measure.rawValue, day: day, in: database)
    }

    public static func records(identifier: String, day: String, in database: AppDatabase) throws -> [DayRecord] {
        guard let dayStart = Merger.dayStart(key: day) else { return [] }
        let dayEnd = Merger.dayEnd(dayStart)
        let kind = MergeKind.of(identifier)
        return try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { return [] }
            // A kept-apart metric's merge points at the same records: only this metric's own merge counts.
            let apart = try db.tableExists("kept_apart")
                ? "EXISTS (SELECT 1 FROM kept_apart k WHERE k.measure_id = r.measure_id AND k.source_id = d.source_id)" : "0"
            let leftOut = try KeptApart.hasLeftOut(db)
                ? "EXISTS (SELECT 1 FROM left_out l WHERE l.measure_id = r.measure_id AND l.source_id = d.source_id)" : "0"
            let rows = try Row.fetchAll(db, sql: """
                SELECT r.id, s.name, d.name AS device, s.position AS position, d.position AS inner, r.start, r.end, r.value,
                       (SELECT sum(m.value) FROM merged m WHERE m.record_id = r.id AND m.measure_id = r.measure_id) AS counted,
                       (SELECT count(*) FROM merged m WHERE m.record_id = r.id AND m.measure_id = r.measure_id) AS kept,
                       \(apart) AS apart, \(leftOut) AS left_out
                FROM records r
                JOIN devices d ON d.id = r.device_id
                JOIN sources s ON s.id = d.source_id
                WHERE r.measure_id = ? AND r.start < ? AND r.end >= ? AND r.start >= ? - 864000
                ORDER BY position, inner, r.start
                """, arguments: [measureID, dayEnd, dayStart, dayStart])
            // Apple Health's own hours from the Totals feed, after the join.
            var feed: [DayRecord] = []
            if FeedJoin.isRunningTotal(identifier) {
                let join = try FeedJoin.joinHour(db)
                for r in try Row.fetchAll(db, sql: "SELECT hour, value FROM feed_totals WHERE measure_id = ? AND hour >= ? AND hour < ? ORDER BY hour",
                                          arguments: [measureID, dayStart, dayEnd]) {
                    let hour: Int64 = r["hour"], v: Double = r["value"]
                    feed.append(DayRecord(id: -hour, source: FeedJoin.appleHealthName, device: "Totals feed", position: 1_000_000,
                                          start: Date(timeIntervalSince1970: TimeInterval(hour)),
                                          end: Date(timeIntervalSince1970: TimeInterval(hour + 3600)),
                                          value: v, counted: join.map { hour >= $0 } == true ? v : 0))
                }
            }
            return rows.map { row in
                let start: Int64 = row["start"], end: Int64 = row["end"]
                // A stretch's value is its length in minutes; a text reading counts as 1.
                let value: Double = kind == .stretch ? Double(end - start) / 60 : (Double.fromDatabaseValue(row["value"]) ?? 1)
                let counted: Double
                switch kind {
                case .daily, .readings: counted = (row["kept"] as Int) > 0 ? value : 0
                case .total, .stretch: counted = row["counted"] ?? 0
                }
                return DayRecord(id: row["id"], source: (row["name"] as String).trimmingCharacters(in: .whitespaces),
                                 device: (row["device"] as String).trimmingCharacters(in: .whitespaces),
                                 position: row["position"],
                                 start: Date(timeIntervalSince1970: TimeInterval(row["start"] as Int64)),
                                 end: Date(timeIntervalSince1970: TimeInterval(row["end"] as Int64)),
                                 value: value, counted: counted, isSeparate: row["apart"], isLeftOut: row["left_out"])
            } + feed
        }
    }

    /// Recent days that are worth checking because more than one source recorded the metric on them.
    public static func suggestedDays(identifier: String, count: Int = 5, in database: AppDatabase) throws -> [(day: String, sources: Int, value: Double)] {
        try database.pool.read { db in
            guard let measureID = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]),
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
                if n >= 2, let v = try value(identifier: identifier, dayStart: day, db) { out.append((Merger.dayKey(day), n, v)) }
                day = Merger.dayStart(day - 3600)
                tried += 1
            }
            return out
        }
    }
}

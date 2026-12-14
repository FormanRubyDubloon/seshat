import Foundation
import GRDB

/// The kind of chart a measure gets.
public enum ChartForm: Sendable {
    case columns, line, dots
}

/// A measure as the Explorer lists it.
public struct MeasureListItem: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var identifier: String
    public var name: String
    public var group: String
    public var kind: MeasureKind
    public var unit: String
    public var recordCount: Int
    public var sourceCount: Int
    /// For a source kept apart from a metric (`KeptApart`): that metric, and the source.
    public var parentID: Int64? = nil
    public var apartSource: Int64? = nil

    /// The Health type it holds: the identifier, without a kept-apart metric's "@" and source.
    public var type: String { KeptApart.base(identifier) }
    public var isKeptApart: Bool { parentID != nil }
    /// Whose records it reads: its own, or a kept-apart metric's parent's.
    public var recordsID: Int64 { parentID ?? id }

    /// The metric, when it can be checked against Apple Health. A kept-apart metric can't be: Apple
    /// Health's figure merges every source.
    public var merged: MergedMeasure? { isKeptApart ? nil : MergedMeasure(rawValue: identifier) }
    /// How its sources are merged.
    public var mergeKind: MergeKind { MergeKind.of(type) }
    public var isSleep: Bool { type == Summaries.sleepIdentifier }

    /// "merged" when more than one source recorded it, or nothing. Every metric is merged.
    public var mergeStatus: String? {
        sourceCount > 1 ? "merged" : nil
    }

    /// The unit as people say it.
    public var displayUnit: String {
        if isSleep { return "h" }
        if kind == .category { return "times" }
        switch unit {
        case "count/min": return "bpm"
        case "count": return type.contains("StepCount") ? "steps" : type.contains("FlightsClimbed") ? "flights" : ""
        case "kcal/hr·kg": return "MET"
        case "dBASPL": return "dB"
        default: return unit
        }
    }

    /// Whether daily values add up (steps a day) or average (heart rate).
    public var adds: Bool { kind != .reading }

    /// How the measure is best drawn: columns for amounts that add up over a day (steps, energy,
    /// sleep, events), a line for readings taken through the day (heart rate), and a line with each
    /// reading marked for readings taken now and then (weight, blood pressure).
    public var chartForm: ChartForm {
        if adds { return .columns }
        return Self.occasional.contains(type) ? .dots : .line
    }

    /// Readings taken a few times a day at most, where each one matters.
    static let occasional: Set<String> = Set([
        "BodyMass", "BodyMassIndex", "BodyFatPercentage", "LeanBodyMass", "Height", "BloodPressureSystolic",
        "BloodPressureDiastolic", "VO2Max", "SixMinuteWalkTestDistance", "AppleWalkingSteadiness", "BodyTemperature",
        "BloodGlucose", "HeartRateRecoveryOneMinute", "WaistCircumference", "AppleSleepingWristTemperature",
    ].map { "HKQuantityTypeIdentifier" + $0 })

    /// A one-line description for the measure screen.
    public var summaryLine: String {
        if let d = Self.descriptions[type] { return d }
        switch kind {
        case .reading: return "Readings in \(displayUnit.isEmpty ? unit : displayUnit). Days show the average."
        case .total: return "A running total\(displayUnit.isEmpty ? "" : " in \(displayUnit)"), added up per day."
        case .category: return "Each record marks an event. Days show how many."
        case .correlation: return ""
        }
    }

    static let descriptions: [String: String] = [
        "HKQuantityTypeIdentifierRestingHeartRate": "Beats per minute at rest. One value per day.",
        "HKQuantityTypeIdentifierHeartRate": "Beats per minute, measured through the day. Days show the average.",
        "HKQuantityTypeIdentifierStepCount": "Steps taken, added up per day across your devices.",
        "HKCategoryTypeIdentifierSleepAnalysis": "Hours asleep, counted for the morning each night ends.",
        "HKQuantityTypeIdentifierHeartRateVariabilitySDNN": "Variation between heartbeats, in milliseconds. Higher usually means more rested.",
        "HKQuantityTypeIdentifierActiveEnergyBurned": "Energy burned by moving, added up per day.",
        "HKQuantityTypeIdentifierBodyMass": "Body weight. Days show the average reading.",
    ]

    /// The Explorer's groups with how many metrics each holds, most first, and by name where two
    /// hold the same number. The name matters: a dictionary's order changes from one copy to the
    /// next, so without it groups with equal counts swapped places each time the list was drawn.
    public static func groups(_ items: [MeasureListItem]) -> [(name: String, count: Int)] {
        Dictionary(grouping: items, by: \.group).map { (name: $0.key, count: $0.value.count) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func all(in database: AppDatabase) throws -> [MeasureListItem] {
        try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.id, m.identifier, m.name, m.group_name, m.kind, m.unit, m.parent_id, m.apart_source,
                       sum(ms.record_count) AS n, count(DISTINCT d.source_id) AS sources
                FROM measures m JOIN measure_devices ms ON ms.measure_id = m.id JOIN devices d ON d.id = ms.device_id
                WHERE m.kind != 'correlation'
                GROUP BY m.id ORDER BY n DESC
                """).map { r in
                MeasureListItem(id: r["id"], identifier: r["identifier"], name: r["name"], group: r["group_name"],
                                kind: MeasureKind(rawValue: r["kind"]) ?? .reading, unit: r["unit"] ?? "",
                                recordCount: r["n"], sourceCount: r["sources"], parentID: r["parent_id"], apartSource: r["apart_source"])
            }
        }
    }

    public static func find(identifier: String, in database: AppDatabase) throws -> MeasureListItem? {
        try all(in: database).first { $0.identifier == identifier }
    }
}

/// One point on a chart: a bucket's value, its low and high, and the source that gave most of it.
public struct ChartPoint: Sendable, Hashable {
    public var date: Date
    public var value: Double
    public var low: Double
    public var high: Double
    public var source: Int64
    /// Which stretch of line the point belongs to. A long gap in the data starts a new stretch,
    /// so the line breaks there instead of drawing straight across.
    public var series: Int = 0
}

/// What a chart line reads at a given zoom.
public enum ChartResolution: Sendable, Hashable, CustomStringConvertible {
    case raw
    case summary(SummarySize)

    public var description: String {
        switch self {
        case .raw: "records"
        case .summary(let s): s.rawValue
        }
    }
}

public enum ChartData {
    /// The user's grouping, as long as it fits: coarser only when it would put more than `maxPoints`
    /// on screen, and finer only when the view is too short to hold two of it (zoomed in to a few days
    /// with Month chosen, say). Raw records are read only when even hours would be too coarse.
    public static func resolution(span: Double, maxPoints: Double, grouping: SummarySize) -> ChartResolution {
        let sizes = SummarySize.allCases  // finest first
        var size = grouping
        while span / size.seconds > maxPoints, let next = sizes.first(where: { $0 > size }) { size = next }
        while !fits(size, span: span), let finer = sizes.last(where: { $0 < size }) { size = finer }
        if size == .hour && span / 3600 < 24 { return .raw }
        return .summary(size)
    }

    /// Whether a view `span` seconds wide holds at least two points of a grouping.
    public static func fits(_ size: SummarySize, span: Double) -> Bool { span / size.seconds >= 2 }

    /// The first and last moments with data in a measure's main line.
    public static func extent(measureID: Int64, in db: Database) throws -> (Date, Date)? {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT min(bucket), max(bucket) FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'hour'
            """, arguments: [measureID]), let a = r[0] as Int64?, let b = r[1] as Int64? else { return nil }
        return (Date(timeIntervalSince1970: TimeInterval(a)), Date(timeIntervalSince1970: TimeInterval(b + 3600)))
    }

    /// Points for one line between two moments. `sourceID` 0 is the main line; minus a device's id
    /// is that one device of a combined source.
    public static func points(_ m: MeasureListItem, sourceID: Int64, resolution: ChartResolution,
                              from: Date, to: Date, in db: Database) throws -> [ChartPoint] {
        let a = Int64(from.timeIntervalSince1970), b = Int64(to.timeIntervalSince1970)
        switch resolution {
        case .summary(let size):
            let rows = try Row.fetchAll(db, sql: """
                SELECT bucket, min, max, sum, count, days, top_source FROM summaries
                WHERE measure_id = ? AND source_id = ? AND size = ? AND bucket >= ? AND bucket < ?
                ORDER BY bucket
                """, arguments: [m.id, sourceID, size.rawValue, a - Int64(size.seconds) - 3600, b])
            return rows.map { r in
                let sum: Double = r["sum"], count: Int = r["count"], days: Int = r["days"]
                let value: Double
                if m.adds {
                    value = size > .day ? sum / Double(max(days, 1)) : sum
                } else {
                    value = sum / Double(max(count, 1))
                }
                let lo: Double = r["min"], hi: Double = r["max"]
                return ChartPoint(date: Date(timeIntervalSince1970: TimeInterval(r["bucket"] as Int64) + size.seconds / 2),
                                  value: value, low: m.adds ? value : lo, high: m.adds ? value : hi, source: r["top_source"])
            }
        case .raw:
            return try rawPoints(m, sourceID: sourceID, a: a, b: b, db)
        }
    }

    static func rawPoints(_ m: MeasureListItem, sourceID: Int64, a: Int64, b: Int64, _ db: Database) throws -> [ChartPoint] {
        func point(_ start: Int64, _ end: Int64, _ v: Double, _ s: Int64) -> ChartPoint {
            let t = Date(timeIntervalSince1970: TimeInterval(start + (end - start) / 2))
            return ChartPoint(date: t, value: v, low: v, high: v, source: s)
        }
        if m.kind == .category || m.kind == .correlation { return [] }
        if sourceID == 0 {
            return try Row.fetchAll(db, sql: """
                SELECT start, end, value, source_id FROM merged WHERE measure_id = ? AND start >= ? AND start < ? ORDER BY start
                """, arguments: [m.id, a - 86400, b]).map { point($0[0], $0[1], $0[2], $0[3]) }
        }
        return try Row.fetchAll(db, sql: """
            SELECT r.start, r.end, r.value, d.source_id FROM records r JOIN devices d ON d.id = r.device_id
            WHERE r.measure_id = ? AND r.start >= ? AND r.start < ? AND typeof(r.value) IN ('real', 'integer')
              AND \(sourceID < 0 ? "d.id = ?" : "d.source_id = ?")
            ORDER BY r.start
            """, arguments: [m.recordsID, a - 3600, b + 3600, abs(sourceID)]).map { point($0[0], $0[1], $0[2], $0[3]) }
    }
}

/// The figures on the four stat tiles, for a stretch of time.
public struct MeasureStats: Sendable {
    public var latest: (value: Double, date: Date, source: Int64)?
    public var average: Double?
    public var previousAverage: Double?
    public var low: Double?
    public var high: Double?
    public var usualLow: Double?
    public var usualHigh: Double?
    /// Change per month, from a straight line through the daily values.
    public var trendPerMonth: Double?
    public var days: Int = 0

    /// Daily values (a day's total, or its average reading) and the stretch's figures.
    public static func load(_ m: MeasureListItem, from: Date, to: Date, in db: Database) throws -> MeasureStats {
        var s = MeasureStats()
        let a = Int64(from.timeIntervalSince1970), b = Int64(to.timeIntervalSince1970)
        func daily(_ a: Int64, _ b: Int64) throws -> [(Int64, Double)] {
            try Row.fetchAll(db, sql: """
                SELECT bucket, sum, count FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day' AND bucket >= ? AND bucket < ?
                ORDER BY bucket
                """, arguments: [m.id, a, b]).map { r in
                let sum: Double = r["sum"], count: Int = r["count"]
                return (r["bucket"], m.adds ? sum : sum / Double(max(count, 1)))
            }
        }
        let days = try daily(a, b)
        s.days = days.count
        let values = days.map(\.1)
        if !values.isEmpty {
            s.average = values.reduce(0, +) / Double(values.count)
            s.low = values.min(); s.high = values.max()
            let sorted = values.sorted()
            func q(_ p: Double) -> Double { sorted[min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))] }
            s.usualLow = q(0.25); s.usualHigh = q(0.75)
            if days.count >= 7 {
                let xs = days.map { Double($0.0 - days[0].0) / 86400 }
                let mx = xs.reduce(0, +) / Double(xs.count), my = s.average!
                var num = 0.0, den = 0.0
                for (x, y) in zip(xs, values) { num += (x - mx) * (y - my); den += (x - mx) * (x - mx) }
                if den > 0 { s.trendPerMonth = num / den * 30.44 }
            }
        }
        let previous = try daily(a - (b - a), a).map(\.1)
        if !previous.isEmpty { s.previousAverage = previous.reduce(0, +) / Double(previous.count) }

        // Latest: the last reading, or the last day's total.
        if m.adds {
            if let r = try Row.fetchOne(db, sql: """
                SELECT bucket, sum, top_source FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day' ORDER BY bucket DESC LIMIT 1
                """, arguments: [m.id]) {
                s.latest = (r["sum"], Date(timeIntervalSince1970: TimeInterval(r["bucket"] as Int64)), r["top_source"])
            }
        } else if m.kind != .category {
            if let r = try Row.fetchOne(db, sql: "SELECT start, value, source_id FROM merged WHERE measure_id = ? ORDER BY start DESC LIMIT 1", arguments: [m.id]) {
                s.latest = (r["value"], Date(timeIntervalSince1970: TimeInterval(r["start"] as Int64)), r["source_id"])
            }
        } else if let top = try Row.fetchOne(db, sql: """
                SELECT bucket, top_source FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'hour' ORDER BY bucket DESC LIMIT 1
                """, arguments: [m.id]),
                  let r = try Row.fetchOne(db, sql: """
                SELECT start, value FROM records WHERE measure_id = ? AND device_id IN (SELECT id FROM devices WHERE source_id = ?)
                  AND typeof(value) IN ('real','integer')
                ORDER BY start DESC LIMIT 1
                """, arguments: [m.recordsID, top["top_source"] as Int64]) {
            s.latest = (r["value"], Date(timeIntervalSince1970: TimeInterval(r["start"] as Int64)), top["top_source"])
        }
        return s
    }
}

/// Something that happened over a stretch of time, shown in the events lane above a chart.
public struct ChartEvent: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var label: String
    public var start: Date
    public var end: Date

    /// Workouts from the import. Away, experiment and logged events come later.
    public static func workouts(from: Date, to: Date, in db: Database) throws -> [ChartEvent] {
        try Row.fetchAll(db, sql: """
            SELECT id, activity_type, start, end FROM workouts WHERE end > ? AND start < ? ORDER BY start
            """, arguments: [Int64(from.timeIntervalSince1970), Int64(to.timeIntervalSince1970)]).map { r in
            let type: String = r["activity_type"]
            let stem = type.replacingOccurrences(of: "HKWorkoutActivityType", with: "")
            let label = MeasureCatalog.splitWords(stem).capitalizedFirst
            return ChartEvent(id: r["id"], label: label,
                              start: Date(timeIntervalSince1970: TimeInterval(r["start"] as Int64)),
                              end: Date(timeIntervalSince1970: TimeInterval(r["end"] as Int64)))
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

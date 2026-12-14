import Foundation
import GRDB

/// What a dashboard tile shows for a range: the headline average, the one before it, a small
/// chart's points, and the sources behind them. Read from summaries only (the workouts tile reads
/// the workouts table, which is small).
public struct TileFigures: Sendable {
    /// The average per day for totals (steps a day, hours a night), the average reading otherwise.
    public var average: Double?
    /// The same for the stretch of the same length just before. nil for "All".
    public var previousAverage: Double?
    /// The paired measure's average, for blood pressure.
    public var pairedAverage: Double?
    public var points: [ChartPoint] = []
    public var pairedPoints: [ChartPoint] = []
    /// Sources behind the figures, most used first.
    public var sources: [String] = []
    /// When the measure last had data, for a tile with nothing in its range.
    public var lastData: Date?
    /// For a tile with nothing in its range: the metrics split off from this one ("Sleep (WHOOP)")
    /// that do have data in it, so the tile can say where the data went.
    public var apartWithData: [String] = []

    public init() {}

    /// Paired readings drawn as two lines on one tile.
    public static let pairs = ["HKQuantityTypeIdentifierBloodPressureSystolic": "HKQuantityTypeIdentifierBloodPressureDiastolic"]

    /// The summary size for a small chart over `seconds` (nil: all history).
    public static func size(for seconds: TimeInterval?, bars: Bool) -> SummarySize {
        switch seconds {
        case let s? where s <= 8 * 86400: bars ? .day : .hour
        case let s? where s <= 100 * 86400: s > 40 * 86400 && bars ? .week : .day
        case let s? where s <= 400 * 86400: .week
        default: .month
        }
    }

    /// `from` nil means all history. `sourceID` 0 is the measure's main line.
    public static func load(_ m: MeasureListItem, paired: MeasureListItem?, from: Date?, to: Date, sourceID: Int64,
                            bars: Bool, in db: Database) throws -> TileFigures {
        var f = TileFigures()
        let b = Int64(to.timeIntervalSince1970)
        let start: Int64
        if let from { start = Int64(from.timeIntervalSince1970) } else {
            start = try Int64.fetchOne(db, sql: "SELECT min(bucket) FROM summaries WHERE measure_id = ? AND source_id = ? AND size = 'month'",
                                       arguments: [m.id, sourceID]) ?? b
        }
        func average(_ id: Int64, adds: Bool, _ a: Int64, _ b: Int64) throws -> Double? {
            // Per day: a day's total, or its average reading; then the mean of the days.
            let r = try Row.fetchOne(db, sql: """
                SELECT avg(CASE WHEN ? THEN sum ELSE sum / count END) FROM summaries
                WHERE measure_id = ? AND source_id = ? AND size = 'day' AND bucket >= ? AND bucket < ? AND count > 0
                """, arguments: [adds, id, sourceID, a, b])
            return r?[0]
        }
        f.average = try average(m.id, adds: m.adds, start, b)
        if from != nil { f.previousAverage = try average(m.id, adds: m.adds, start - (b - start), start) }
        let size = size(for: from.map { to.timeIntervalSince($0) }, bars: bars)
        let fromDate = Date(timeIntervalSince1970: TimeInterval(start))
        f.points = try ChartData.points(m, sourceID: sourceID, resolution: .summary(size), from: fromDate, to: to, in: db)
            .filter { $0.date >= fromDate }
        if let p = paired {
            f.pairedAverage = try average(p.id, adds: p.adds, start, b)
            f.pairedPoints = try ChartData.points(p, sourceID: sourceID, resolution: .summary(size), from: fromDate, to: to, in: db)
                .filter { $0.date >= fromDate }
        }
        if sourceID == 0 {
            f.sources = try String.fetchAll(db, sql: """
                SELECT s.name FROM summaries x JOIN sources s ON s.id = x.top_source
                WHERE x.measure_id = ? AND x.source_id = 0 AND x.size = 'day' AND x.bucket >= ? AND x.bucket < ?
                GROUP BY x.top_source ORDER BY count(*) DESC
                """, arguments: [m.id, start, b])
        } else if let name = try String.fetchOne(db, sql: "SELECT name FROM sources WHERE id = ?", arguments: [sourceID]) {
            f.sources = [name]
        }
        if f.average == nil, let last = try Int64.fetchOne(db, sql: """
            SELECT max(bucket) FROM summaries WHERE measure_id = ? AND source_id = ? AND size = 'day'
            """, arguments: [m.id, sourceID]) {
            f.lastData = Date(timeIntervalSince1970: TimeInterval(last))
        }
        if f.average == nil, sourceID == 0, try db.columns(in: "measures").contains(where: { $0.name == "parent_id" }) {
            f.apartWithData = try String.fetchAll(db, sql: """
                SELECT c.name FROM measures c
                WHERE c.parent_id = ? AND EXISTS (SELECT 1 FROM summaries x WHERE x.measure_id = c.id AND x.source_id = 0
                    AND x.size = 'day' AND x.bucket >= ? AND x.bucket < ? AND x.count > 0)
                ORDER BY c.name
                """, arguments: [m.id, start, b])
        }
        return f
    }

    /// The workouts tile: workouts a week, with a bar a week (or a month over long ranges).
    /// Workouts from different sources that overlap in time are one workout.
    public static func workouts(from: Date?, to: Date, sourceID: Int64, in db: Database) throws -> TileFigures {
        var f = TileFigures()
        let b = Int64(to.timeIntervalSince1970)
        let filter = sourceID == 0 ? "" : " AND device_id IN (SELECT id FROM devices WHERE source_id = \(sourceID))"
        let first = try Int64.fetchOne(db, sql: "SELECT min(start) FROM workouts WHERE 1 = 1" + filter) ?? b
        let a = from.map { Int64($0.timeIntervalSince1970) } ?? first
        // One workout recorded by several sources (a watch and a band, say) overlaps in time:
        // overlapping workouts count once.
        let rows = try Row.fetchAll(db, sql: "SELECT start, end FROM workouts WHERE start >= ? AND start < ?" + filter + " ORDER BY start",
                                    arguments: [from == nil ? a : a - (b - a), b])
        var starts: [Int64] = []
        var lastEnd = Int64.min
        for r in rows {
            let st: Int64 = r["start"], en: Int64 = r["end"]
            if st >= lastEnd { starts.append(st) }
            lastEnd = max(lastEnd, en)
        }
        let weeks = Double(b - a) / (7 * 86400)
        let inRange = starts.filter { $0 >= a }
        if weeks > 0, !inRange.isEmpty || from != nil { f.average = Double(inRange.count) / weeks }
        if from != nil {
            let before = starts.filter { $0 < a }.count
            if before > 0 { f.previousAverage = Double(before) / weeks }
        }
        // Bars: workouts in each week or month.
        let monthly = weeks > 60
        var cache = CalendarCache()
        var counts: [Int64: Int] = [:]
        for s in inRange {
            let day = cache.day(Summaries.hour(s))
            counts[monthly ? cache.month(day) : cache.week(day), default: 0] += 1
        }
        let per = monthly ? 30.44 / 7 : 1.0
        f.points = counts.keys.sorted().map { k in
            let v = Double(counts[k]!) / per
            return ChartPoint(date: Date(timeIntervalSince1970: TimeInterval(k)), value: v, low: v, high: v, source: 0)
        }
        f.sources = try String.fetchAll(db, sql: """
            SELECT s.name FROM workouts w JOIN devices d ON d.id = w.device_id JOIN sources s ON s.id = d.source_id
            WHERE w.start >= ? AND w.start < ?\(filter.replacingOccurrences(of: "AND device_id", with: "AND w.device_id"))
            GROUP BY s.id ORDER BY count(*) DESC
            """, arguments: [a, b])
        return f
    }
}

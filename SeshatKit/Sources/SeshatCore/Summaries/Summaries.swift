import Foundation
import GRDB

/// The prepared sizes a chart can read. Each holds min, max, sum, count and the days with data.
public enum SummarySize: String, CaseIterable, Sendable, Comparable {
    case hour, day, week, month

    /// Roughly how long one bucket is, for choosing a size.
    public var seconds: Double {
        switch self {
        case .hour: 3600
        case .day: 86400
        case .week: 7 * 86400
        case .month: 30.44 * 86400
        }
    }

    public static func < (a: SummarySize, b: SummarySize) -> Bool { a.seconds < b.seconds }
}

/// One aggregated bucket while summaries are built.
struct Bucket {
    var min = Double.infinity
    var max = -Double.infinity
    var sum = 0.0
    var count = 0
    var days = 0
    var top: Int64 = 0
    var topWeight = 0.0

    mutating func add(_ v: Double, weight: Double, source: Int64) {
        min = Swift.min(min, v); max = Swift.max(max, v); sum += v; count += 1
        if source == top { topWeight += weight } else if weight > topWeight { top = source; topWeight = weight }
    }

    mutating func absorb(_ b: Bucket) {
        min = Swift.min(min, b.min); max = Swift.max(max, b.max); sum += b.sum; count += b.count; days += b.days
        if b.top == top { topWeight += b.topWeight } else if b.topWeight > topWeight { top = b.top; topWeight = b.topWeight }
    }
}

/// Builds the `summaries` table: for each measure, an hour, day, week and month series for the
/// main line (source 0) and for each source alone. Charts and tiles read only these, never raw
/// records, except a chart zoomed in closer than an hour a point.
public enum Summaries {
    static let asleep: Set<String> = [
        "HKCategoryValueSleepAnalysisAsleep", "HKCategoryValueSleepAnalysisAsleepUnspecified",
        "HKCategoryValueSleepAnalysisAsleepCore", "HKCategoryValueSleepAnalysisAsleepDeep", "HKCategoryValueSleepAnalysisAsleepREM",
    ]
    static let sleepIdentifier = "HKCategoryTypeIdentifierSleepAnalysis"

    /// Rebuilds every measure. Called at the end of each import.
    public static func buildAll(_ db: Database) throws {
        let ids = try Int64.fetchAll(db, sql: "SELECT DISTINCT measure_id FROM measure_devices")
        var cache = CalendarCache()
        try db.execute(sql: "DELETE FROM summaries")
        for id in ids { try build(measureID: id, db, cache: &cache, clear: false) }
    }

    /// Rebuilds one measure, after its merge order changes.
    public static func build(measureID: Int64, _ db: Database) throws {
        var cache = CalendarCache()
        try build(measureID: measureID, db, cache: &cache, clear: true)
    }

    public static func build(_ measure: MergedMeasure, _ db: Database) throws {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
        try build(measureID: id, db)
    }

    static func build(measureID: Int64, _ db: Database, cache: inout CalendarCache, clear: Bool) throws {
        guard let m = try Row.fetchOne(db, sql: "SELECT identifier, kind FROM measures WHERE id = ?", arguments: [measureID]) else { return }
        let identifier = KeptApart.base(m["identifier"])
        let scope = try KeptApart.scope(measureID: measureID, db)
        let kind = MeasureKind(rawValue: m["kind"]) ?? .reading
        guard kind != .correlation else { return }
        if clear { try db.execute(sql: "DELETE FROM summaries WHERE measure_id = ?", arguments: [measureID]) }


        // 1. Every source alone, by hour.
        var perSource: [Int64: [Int64: Bucket]] = [:]
        let sourceOf = try Devices.sourceOf(db)
        // Devices in a combined source also get a line of their own, under minus the device's id,
        // so the chart can draw one device of a combined source (EXPL-02A).
        let combined = Set(try Int64.fetchAll(db, sql: """
            SELECT d.id FROM devices d JOIN measure_devices md ON md.device_id = d.id AND md.measure_id = ?
            WHERE d.source_id IN (SELECT d2.source_id FROM devices d2 JOIN measure_devices m2 ON m2.device_id = d2.id AND m2.measure_id = ?
                                  GROUP BY d2.source_id HAVING count(*) > 1)
            """, arguments: [measureID, measureID]))
        // Devices left out ("Used" off on the device or its source) are left out of every line.
        let used = Set(try SourceOrder.flatOrder(db)).subtracting(scope.leftOut)
        // A running total's per-source lines end where the Totals feed takes over.
        let cut: Int64 = FeedJoin.isRunningTotal(identifier) ? (try FeedJoin.joinHour(db) ?? .max) : .max
        let cursor = try Row.fetchCursor(db, sql: "SELECT device_id, start, end, value FROM records WHERE measure_id = ?", arguments: [scope.records])
        while let row = try cursor.next() {
            let device: Int64 = row[0], start: Int64 = row[1], end: Int64 = row[2]
            guard used.contains(device) else { continue }
            let source = sourceOf[device] ?? device
            let lines = combined.contains(device) ? [source, -device] : [source]
            for line in lines {
                switch kind {
                case .reading:
                    guard let v = row[3] as Double? else { continue }
                    perSource[line, default: [:]][hour(start), default: Bucket()].add(v, weight: 1, source: source)
                case .total:
                    guard let v = row[3] as Double? else { continue }
                    guard start < cut else { continue }
                    spread(v, start, end, source) { h, part in
                        if h < cut { perSource[line, default: [:]][h, default: Bucket()].add(part, weight: part, source: source) }
                    }
                case .category:
                    if identifier == sleepIdentifier {
                        // Hours asleep, put on the hour the stretch ends, so a night counts for the morning it ends.
                        guard let v = row[3] as String?, asleep.contains(v), end > start else { continue }
                        let hours = Double(end - start) / 3600
                        perSource[line, default: [:]][sleepHour(end), default: Bucket()].add(hours, weight: hours, source: source)
                    } else {
                        perSource[line, default: [:]][hour(start), default: Bucket()].add(1, weight: 1, source: source)
                    }
                case .correlation:
                    continue
                }
            }
        }

        // 2. The main line, by hour, from the merge.
        var main: [Int64: Bucket] = [:]
        let mergeKind = MergeKind.of(identifier)
        let rows = try Row.fetchCursor(db, sql: mergeKind == .stretch
            ? "SELECT m.start, m.end, m.value, m.source_id, m.category, r.start FROM merged m LEFT JOIN records r ON r.id = m.record_id WHERE m.measure_id = ?"
            : "SELECT start, end, value, source_id, category FROM merged WHERE measure_id = ?", arguments: [measureID])
        while let r = try rows.next() {
            let start: Int64 = r[0], end: Int64 = r[1], v: Double = r[2], source: Int64 = r[3]
            switch mergeKind {
            case .total:
                spread(v, start, end, source) { h, part in main[h, default: Bucket()].add(part, weight: part, source: source) }
            case .daily:
                main[hour(start), default: Bucket()].add(v, weight: 1, source: source)
            case .readings:
                main[hour(start), default: Bucket()].add(kind == .category ? 1 : v, weight: 1, source: source)
            case .stretch:
                if identifier == sleepIdentifier {
                    // Hours asleep, for the night each piece belongs to, as for one source alone.
                    guard let stage = r[4] as String?, asleep.contains(stage), end > start else { continue }
                    let hours = Double(end - start) / 3600
                    main[sleepHour(end), default: Bucket()].add(hours, weight: hours, source: source)
                } else if (r[5] as Int64?) == start {
                    // A session, counted once, where its own start was kept.
                    main[hour(start), default: Bucket()].add(1, weight: 1, source: source)
                }
            }
        }

        // 3. Roll each series up and write it.
        let insert = try db.makeStatement(sql: """
            INSERT INTO summaries (measure_id, source_id, size, bucket, min, max, sum, count, days, top_source)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            """)
        func write(_ sourceID: Int64, _ hours: [Int64: Bucket]) throws {
            var days: [Int64: Bucket] = [:]
            for (h, b) in hours {
                // Readings: a day is the average of its hours, so a workout's burst of readings
                // doesn't outweigh the rest of the day.
                var piece = b
                if kind == .reading { piece.sum = b.sum / Double(b.count); piece.count = 1 }
                var d = days[cache.day(h)] ?? Bucket(); d.absorb(piece); days[cache.day(h)] = d
            }
            for k in days.keys { days[k]!.days = 1 }
            var weeks: [Int64: Bucket] = [:], months: [Int64: Bucket] = [:]
            for (d, b) in days {
                weeks[cache.week(d), default: Bucket()].absorb(b)
                months[cache.month(d), default: Bucket()].absorb(b)
            }
            for (size, buckets) in [(SummarySize.hour, hours), (.day, days), (.week, weeks), (.month, months)] {
                for (key, b) in buckets {
                    try insert.execute(arguments: [measureID, sourceID, size.rawValue, key, b.min, b.max, b.sum, b.count, b.days, b.top])
                }
            }
        }
        try write(0, main)
        for (source, hours) in perSource { try write(source, hours) }
    }

    @inline(__always) static func hour(_ t: Int64) -> Int64 { Merger.floorDiv(t, 3600) * 3600 }

    /// Where sleep that ends at `end` is counted: the hour it ends, so a night counts for the
    /// morning it ends; but sleep ending from 18:00 on belongs to the night ahead, so it goes to
    /// the first hour of the next day. A night's early stages, before midnight, then count with
    /// the rest of that night.
    static func sleepHour(_ end: Int64) -> Int64 {
        let h = hour(end - 1)
        let day = Merger.dayStart(h)
        return h - day >= sleepDayStartsAt ? Merger.dayEnd(day) : h
    }
    /// Sleep from 18:00 counts for the next day.
    static let sleepDayStartsAt: Int64 = 18 * 3600

    /// Shares a running-total record across the hours it covers, in proportion to time.
    @inline(__always) static func spread(_ v: Double, _ start: Int64, _ end: Int64, _ source: Int64, _ add: (Int64, Double) -> Void) {
        if end <= start { add(hour(start), v); return }
        let length = Double(end - start)
        var h = hour(start)
        while h < end {
            let a = max(start, h), b = min(end, h + 3600)
            add(h, v * Double(b - a) / length)
            h += 3600
        }
    }
}

/// Local day, week and month starts for hour and day keys, computed once each.
struct CalendarCache {
    private var days: [Int64: Int64] = [:]
    private var weeks: [Int64: Int64] = [:]
    private var months: [Int64: Int64] = [:]

    mutating func day(_ hour: Int64) -> Int64 {
        if let d = days[hour] { return d }
        let d = Merger.dayStart(hour); days[hour] = d; return d
    }

    mutating func week(_ day: Int64) -> Int64 {
        if let w = weeks[day] { return w }
        let date = Date(timeIntervalSince1970: TimeInterval(day) + 43200)
        let w = Int64(Merger.calendar.dateInterval(of: .weekOfYear, for: date)!.start.timeIntervalSince1970)
        weeks[day] = w; return w
    }

    mutating func month(_ day: Int64) -> Int64 {
        if let m = months[day] { return m }
        let date = Date(timeIntervalSince1970: TimeInterval(day) + 43200)
        let m = Int64(Merger.calendar.dateInterval(of: .month, for: date)!.start.timeIntervalSince1970)
        months[day] = m; return m
    }
}

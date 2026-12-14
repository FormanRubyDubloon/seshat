import Foundation
import GRDB

/// The metrics that can be checked against Apple Health on the check screen.
public enum MergedMeasure: String, CaseIterable, Sendable, Identifiable {
    case steps = "HKQuantityTypeIdentifierStepCount"
    case restingHeartRate = "HKQuantityTypeIdentifierRestingHeartRate"
    case activeEnergy = "HKQuantityTypeIdentifierActiveEnergyBurned"
    case sleep = "HKCategoryTypeIdentifierSleepAnalysis"
    case heartRate = "HKQuantityTypeIdentifierHeartRate"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .steps: "Steps"
        case .restingHeartRate: "Resting Heart Rate"
        case .activeEnergy: "Active Energy"
        case .sleep: "Sleep"
        case .heartRate: "Heart Rate"
        }
    }
    /// The figure compared, in Apple Health's terms.
    public var figure: String {
        switch self {
        case .steps: "the day's total"
        case .restingHeartRate: "the day's value"
        case .activeEnergy: "the day's total"
        case .sleep: "time asleep, for the night ending that morning"
        case .heartRate: "the day's average"
        }
    }
    public var unit: String {
        switch self {
        case .steps: "steps"
        case .restingHeartRate, .heartRate: "bpm"
        case .activeEnergy: "kcal"
        case .sleep: "min"
        }
    }
    public var kind: MergeKind { MergeKind.of(rawValue) }
}

/// Merges sources into one series per metric, as Apple Health does, using the one priority order
/// turned into a flat list of devices (`SourceOrder.flatOrder`), by the metric's kind (`MergeKind`).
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

    /// The rule readings are merged by. See `ReadingsRule`.
    public static var readingsRule: ReadingsRule = .keepAll

    /// Merges every metric by the one order. Called at the end of each import and after any change
    /// to the order.
    public static func mergeAll(_ db: Database) throws {
        try KeptApart.sync(db)
        let order = try SourceOrder.flatOrder(db)
        try db.execute(sql: "DELETE FROM merged")
        for row in try Row.fetchAll(db, sql: """
            SELECT id, identifier FROM measures WHERE kind != 'correlation' AND id IN (SELECT measure_id FROM measure_devices)
            """) {
            try merge(measureID: row[0], identifier: row[1], order: order, clear: false, db)
        }
    }

    public static func merge(_ measure: MergedMeasure, in database: AppDatabase) throws {
        try database.pool.write { db in try merge(measure, db) }
    }

    static func merge(_ measure: MergedMeasure, _ db: Database) throws {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
        try merge(measureID: id, db)
    }

    /// Merges one metric by the one order.
    public static func merge(measureID: Int64, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT identifier, kind FROM measures WHERE id = ?", arguments: [measureID]),
              (row["kind"] as String) != MeasureKind.correlation.rawValue else { return }
        try merge(measureID: measureID, identifier: row["identifier"], order: try SourceOrder.flatOrder(db), clear: true, db)
    }

    /// Merges one metric by `order`, a flat list of devices, highest first (section 5 of the second
    /// brief). Devices left out of the list are left out of the merge.
    static func merge(_ measure: MergedMeasure, order: [Int64], _ db: Database) throws {
        guard let id = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [measure.rawValue]) else { return }
        try merge(measureID: id, identifier: measure.rawValue, order: order, clear: true, db)
    }

    /// `window` limits the merge to records that touch it, and `everySource` merges in sources kept
    /// apart too: both for checking one day against Apple Health, which merges every source.
    static func merge(measureID: Int64, identifier: String, order: [Int64], clear: Bool,
                      window: ClosedRange<Int64>? = nil, everySource: Bool = false, _ db: Database) throws {
        if clear { try db.execute(sql: "DELETE FROM merged WHERE measure_id = ?", arguments: [measureID]) }
        let w = window.map { " AND start <= \($0.upperBound) AND end >= \($0.lowerBound)" } ?? ""
        // A kept-apart metric merges its parent's records from its own source's devices; a metric
        // with sources kept apart leaves their devices out.
        let identifier = KeptApart.base(identifier)
        let scope = try KeptApart.scope(measureID: measureID, db)
        let from = scope.records
        let kind = MergeKind.of(identifier)
        try db.execute(sql: "UPDATE measures SET merge_kind = ? WHERE id = ?", arguments: [kind.rawValue, measureID])
        let withRecords = Set(try Int64.fetchAll(db, sql: "SELECT device_id FROM measure_devices WHERE measure_id = ?", arguments: [measureID]))
        let devices = order.filter { withRecords.contains($0) && (everySource || !scope.leftOut.contains($0)) }
        let sourceOf = try Devices.sourceOf(db)
        let skip = try gapSkip(from: from, kind: kind, devices: devices, gapsOnly: everySource ? [] : scope.gapsOnly, w, db)
        switch kind {
        case .total:
            try mergeTotal(measureID: measureID, from: from, devices: devices, sourceOf: sourceOf, skip: skip, w, db)
            // After the join the Totals feed gives Apple Health's own total, which can't be split by
            // source: the metric takes it, and a kept-apart metric ends there.
            if FeedJoin.isRunningTotal(identifier) {
                if scope.isApart { try FeedJoin.cut(measureID: measureID, db) } else { try FeedJoin.apply(measureID: measureID, db) }
            }
        case .daily: try mergeDaily(measureID: measureID, from: from, devices: devices, sourceOf: sourceOf, skip: skip, w, db)
        case .readings: try mergeReadings(measureID: measureID, from: from, devices: devices, sourceOf: sourceOf, rule: readingsRule, skip: skip, w, db)
        case .stretch: try mergeStretch(measureID: measureID, from: from, identifier: identifier, devices: devices, sourceOf: sourceOf, skip: skip, w, db)
        }
    }

    /// Says whether to skip a record: (device, start, end).
    typealias Skip = (Int64, Int64, Int64) -> Bool

    /// The day a record counts on: a stretch (a night's sleep) on the day it ends, anything else on
    /// the day it starts.
    static func countingDay(kind: MergeKind, start: Int64, end: Int64) -> Int64 {
        dayStart(kind == .stretch ? max(start, end - 1) : start)
    }

    /// For sources that only fill gaps: skip their records on days any other device in the merge
    /// has data, so two sources measuring the same thing are never mixed within one day.
    static func gapSkip(from: Int64, kind: MergeKind, devices: [Int64], gapsOnly: Set<Int64>, _ w: String, _ db: Database) throws -> Skip? {
        let gap = Set(devices).intersection(gapsOnly)
        guard !gap.isEmpty else { return nil }
        let full = devices.filter { !gap.contains($0) }
        guard !full.isEmpty else { return nil }
        var covered = Set<Int64>()
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT start, end FROM records WHERE measure_id = ? AND device_id IN (\(full.map(String.init).joined(separator: ",")))\(w)
            """, arguments: [from])
        while let row = try cursor.next() {
            covered.insert(countingDay(kind: kind, start: row[0], end: row[1]))
        }
        // Each empty day goes to one gap-filling source, the highest with data that day, so two
        // of them don't mix either.
        let sourceOf = try Devices.sourceOf(db)
        var owner: [Int64: Int64] = [:]
        for device in devices where gap.contains(device) {
            let source = sourceOf[device] ?? device
            for row in try Row.fetchAll(db, sql: "SELECT start, end FROM records WHERE measure_id = ? AND device_id = ?\(w)", arguments: [from, device]) {
                let d = countingDay(kind: kind, start: row[0], end: row[1])
                if !covered.contains(d), owner[d] == nil { owner[d] = source }
            }
        }
        return { device, start, end in
            guard gap.contains(device) else { return false }
            let d = countingDay(kind: kind, start: start, end: end)
            return covered.contains(d) || owner[d] != (sourceOf[device] ?? device)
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

    private static func mergeTotal(measureID: Int64, from: Int64, devices: [Int64], sourceOf: [Int64: Int64], skip: Skip? = nil, _ w: String = "", _ db: Database) throws {
        var owner: [Int64: Int] = [:]   // slot -> rank of the device that has it
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id, device_id, record_id) VALUES (?,?,?,?,?,?,?)")
        for (rank, device) in devices.enumerated() {
            let source = sourceOf[device] ?? device
            let records = try Row.fetchAll(db, sql: """
                SELECT id, start, end, value FROM records
                WHERE measure_id = ? AND device_id = ? AND typeof(value) IN ('real', 'integer')\(w)
                ORDER BY start
                """, arguments: [from, device]).map { (id: $0[0] as Int64, start: $0[1] as Int64, end: $0[2] as Int64, value: $0[3] as Double) }
                .filter { r in skip.map { !$0(device, r.start, r.end) } ?? true }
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

    private static func mergeDaily(measureID: Int64, from: Int64, devices: [Int64], sourceOf: [Int64: Int64], skip: Skip? = nil, _ w: String = "", _ db: Database) throws {
        let rank = Dictionary(uniqueKeysWithValues: devices.enumerated().map { ($1, $0) })
        // A watch revises its estimate through the day and writes each revision as a record that
        // starts at the same moment and ends later. Apple Health shows the latest, so the highest
        // device's record that ends last is the day's value, not an average of the revisions.
        struct Best { var rank: Int, device: Int64, id: Int64, end: Int64, value: Double }
        var best: [Int64: Best] = [:]
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT device_id, start, end, value, id FROM records WHERE measure_id = ? AND typeof(value) IN ('real', 'integer')\(w)
            """, arguments: [from])
        while let row = try cursor.next() {
            let device: Int64 = row[0], start: Int64 = row[1], end: Int64 = row[2], value: Double = row[3], id: Int64 = row[4]
            guard let r = rank[device] else { continue }
            if let skip, skip(device, start, end) { continue }
            let day = dayStart(start)
            let candidate = Best(rank: r, device: device, id: id, end: end, value: value)
            if let b = best[day] {
                if r < b.rank || (r == b.rank && (end > b.end || (end == b.end && id > b.id))) { best[day] = candidate }
            } else {
                best[day] = candidate
            }
        }
        let insert = try db.makeStatement(sql: "INSERT INTO merged (measure_id, start, end, value, source_id, device_id, record_id) VALUES (?,?,?,?,?,?,?)")
        for (day, b) in best.sorted(by: { $0.key < $1.key }) {
            try insert.execute(arguments: [measureID, day, dayEnd(day), b.value, sourceOf[b.device] ?? b.device, b.device, b.id])
        }
    }

    /// Readings: every reading from every used device, except that in a minute where two devices
    /// have readings, only the higher one's are kept (`.higherSourcePerMinute`), or every reading
    /// (`.keepAll`). Text values (stand hours, events) are kept as their text, with a value of 1.
    private static func mergeReadings(measureID: Int64, from: Int64, devices: [Int64], sourceOf: [Int64: Int64], rule: ReadingsRule, skip: Skip? = nil, _ w: String = "", _ db: Database) throws {
        let rank = Dictionary(uniqueKeysWithValues: devices.enumerated().map { ($1, $0) })
        let insert = try db.makeStatement(sql: """
            INSERT INTO merged (measure_id, start, end, value, source_id, device_id, record_id, category) VALUES (?,?,?,?,?,?,?,?)
            """)
        struct R { var id: Int64, device: Int64, start: Int64, end: Int64, value: DatabaseValue, rank: Int }
        var minute: Int64 = .min
        var group: [R] = []
        func flush() throws {
            guard !group.isEmpty else { return }
            let best = group.map(\.rank).min()!
            for r in group where rule == .keepAll || r.rank == best {
                let number: Double? = Double.fromDatabaseValue(r.value)
                let text: String? = number == nil ? String.fromDatabaseValue(r.value) : nil
                try insert.execute(arguments: [measureID, r.start, r.end, number ?? 1, sourceOf[r.device] ?? r.device, r.device, r.id, text])
            }
            group.removeAll(keepingCapacity: true)
        }
        let cursor = try Row.fetchCursor(db, sql: "SELECT id, device_id, start, end, value FROM records WHERE measure_id = ?\(w) ORDER BY start", arguments: [from])
        while let row = try cursor.next() {
            let device: Int64 = row[1]
            guard let r = rank[device] else { continue }
            let start: Int64 = row[2]
            if let skip, skip(device, start, row[3]) { continue }
            let m = floorDiv(start, 60)
            if m != minute { try flush(); minute = m }
            group.append(R(id: row[0], device: device, start: start, end: row[3], value: row[4], rank: r))
        }
        try flush()
    }

    /// Which layer of a stretch metric a record belongs to. Sleep has three that are merged apart:
    /// asleep (with stages), awake, and time in bed. Other stretches have one.
    ///
    /// Awake is apart from asleep because that is what matches the Health app: a watch's short
    /// awake spells do not hide a band's sleep at the same moments.
    static func layer(_ identifier: String, _ value: String?) -> Int {
        guard identifier == Summaries.sleepIdentifier else { return 0 }
        switch value {
        case "HKCategoryValueSleepAnalysisInBed": return 1
        case "HKCategoryValueSleepAnalysisAwake": return 2
        default: return 0
        }
    }

    /// Stretches of time: each moment belongs to the highest device that covers it, and its value
    /// (a sleep stage, awake) comes from that device. Merged in exact time, not quarter hours.
    /// The merged value is the piece's length in minutes.
    private static func mergeStretch(measureID: Int64, from: Int64, identifier: String, devices: [Int64], sourceOf: [Int64: Int64], skip: Skip? = nil, _ w: String = "", _ db: Database) throws {
        let insert = try db.makeStatement(sql: """
            INSERT INTO merged (measure_id, start, end, value, source_id, device_id, record_id, category) VALUES (?,?,?,?,?,?,?,?)
            """)
        var owned: [Int: [(Int64, Int64)]] = [:]   // layer -> disjoint, sorted stretches already taken
        for device in devices {
            let source = sourceOf[device] ?? device
            for row in try Row.fetchAll(db, sql: """
                SELECT id, start, end, value FROM records WHERE measure_id = ? AND device_id = ? AND end > start\(w) ORDER BY start
                """, arguments: [from, device]) {
                let id: Int64 = row[0], start: Int64 = row[1], end: Int64 = row[2]
                if let skip, skip(device, start, end) { continue }
                let value: String? = String.fromDatabaseValue(row[3])
                let l = layer(identifier, value)
                // Higher devices' stretches are taken, and so are this device's earlier ones, so a
                // device's own overlapping records count once.
                for (a, b) in subtract((start, end), owned[l] ?? []) {
                    try insert.execute(arguments: [measureID, a, b, Double(b - a) / 60, source, device, id, value])
                }
                add((start, end), to: &owned[l, default: []])
            }
        }
    }

    /// Adds a stretch to a sorted, disjoint list, joining any it touches.
    static func add(_ span: (Int64, Int64), to list: inout [(Int64, Int64)]) {
        var lo = 0, hi = list.count
        while lo < hi { let mid = (lo + hi) / 2; if list[mid].1 < span.0 { lo = mid + 1 } else { hi = mid } }
        var end = lo
        var joined = span
        while end < list.count, list[end].0 <= span.1 {
            joined = (min(joined.0, list[end].0), max(joined.1, list[end].1))
            end += 1
        }
        list.replaceSubrange(lo..<end, with: [joined])
    }

    /// The parts of `span` that none of `owned` (sorted, disjoint) covers.
    static func subtract(_ span: (Int64, Int64), _ owned: [(Int64, Int64)]) -> [(Int64, Int64)] {
        var out: [(Int64, Int64)] = []
        var cursor = span.0
        // First stretch that ends after the span starts.
        var lo = 0, hi = owned.count
        while lo < hi { let mid = (lo + hi) / 2; if owned[mid].1 <= span.0 { lo = mid + 1 } else { hi = mid } }
        var i = lo
        while i < owned.count, owned[i].0 < span.1 {
            if owned[i].0 > cursor { out.append((cursor, owned[i].0)) }
            cursor = max(cursor, owned[i].1)
            i += 1
        }
        if cursor < span.1 { out.append((cursor, span.1)) }
        return out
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

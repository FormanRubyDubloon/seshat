import Foundation
import GRDB

/// The check run after the first import and whenever a new source appears: for each metric with
/// more than one source, does each source measure the same thing as the metric's main source?
///
/// The rule (Isaac, 14 Dec): data that would be counted twice, or that doesn't measure the same
/// thing, is never combined in one metric. So each other source is either
///
/// - **merged**: the same measure, filling the main source's gaps;
/// - **left out**: a copy of another source's data, a running total written as day-long records,
///   time in bed counted as sleep, or a second source measuring the same thing when one is chosen; or
/// - **a metric of its own**, named for what it measures: "Workout heart rate (WHOOP)", "Overnight
///   blood oxygen (WHOOP)", "Heart rate at blood pressure check (Withings)".
///
/// Everything comes from the records: labels, record lengths, readings a day, and whether readings
/// fall inside workouts, inside the source's own sleep, or at the same second as another metric.
/// Similar values prove nothing: a nightly average and spot readings can agree within a point.
public enum SourceReview {
    /// Why a source gets its suggestion.
    public enum Finding: String, Sendable, Hashable {
        case copies, longRecords, inBedOnly, workouts, overnight, alongside, sameMeasure, otherKind
    }

    /// One source of one metric, with what the check suggests.
    public struct Row: Sendable, Hashable, Identifiable {
        public var id: String { "\(metricID)-\(sourceID)" }
        public var metricID: Int64
        public var metric: String
        public var group: String
        public var sourceID: Int64
        public var source: String
        public var current: KeptApart.Use
        public var suggested: KeptApart.Use
        /// For a metric of its own.
        public var suggestedName: String?
        public var finding: Finding
        public var reason: String
        /// The metric's main source, when this row competes with it for the same measure: picking
        /// this row as the main one leaves that source out instead.
        public var rivalID: Int64?
        public var rival: String?
        /// Not obvious from the data: the user should choose.
        public var needsChoice: Bool
    }

    // MARK: Pending

    /// Whether the database has come as far as v15.
    static func exists(_ db: Database) throws -> Bool { try db.tableExists("source_reviews") }

    /// The rows to confirm: those for sources not yet confirmed for their metric. Empty when there
    /// is nothing to ask. Takes a few seconds on a large export: run it off the main thread.
    public static func pending(in database: AppDatabase) throws -> [Row] {
        try database.pool.read { db in
            guard try exists(db) else { return [] }
            let done = Set(try Row_.fetchAll(db, sql: "SELECT measure_id, source_id FROM source_reviews").map { "\($0[0] as Int64)-\($0[1] as Int64)" })
            let pairs = try currentPairs(db).filter { !done.contains($0) }
            guard !pairs.isEmpty else { return [] }
            let metrics = Set(pairs.compactMap { Int64($0.split(separator: "-")[0]) })
            return try rows(metrics: metrics, db).filter { pairs.contains($0.id) }
        }
    }

    /// Every metric's rows, confirmed or not: for Settings and the command line.
    public static func all(in database: AppDatabase) throws -> [Row] {
        try database.pool.read { db in try rows(metrics: nil, db) }
    }

    /// Every (metric, source) with records now, as "metric-source".
    static func currentPairs(_ db: Database) throws -> Set<String> {
        Set(try Row_.fetchAll(db, sql: """
            SELECT DISTINCT md.measure_id, d.source_id FROM measure_devices md
            JOIN devices d ON d.id = md.device_id JOIN measures m ON m.id = md.measure_id
            WHERE m.parent_id IS NULL AND d.source_id IS NOT NULL AND m.kind != 'correlation'
            """).map { "\($0[0] as Int64)-\($0[1] as Int64)" })
    }

    /// Applies the choices: how each source takes part, and the names of metrics of their own.
    /// Every metric and source there is now counts as confirmed, so only new ones are asked about.
    /// Returns the metrics to merge again.
    @discardableResult
    public static func apply(_ choices: [(row: Row, use: KeptApart.Use, name: String?)], in database: AppDatabase) throws -> Set<Int64> {
        var touched: Set<Int64> = []
        for c in choices {
            if c.use != c.row.current {
                touched.formUnion(try KeptApart.setUse(c.use, measureID: c.row.metricID, sourceID: c.row.sourceID, in: database))
            }
            if c.use == .separate, let name = c.name {
                try KeptApart.rename(measureID: c.row.metricID, sourceID: c.row.sourceID, to: name, in: database)
            }
        }
        try markAllConfirmed(shown: choices.map(\.row), in: database)
        return touched
    }

    /// Counts as confirmed the rows just shown, and every other metric and source with a month or
    /// more of data. A source newer than that is checked again as its data grows, since the check
    /// needs 30 shared days to tell two sources of the same measure apart.
    public static func markAllConfirmed(shown: [Row] = [], in database: AppDatabase) throws {
        try database.pool.write { db in
            guard try exists(db) else { return }
            for r in shown {
                try db.execute(sql: "INSERT OR IGNORE INTO source_reviews (measure_id, source_id) VALUES (?, ?)", arguments: [r.metricID, r.sourceID])
            }
            try db.execute(sql: """
                INSERT OR IGNORE INTO source_reviews (measure_id, source_id)
                SELECT md.measure_id, d.source_id FROM measure_devices md JOIN devices d ON d.id = md.device_id
                JOIN measures m ON m.id = md.measure_id WHERE m.parent_id IS NULL AND d.source_id IS NOT NULL
                GROUP BY md.measure_id, d.source_id
                HAVING max(md.last) - min(md.first) >= 30 * 86400
                """)
        }
    }

    // MARK: The check

    private typealias Row_ = GRDB.Row

    struct Interval { var start: Int64; var end: Int64 }

    /// Whether `t` falls inside one of `spans` (sorted by start, merged so they don't overlap).
    static func inside(_ t: Int64, _ spans: [Interval]) -> Bool {
        var lo = 0, hi = spans.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if spans[mid].end < t { lo = mid + 1 } else if spans[mid].start > t { hi = mid - 1 } else { return true }
        }
        return false
    }

    static func merged(_ raw: [Interval]) -> [Interval] {
        var out: [Interval] = []
        for i in raw.sorted(by: { $0.start < $1.start }) {
            if let last = out.last, i.start <= last.end { out[out.count - 1].end = max(last.end, i.end) } else { out.append(i) }
        }
        return out
    }

    static let asleepValues = Summaries.asleep

    static func rows(metrics: Set<Int64>?, _ db: Database) throws -> [Row] {
        let order = try SourceOrder.order(db)
        let position = Dictionary(order.map { ($0.sourceID, $0.position) }, uniquingKeysWith: { a, _ in a })
        let kinds = Dictionary(order.map { ($0.sourceID, $0.kind) }, uniquingKeysWith: { a, _ in a })
        let names = Dictionary(order.map { ($0.sourceID, $0.name) }, uniquingKeysWith: { a, _ in a })
        let used = Set(order.filter(\.used).map(\.sourceID))
        let sourceOf = try Devices.sourceOf(db)

        // Metrics with more than one source.
        var bySource: [Int64: Set<Int64>] = [:]
        for r in try Row_.fetchAll(db, sql: """
            SELECT DISTINCT md.measure_id, d.source_id FROM measure_devices md JOIN devices d ON d.id = md.device_id
            JOIN measures m ON m.id = md.measure_id WHERE m.parent_id IS NULL AND m.kind != 'correlation' AND d.source_id IS NOT NULL
            """) {
            let m: Int64 = r[0], s: Int64 = r[1]
            if let metrics, !metrics.contains(m) { continue }
            if used.contains(s) { bySource[m, default: []].insert(s) }
        }
        let candidates = bySource.filter { $0.value.count > 1 }
        guard !candidates.isEmpty else { return [] }

        let profiles = try SourceProfiles.profiles(measureIDs: Set(candidates.keys), db)
        let info = Dictionary(uniqueKeysWithValues: try Row_.fetchAll(db, sql: "SELECT id, identifier, name, group_name, kind FROM measures WHERE parent_id IS NULL").map {
            ($0["id"] as Int64, (identifier: $0["identifier"] as String, name: $0["name"] as String, group: ($0["group_name"] as String?) ?? "", kind: $0["kind"] as String))
        })
        let apart = Set(try Row_.fetchAll(db, sql: "SELECT measure_id, source_id FROM kept_apart").map { "\($0[0] as Int64)-\($0[1] as Int64)" })
        let leftOut = try KeptApart.hasLeftOut(db)
            ? Set(try Row_.fetchAll(db, sql: "SELECT measure_id, source_id FROM left_out").map { "\($0[0] as Int64)-\($0[1] as Int64)" }) : []
        let gapFill = try KeptApart.hasGapFill(db)
            ? Set(try Row_.fetchAll(db, sql: "SELECT measure_id, source_id FROM gap_fill").map { "\($0[0] as Int64)-\($0[1] as Int64)" }) : []
        func current(_ m: Int64, _ s: Int64) -> KeptApart.Use {
            let key = "\(m)-\(s)"
            return apart.contains(key) ? .separate : leftOut.contains(key) ? .leftOut : gapFill.contains(key) ? .fillsGaps : .merged
        }

        // Workouts, and each source's own sleep, as time spans.
        let workouts = merged(try Row_.fetchAll(db, sql: "SELECT start, end FROM workouts").map { Interval(start: $0[0], end: $0[1]) })
        var sleepOf: [Int64: [Interval]] = [:]
        if let sleep = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [Summaries.sleepIdentifier]) {
            var raw: [Int64: [Interval]] = [:]
            for r in try Row_.fetchAll(db, sql: "SELECT device_id, start, end, value FROM records WHERE measure_id = ?", arguments: [sleep]) {
                let value = (r["value"] as String?) ?? ""
                guard asleepValues.contains(value) || value.hasSuffix("InBed") else { continue }
                let device: Int64 = r["device_id"], start: Int64 = r["start"], end: Int64 = r["end"]
                let source = sourceOf[device] ?? device
                // Half an hour either side: a nightly value is often stamped at waking.
                raw[source, default: []].append(Interval(start: start - 1800, end: end + 1800))
            }
            sleepOf = raw.mapValues(merged)
        }

        var out: [Row] = []
        for (m, sources) in candidates {
            guard let meta = info[m] else { continue }
            let mergeKind = MergeKind.of(meta.identifier)
            let ranked = sources.sorted { (position[$0] ?? .max) < (position[$1] ?? .max) }
            // The main source: the highest in the order that is in the metric's merge.
            guard let main = ranked.first(where: { current(m, $0) == .merged }) ?? ranked.first else { continue }
            let mainProfile = profiles[m]?[main]
            let isSleep = meta.identifier == Summaries.sleepIdentifier
            let mainStaged = mainProfile.map { p in ["AsleepCore", "AsleepDeep", "AsleepREM"].contains { p.values[$0] != nil } } ?? false
            let metricLower = meta.name.prefix(1).lowercased() + meta.name.dropFirst()

            var dayCache: [Int64: Set<Int64>] = [:]
            func days(_ source: Int64) throws -> Set<Int64> {
                if let d = dayCache[source] { return d }
                let d = try daysOf(measureID: m, source: source, kind: mergeKind, db)
                dayCache[source] = d
                return d
            }
            for s in ranked where s != main {
                guard let p = profiles[m]?[s] else { continue }
                let source = names[s] ?? ""
                func row(_ use: KeptApart.Use, _ finding: Finding, _ reason: String, name: String? = nil,
                         rival: Int64? = nil, choice: Bool = false) -> Row {
                    Row(metricID: m, metric: meta.name, group: meta.group, sourceID: s, source: source, current: current(m, s),
                        suggested: use, suggestedName: name.map { "\($0) (\(source))" }, finding: finding, reason: reason,
                        rivalID: rival, rival: rival.flatMap { names[$0] }, needsChoice: choice)
                }
                let mainName = names[main] ?? "the main source"

                // 1. Copies of another source, labelled as passed on through Apple Health.
                let copied = try relayed(measureID: m, source: s, db)
                if copied.count * 5 >= p.records, copied.count > 0 {
                    out.append(row(.leftOut, .copies,
                        "\(pct(copied.count, p.records)) of its records say they came from \(copied.device ?? "another device") through Apple Health, so they would count that device twice."))
                    continue
                }
                // 2. A running total written as day-long records.
                if mergeKind == .total, p.writesLongRecords {
                    out.append(row(.leftOut, .longRecords,
                        "Writes \(metricLower) as day-long records (\(pct(p.longRecords, p.records)) last 12 hours or more). Apple Health adds a record like that on top of other sources, so it can't share a metric with \(mainName)."))
                    continue
                }
                // 3. Time in bed only, in sleep.
                if isSleep, !p.values.isEmpty, p.values.keys.allSatisfy({ $0 == "InBed" }) {
                    out.append(row(.leftOut, .inBedOnly, "Records only time in bed, not sleep."))
                    continue
                }
                // A watch and a phone are Apple's own pair: the phone fills the watch's gaps, as in
                // Apple Health, and they always write some metrics together (steps and distance).
                if [DeviceKind.watch.rawValue, DeviceKind.phone.rawValue].contains(kinds[s] ?? "") { continue }
                // 4–6. When its readings are taken.
                let times = try Int64.fetchAll(db, sql: """
                    SELECT r.start FROM records r JOIN devices d ON d.id = r.device_id WHERE r.measure_id = ? AND d.source_id = ?
                    """, arguments: [m, s])
                // Inside a workout by time, or labelled as a workout's in its sync id ("…/workout/…").
                let labelled = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM records r JOIN devices d ON d.id = r.device_id
                    WHERE r.measure_id = ? AND d.source_id = ? AND json_extract(r.metadata, '$.HKMetadataKeySyncIdentifier') LIKE '%workout%'
                    """, arguments: [m, s]) ?? 0
                let inWorkouts = max(times.filter { inside($0, workouts) }.count, labelled)
                if !isSleep, times.count >= 10, inWorkouts * 10 >= times.count * 8 {
                    let name = mergeKind == .total && meta.identifier.contains("Energy") ? "Workout energy" : "Workout \(metricLower)"
                    out.append(row(.separate, .workouts,
                        "\(pct(inWorkouts, times.count)) of its records fall inside workouts, while \(mainName) records through the day.",
                        name: name))
                    continue
                }
                let ownSleep = sleepOf[s] ?? []
                let inSleep = ownSleep.isEmpty ? 0 : times.filter { inside($0, ownSleep) }.count
                let perDay = p.days == 0 ? 0 : Double(p.records) / Double(p.days)
                let mainPerDay = mainProfile.map { $0.days == 0 ? 0 : Double($0.records) / Double($0.days) } ?? 0
                if !isSleep, times.count >= 10, perDay <= 1.5, inSleep * 10 >= times.count * 8 {
                    let than = mergeKind == .daily ? "\(mainName) gives a value for the whole day." : "\(mainName) takes about \(Int(mainPerDay.rounded())) readings a day."
                    out.append(row(.separate, .overnight,
                        "One a day, \(pct(inSleep, times.count)) of them taken during its own sleep. \(than)",
                        name: "Overnight \(metricLower)"))
                    continue
                }
                if mergeKind == .readings, !isSleep, times.count >= 10, let with = try alongside(measureID: m, source: s, times: times, db) {
                    // "Blood pressure, systolic" → "blood pressure".
                    let other = with.name.replacingOccurrences(of: ", systolic", with: "").replacingOccurrences(of: ", diastolic", with: "")
                    let otherLower = other.prefix(1).lowercased() + other.dropFirst()
                    out.append(row(.separate, .alongside,
                        "\(pct(with.count, times.count)) of its readings are taken at the same moment as a \(otherLower) reading, not through the day.",
                        name: "\(meta.name) at \(otherLower) check"))
                    continue
                }
                // 7. An app of another kind than the devices beside it, in a stretch of time.
                if mergeKind == .stretch, !isSleep, kinds[s] == DeviceKind.app.rawValue, kinds[main] != DeviceKind.app.rawValue {
                    out.append(row(current(m, s) == .merged ? .merged : current(m, s), .otherKind,
                        "An app among devices: check it records the same thing as \(mainName). A journal app may log writing time as mindful minutes, for example.",
                        choice: true))
                    continue
                }
                // 8. The same measure. Where it records the same days as a source above it (the main
                // one, or another app's weigh-ins), they compete: keep one, and let the other fill
                // only the days the kept one has nothing, so no day mixes them.
                let myDays = try daysOf(measureID: m, source: s, kind: mergeKind, db)
                var rivalSource: Int64?
                var rivalDays: Set<Int64> = []
                for higher in ranked.prefix(while: { $0 != s }) where current(m, higher) != .leftOut && current(m, higher) != .separate {
                    let d = try days(higher)
                    if myDays.intersection(d).count >= 30 { rivalSource = higher; rivalDays = d; break }
                }
                if let rivalSource {
                    let rivalName = names[rivalSource] ?? mainName
                    let both = myDays.intersection(rivalDays).count
                    let onlyMine = myDays.count - both
                    let rivalStaged = profiles[m]?[rivalSource].map { p in ["AsleepCore", "AsleepDeep", "AsleepREM"].contains { p.values[$0] != nil } } ?? mainStaged
                                        var note = ""
                    if isSleep {
                        let staged = ["AsleepCore", "AsleepDeep", "AsleepREM"].contains { p.values[$0] != nil }
                        if rivalStaged && !staged { note = " \(rivalName) gives sleep stages; \(source) doesn't." }
                        if let e = p.extras.first { note += " \(source)'s records also carry \(e.name)." }
                    }
                    let first = myDays.subtracting(rivalDays).min().map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(.dateTime.month(.wide).year()) }
                    let gaps = onlyMine > 0 ? " On \(onlyMine) days only \(source) has it\(first.map { ", back to \($0)" } ?? ""): the one not kept fills those days only." : ""
                    out.append(row(.fillsGaps, .sameMeasure,
                        "Measures the same thing as \(rivalName), and both record it on \(both) days.\(note)\(gaps)",
                        rival: rivalSource, choice: true))
                }
                // Otherwise it fills the main source's empty days: merged, nothing to ask.
            }
        }
        return out.sorted { ($0.group, $0.metric, position[$0.sourceID] ?? 0) < ($1.group, $1.metric, position[$1.sourceID] ?? 0) }
    }

    static func daysOf(measureID: Int64, source: Int64, kind: MergeKind, _ db: Database) throws -> Set<Int64> {
        Set(try Row_.fetchAll(db, sql: """
            SELECT r.start, r.end FROM records r JOIN devices d ON d.id = r.device_id WHERE r.measure_id = ? AND d.source_id = ?
            """, arguments: [measureID, source]).map { Merger.countingDay(kind: kind, start: $0[0], end: $0[1]) })
    }

    static func pct(_ a: Int, _ b: Int) -> String { "\(Int((Double(a) / Double(max(b, 1)) * 100).rounded()))%" }

    /// Records whose device or metadata names an Apple watch or phone, in an app's records: data
    /// passed on through Apple Health. The label is in the phone's language, so it is matched on
    /// the device name, which stays in English ("Apple Watch via Apple Health", "Apple WatchのApple Health").
    static func relayed(measureID: Int64, source: Int64, _ db: Database) throws -> (count: Int, device: String?) {
        let row = try Row_.fetchOne(db, sql: """
            SELECT count(*) AS n,
                   sum(coalesce(h.name, '') LIKE '%iPhone%' OR coalesce(json_extract(r.metadata, '$.HKDeviceManufacturerName'), '') LIKE '%iPhone%') AS phone
            FROM records r JOIN devices d ON d.id = r.device_id JOIN sources s ON s.id = d.source_id
            LEFT JOIN hardware h ON h.id = r.hardware_id
            WHERE r.measure_id = ? AND d.source_id = ? AND s.kind NOT IN ('watch', 'phone')
              AND ((h.name LIKE '%Apple Watch%' OR h.name LIKE '%iPhone%') AND (coalesce(h.manufacturer, '') NOT LIKE 'Apple%')
                   OR json_extract(r.metadata, '$.HKDeviceManufacturerName') LIKE '%Apple Watch%'
                   OR json_extract(r.metadata, '$.HKDeviceManufacturerName') LIKE '%iPhone%')
            """, arguments: [measureID, source])
        let n: Int = row?["n"] ?? 0, phone: Int = row?["phone"] ?? 0
        return (n, n == 0 ? nil : phone * 2 > n ? "your iPhone" : "your Apple Watch")
    }

    /// Another metric from the same source whose readings share their exact moment with at least
    /// 80% of these: a heart rate taken by a blood pressure cuff, for example.
    static func alongside(measureID: Int64, source: Int64, times: [Int64], _ db: Database) throws -> (name: String, count: Int)? {
        let mine = Set(times)
        for r in try Row_.fetchAll(db, sql: """
            SELECT m.id, m.name FROM measures m JOIN measure_devices md ON md.measure_id = m.id JOIN devices d ON d.id = md.device_id
            WHERE d.source_id = ? AND m.id != ? AND m.parent_id IS NULL GROUP BY m.id
            """, arguments: [source, measureID]) {
            let other = Set(try Int64.fetchAll(db, sql: """
                SELECT r.start FROM records r JOIN devices d ON d.id = r.device_id WHERE r.measure_id = ? AND d.source_id = ?
                """, arguments: [r[0] as Int64, source]))
            let shared = mine.intersection(other).count
            if shared * 10 >= mine.count * 8 { return (r[1] as String, times.filter { other.contains($0) }.count) }
        }
        return nil
    }
}

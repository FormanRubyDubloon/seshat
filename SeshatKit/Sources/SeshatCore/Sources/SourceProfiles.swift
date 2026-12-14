import Foundation
import GRDB

/// What each source gives for a metric, read from its records: how long its records are, which
/// values it writes (sleep stages, for example), and the extras in their metadata, such as a band's
/// recovery score on its sleep or the "entered by hand" flag.
///
/// Worked out on demand: one metric takes well under a second, except heart rate (about a second
/// for a million records). Every metric at once takes a few seconds, so callers run it off the main
/// thread.
public enum SourceProfiles {
    /// A record this long or longer, in a running total, covers much more than the moment it was
    /// measured: Apple Health spreads it over every gap in the other sources' data.
    public static let longRecord: Int64 = 12 * 3600

    /// One extra carried in metadata.
    public struct Extra: Sendable, Hashable, Identifiable {
        public var id: String { key }
        public var key: String
        public var name: String
        public var count: Int
        /// The range, when the values are numbers.
        public var low: Double?
        public var high: Double?
    }

    /// One source's records for one metric.
    public struct Profile: Sendable, Hashable {
        public var sourceID: Int64
        public var records = 0
        public var days = 0
        public var averageSeconds: Double = 0
        public var longest: Int64 = 0
        /// Records `longRecord` or longer.
        public var longRecords = 0
        /// Text values and how many records hold each (category metrics only), Apple's prefix dropped.
        public var values: [String: Int] = [:]
        public var extras: [Extra] = []
        /// Records flagged as typed in by hand.
        public var enteredByHand = 0

        /// Most of a running total's records are a day or so long: Apple Health adds such a source
        /// on top of the others wherever they have a gap, overnight included.
        public var writesLongRecords: Bool { longRecords >= 5 && longRecords * 20 >= records }
    }

    /// Profiles by metric, then source. `measureIDs` nil means every metric.
    public static func profiles(measureIDs: Set<Int64>? = nil, _ db: Database) throws -> [Int64: [Int64: Profile]] {
        let filter = measureIDs.map { ids in "r.measure_id IN (\(ids.isEmpty ? "NULL" : ids.map(String.init).joined(separator: ",")))" } ?? "1 = 1"
        var out: [Int64: [Int64: Profile]] = [:]
        func edit(_ m: Int64, _ s: Int64, _ body: (inout Profile) -> Void) {
            var p = out[m]?[s] ?? Profile(sourceID: s)
            body(&p)
            out[m, default: [:]][s] = p
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT r.measure_id AS m, d.source_id AS s, count(*) AS n, count(DISTINCT r.start / 86400) AS days,
                   avg(r.end - r.start) AS avg, max(r.end - r.start) AS longest, sum(r.end - r.start >= ?) AS long
            FROM records r JOIN devices d ON d.id = r.device_id
            WHERE \(filter) AND d.source_id IS NOT NULL
            GROUP BY 1, 2
            """, arguments: [longRecord]) {
            let n: Int = row["n"], days: Int = row["days"], long: Int = row["long"] ?? 0
            let average: Double = row["avg"] ?? 0, longest: Int64 = row["longest"] ?? 0
            edit(row["m"], row["s"]) { p in
                p.records = n; p.days = days; p.averageSeconds = average; p.longest = longest; p.longRecords = long
            }
        }
        // Text values, for category metrics.
        for row in try Row.fetchAll(db, sql: """
            SELECT r.measure_id AS m, d.source_id AS s, r.value AS v, count(*) AS n
            FROM records r JOIN devices d ON d.id = r.device_id JOIN measures ms ON ms.id = r.measure_id
            WHERE \(filter) AND ms.kind = 'category' AND d.source_id IS NOT NULL
            GROUP BY 1, 2, 3
            """) {
            let raw = (row["v"] as String?) ?? ""
            let n: Int = row["n"]
            edit(row["m"], row["s"]) { $0.values[valueName(raw), default: 0] += n }
        }
        // Extras in metadata.
        for row in try Row.fetchAll(db, sql: """
            SELECT r.measure_id AS m, d.source_id AS s, j.key AS k, count(*) AS n,
                   sum(j.key = 'HKWasUserEntered' AND j.value IN ('1', 1)) AS by_hand,
                   min(CASE WHEN CAST(j.value AS TEXT) GLOB '[0-9-]*' THEN CAST(j.value AS REAL) END) AS lo,
                   max(CASE WHEN CAST(j.value AS TEXT) GLOB '[0-9-]*' THEN CAST(j.value AS REAL) END) AS hi
            FROM records r JOIN devices d ON d.id = r.device_id, json_each(r.metadata) j
            WHERE \(filter) AND r.metadata IS NOT NULL AND d.source_id IS NOT NULL
            GROUP BY 1, 2, 3
            """) {
            let key: String = row["k"]
            let n: Int = row["n"], byHand: Int = row["by_hand"] ?? 0
            let lo: Double? = row["lo"], hi: Double? = row["hi"]
            edit(row["m"], row["s"]) { p in
                if key == "HKWasUserEntered" { p.enteredByHand = byHand; return }
                guard let name = extraName(key) else { return }
                p.extras.append(Extra(key: key, name: name, count: n, low: lo, high: hi))
            }
        }
        // Keys that read the same ("Meal" and "meal") are one extra.
        for (m, bySource) in out {
            for s in bySource.keys {
                var merged: [Extra] = []
                for e in out[m]![s]!.extras {
                    if let i = merged.firstIndex(where: { $0.name.lowercased() == e.name.lowercased() }) {
                        merged[i].count += e.count
                        merged[i].low = [merged[i].low, e.low].compactMap { $0 }.min()
                        merged[i].high = [merged[i].high, e.high].compactMap { $0 }.max()
                    } else {
                        merged.append(e)
                    }
                }
                out[m]![s]!.extras = merged.sorted { $0.count > $1.count }
            }
        }
        return out
    }

    /// One metric's profiles, by source. A kept-apart metric reads its parent's records.
    public static func profiles(measureID: Int64, in database: AppDatabase) throws -> [Int64: Profile] {
        try database.pool.read { db in
            let records = try KeptApart.scope(measureID: measureID, db).records
            return try profiles(measureIDs: [records], db)[records] ?? [:]
        }
    }

    /// Every metric's profiles, by metric and source.
    public static func all(in database: AppDatabase) throws -> [Int64: [Int64: Profile]] {
        try database.pool.read { db in try profiles(db) }
    }

    // MARK: Words

    /// "HKCategoryValueSleepAnalysisAsleepCore" → "AsleepCore".
    static func valueName(_ raw: String) -> String {
        for prefix in ["HKCategoryValueSleepAnalysis", "HKCategoryValueAppleStandHour", "HKCategoryValue"] where raw.hasPrefix(prefix) {
            return String(raw.dropFirst(prefix.count))
        }
        return raw
    }

    /// Bookkeeping that says nothing about the user: ids, versions, links, time zones.
    static let bookkeeping: Set<String> = [
        "HKMetadataKeySyncIdentifier", "HKMetadataKeySyncVersion", "HKExternalUUID", "HKMetadataKeyExternalUUID",
        "HKTimeZone", "HKMetadataKeyTimeZone", "HKAlgorithmVersion", "HKMetadataKeyAlgorithmVersion",
        "HKMetadataKeyDeviceManufacturerName", "HKDeviceManufacturerName", "_beats",
    ]

    /// A metadata key as words, or nil for bookkeeping. "HKMetadataKeyHeartRateMotionContext" →
    /// "Heart rate motion context"; an app's own key ("WHOOP Recovery") stays as written.
    static func extraName(_ key: String) -> String? {
        if bookkeeping.contains(key) { return nil }
        let lower = key.lowercased()
        for hint in ["identifier", "uuid", "link", "version", "modified date", "sessionid", "subindex", "account"] where lower.contains(hint) {
            return nil
        }
        var bare = key
        for prefix in ["HKMetadataKey", "HK"] where bare.hasPrefix(prefix) && bare.count > prefix.count {
            bare = String(bare.dropFirst(prefix.count)); break
        }
        // An app's own key with spaces ("WHOOP Recovery") stays as written; "analysisMethod" gets words.
        guard key.hasPrefix("HK") || !key.contains(" ") else { return key }
        // "HeartRateMotionContext" → "Heart rate motion context"; "VO2MaxTestType" keeps "VO2".
        let spaced = bare
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "([A-Z]+)([A-Z][a-z])", with: "$1 $2", options: .regularExpression)
        let text = spaced.split(separator: " ").enumerated().map { i, w in
            w.count > 1 && w.allSatisfy({ $0.isUppercase || $0.isNumber }) ? String(w) : i == 0 ? String(w) : w.lowercased()
        }.joined(separator: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// The sleep values, in a fixed order, as words.
    static let sleepWords: [(String, String)] = [
        ("AsleepUnspecified", "asleep"), ("Asleep", "asleep"), ("AsleepCore", "core"), ("AsleepDeep", "deep"),
        ("AsleepREM", "REM"), ("Awake", "awake"), ("InBed", "in bed"),
    ]

    /// What a source gives for sleep: "Core, deep, REM, awake and in bed", or "Asleep, awake and in bed, no stages".
    public static func sleepText(_ p: Profile) -> String {
        let present = sleepWords.filter { p.values[$0.0] != nil }.map(\.1)
        var seen = Set<String>()
        let words = present.filter { seen.insert($0).inserted }
        let staged = p.values["AsleepCore"] != nil || p.values["AsleepDeep"] != nil || p.values["AsleepREM"] != nil
        guard !words.isEmpty else { return "No sleep values" }
        let list = words.count == 1 ? words[0] : words.dropLast().joined(separator: ", ") + " and " + words.last!
        let sentence = list.prefix(1).uppercased() + list.dropFirst()
        if staged { return sentence }
        if words == ["in bed"] { return "In bed only, no sleep" }
        return sentence + ", no stages"
    }

    /// A length of time, roughly: "12 min", "3 hr", "2 days".
    public static func duration(_ seconds: Double) -> String {
        if seconds < 90 { return "\(Int(seconds.rounded())) s" }
        if seconds < 5400 { return "\(Int((seconds / 60).rounded())) min" }
        if seconds < 48 * 3600 { return "\(Int((seconds / 3600).rounded())) hr" }
        return "\(Int((seconds / 86400).rounded())) days"
    }

    /// One line on what a source gives for a metric.
    public static func provides(_ p: Profile, mergeKind: MergeKind, isSleep: Bool, isCategory: Bool) -> String {
        if isSleep { return sleepText(p) }
        switch mergeKind {
        case .daily:
            return "One value a day"
        case .total:
            return p.averageSeconds < 1 ? "A running total, as single moments"
                : "A running total, in records of about \(duration(p.averageSeconds))"
        case .stretch:
            return "Stretches of about \(duration(p.averageSeconds))"
        case .readings:
            if isCategory {
                let n = p.values.count
                return n <= 1 ? "Events" : "Events of \(n) kinds"
            }
            guard p.days > 0 else { return "Readings" }
            let perDay = Double(p.records) / Double(p.days)
            let on = p.days == 1 ? "on 1 day" : "on \(p.days) days"
            if perDay < 1.5 { return p.days == 1 ? "Readings on 1 day" : "About one a day, \(on)" }
            return "About \(Int(perDay.rounded())) readings a day, \(on)"
        }
    }

    /// The warning for a source whose running-total records are very long, or nil.
    public static func longRecordWarning(_ p: Profile, source: String, metric: String) -> String? {
        guard p.writesLongRecords else { return nil }
        let share = Int((Double(p.longRecords) / Double(max(p.records, 1)) * 100).rounded())
        return "\(source) writes \(metric.lowercased()) as long records: \(share)% last 12 hours or more, up to \(duration(Double(p.longest))). "
            + "Apple Health spreads a record like that over every gap in the other sources, overnight too, so it can add to their figure. Keep it separate or leave it out."
    }

    /// The extras as a line: "WHOOP Recovery (1 to 99), entered by hand on 3".
    public static func extrasText(_ p: Profile, limit: Int = 3) -> String? {
        var parts: [String] = p.extras.prefix(limit).map { e in
            if let lo = e.low, let hi = e.high, hi > lo { return "\(e.name) (\(number(lo)) to \(number(hi)))" }
            return e.name
        }
        if p.extras.count > limit { parts.append("\(p.extras.count - limit) more") }
        if p.enteredByHand > 0 { parts.append("entered by hand on \(p.enteredByHand)") }
        guard !parts.isEmpty else { return nil }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    static func number(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }
}

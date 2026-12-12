import Foundation
import GRDB

/// How fresh the data is (third brief, section 6, "Freshness and quiet feeds"): the "as of" time
/// comes from Records and Totals only, whichever is further behind.
public struct Freshness: Sendable, Equatable {
    /// The "data up to" time of the needed feed furthest behind.
    public var asOf: Date?
    /// Needed feeds that are quiet or whose folder has gone, furthest behind first.
    public var behind: [FeedState]
    /// Needed feeds with no folder chosen, or none of whose files has come yet.
    public var notSetUp: [FeedState]

    public init(_ states: [FeedState]) {
        let needed = states.filter { $0.kind.isNeeded }
        asOf = needed.compactMap(\.dataUpTo).min()
        behind = needed.filter { $0.status.isBehind }.sorted { ($0.dataUpTo ?? .distantPast) < ($1.dataUpTo ?? .distantPast) }
        notSetUp = needed.filter { $0.status == .notSetUp }
    }

    /// The warning for the dashboard line, if a needed feed is behind: "The Totals feed has been quiet for 3 days".
    public var warning: String? {
        guard let b = behind.first else { return nil }
        switch b.status {
        case .quiet(let d): return "The \(b.kind.title) feed has been quiet for \(d) day\(d == 1 ? "" : "s")"
        case .folderNotFound: return "The \(b.kind.title) feed's folder is not found"
        default: return nil
        }
    }
}

/// The first day of a week's totals file can be low (third brief, section 6, "The first day of a
/// totals file"): a record that started the evening before is left out of the file. The figure is
/// not repaired; the day is marked "may be incomplete" when it is well below the usual range.
public enum FirstDayCheck {
    /// Well below the usual range: under three quarters of the median day of the eight weeks
    /// before. Only one day a week is ever looked at, so a false mark is rare and only says "may".
    /// On the developer's data the known low first day sat above the lowest tenth of days, so a
    /// lowest-tenth test is not used.
    static let share = 0.75
    static let lookback: Int64 = 56 * 86400

    /// Starts of the local days, from the feed's part of a running total, that may be incomplete.
    /// Days a full import covers are never marked: a newer full import clears the mark.
    public static func incompleteDays(measureID: Int64, _ db: Database) throws -> [Date] {
        guard let joinHour = try FeedJoin.joinHour(db) else { return [] }
        let joinDay = Merger.dayStart(joinHour)
        let firsts = try Int64.fetchAll(db, sql: """
            SELECT min(t.hour) FROM feed_totals t JOIN imports i ON i.id = t.import_id
            WHERE t.measure_id = ? GROUP BY i.file_path
            """, arguments: [measureID])
        var out: [Date] = []
        for day in Set(firsts.map(Merger.dayStart)).sorted() where day >= joinDay {
            guard let total = try Double.fetchOne(db, sql: """
                SELECT sum FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day' AND bucket = ?
                """, arguments: [measureID, day]) else { continue }
            let usual = try Double.fetchAll(db, sql: """
                SELECT sum FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day' AND bucket >= ? AND bucket < ? AND sum > 0
                """, arguments: [measureID, day - lookback, day]).sorted()
            guard usual.count >= 14 else { continue }
            let median = usual[usual.count / 2]
            if total < median * share { out.append(Date(timeIntervalSince1970: TimeInterval(day))) }
        }
        return out
    }
}

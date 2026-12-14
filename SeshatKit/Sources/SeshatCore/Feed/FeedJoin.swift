import Foundation
import GRDB

/// Joining the Totals feed to history (third brief, section 6, "Joining totals to history").
///
/// For the eight running totals, the main line is the app's own merge of each device's records
/// up to the join point, the end of the last full import, and Apple Health's own hourly totals
/// from the Totals feed after it. The feed takes over from the start of the join day (or, without
/// that day's earlier hours, the hour holding the join point), and the app's own records from there
/// on are left out, so nothing is counted twice. Per-source lines end
/// at that hour: the feed's hours have no source to filter by.
public enum FeedJoin {
    /// Stands in for a source in `merged` and the summaries' top source: the feed's hours, already
    /// merged by Apple Health. Far below minus any device's id.
    public static let appleHealthSource: Int64 = -1_000_000_000
    public static let appleHealthName = "Apple Health totals"

    public static func isRunningTotal(_ identifier: String) -> Bool {
        TotalsImporter.identifiers.contains(identifier)
    }

    /// The end of the last full import's data. The same moment for every running total. A full
    /// import merges before it marks itself finished, so the one being finished counts too: a
    /// newer import moves the join forward (third brief, step 4).
    public static func joinPoint(_ db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT export_date FROM imports WHERE kind = 'export' AND status IN ('finished', 'running') AND export_date IS NOT NULL
            ORDER BY export_date DESC LIMIT 1
            """)
    }

    /// Where the feed takes over: nil while the Totals feed has no hours from the join point on,
    /// so the app's own merge carries on alone.
    ///
    /// The brief's rule is the start of the hour holding the join point. But an export is missing
    /// whatever reached the phone's Health store after it was made, and on the join day that can be
    /// a lot: the developer's band writes a day's steps as one record late in the day, so the 10 Dec
    /// export held 10,123 of the 15,999 steps Apple Health shows for that day. So when the feed has
    /// the join day's earlier hours, the feed takes the whole join day, from its local midnight,
    /// and the join day reads as Apple Health does. Without them it takes over at the join hour.
    public static func joinHour(_ db: Database) throws -> Int64? {
        guard let j = try joinPoint(db) else { return nil }
        let h = Summaries.hour(j)
        let any = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM feed_totals WHERE hour >= ?)", arguments: [h]) ?? false
        guard any else { return nil }
        let day = Merger.dayStart(j)
        let early = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM feed_totals WHERE hour >= ? AND hour < ?)", arguments: [day, h]) ?? false
        return early ? day : h
    }

    /// Replaces the merge from the join hour on with the feed's hours. Called at the end of each
    /// merge of a running total.
    static func apply(measureID: Int64, _ db: Database) throws {
        guard let h = try joinHour(db) else { return }
        try cut(measureID: measureID, at: h, db)
        try db.execute(sql: """
            INSERT INTO merged (measure_id, start, end, value, source_id)
            SELECT measure_id, hour, hour + 3600, value, ? FROM feed_totals WHERE measure_id = ? AND hour >= ?
            """, arguments: [appleHealthSource, measureID, h])
    }

    /// Ends the merge at the join hour, for a metric kept apart from a running total: the feed's
    /// hours after it are Apple Health's merge of every source, and can't be split.
    static func cut(measureID: Int64, _ db: Database) throws {
        guard let h = try joinHour(db) else { return }
        try cut(measureID: measureID, at: h, db)
    }

    private static func cut(measureID: Int64, at h: Int64, _ db: Database) throws {
        // A piece reaching across the join hour keeps only its part before it.
        try db.execute(sql: """
            UPDATE merged SET value = value * (? - start) * 1.0 / (end - start), end = ?
            WHERE measure_id = ? AND start < ? AND end > ?
            """, arguments: [h, h, measureID, h, h])
        try db.execute(sql: "DELETE FROM merged WHERE measure_id = ? AND start >= ?", arguments: [measureID, h])
    }

    /// Re-merges and rebuilds the summaries of the running totals the feed holds hours for.
    public static func refresh(_ db: Database) throws {
        let ids = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT measure_id FROM feed_totals"))
        for id in ids.union(try KeptApart.children(of: ids, db)).sorted() {
            try Merger.merge(measureID: id, db)
            try Summaries.build(measureID: id, db)
        }
    }
}

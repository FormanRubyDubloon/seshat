import Foundation
import GRDB

/// Reads a Totals feed file (third brief, section 6, "Importing a totals file"): Health Metrics
/// with Summarize Data on and Time Grouping set to Hours. Each row is one metric, one hour and one
/// value, already merged across devices by Apple Health.
///
/// Only the eight running totals are read; the summarised readings, sleep and the rest are left to
/// the Records feed. A row's source is a blend ("Watch|Phone|WHOOP") and is ignored. An hour already
/// held takes the value in the newest file, the current, unfinished hour included.
///
/// Step 2 stores the hours only: joining them to the app's own merge comes in step 3.
public enum TotalsImporter {
    /// Health Auto Export's names for the eight running totals, and the Health types they are.
    public static let metrics: [String: String] = [
        "step_count": "StepCount", "active_energy": "ActiveEnergyBurned", "basal_energy_burned": "BasalEnergyBurned",
        "walking_running_distance": "DistanceWalkingRunning", "flights_climbed": "FlightsClimbed",
        "apple_stand_time": "AppleStandTime", "apple_exercise_time": "AppleExerciseTime", "time_in_daylight": "TimeInDaylight",
    ].mapValues { "HKQuantityTypeIdentifier" + $0 }

    public static let identifiers = Set(metrics.values)

    /// The unit Apple's export keeps each in, for a metric the full import never had.
    static let exportUnits: [String: String] = [
        "StepCount": "count", "ActiveEnergyBurned": "kcal", "BasalEnergyBurned": "kcal", "DistanceWalkingRunning": "km",
        "FlightsClimbed": "count", "AppleStandTime": "min", "AppleExerciseTime": "min", "TimeInDaylight": "min",
    ].reduce(into: [:]) { $0["HKQuantityTypeIdentifier" + $1.key] = $1.value }

    struct Hour { var identifier: String; var hour: Int64; var value: Double; var unit: String }

    public struct Counts: Sendable, Equatable {
        public var read = 0, added = 0, replaced = 0, unchanged = 0, removed = 0
    }

    @discardableResult
    public static func importFile(_ url: URL, into database: AppDatabase) throws -> ImportRecord {
        let started = Date()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let importID: Int64 = try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO imports (kind, feed, file_path, file_size, file_modified, started_at, status)
                VALUES ('feed', 'totals', ?, ?, ?, ?, 'running')
                """, arguments: [url.path, Int64(values?.fileSize ?? 0), values?.contentModificationDate?.timeIntervalSince1970,
                                 started.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
        do {
            let (hours, skipped, read) = try self.read(url)
            try database.pool.write { db in
                let counts = try write(hours, importID: importID, db)
                var notes = skipped
                if counts.replaced > 0 {
                    notes.append(SkippedItem(what: "Hours already held, replaced by this file's newer figures.", count: counts.replaced))
                }
                if counts.removed > 0 {
                    notes.append(SkippedItem(what: "Hours an earlier copy of this file had and this one doesn't, removed.", count: counts.removed))
                }
                let finished = Date()
                try db.execute(sql: """
                    UPDATE imports SET status = 'finished', finished_at = ?, seconds = ?, records_read = ?, records_added = ?,
                      records_held = ?, skipped = ? WHERE id = ?
                    """, arguments: [finished.timeIntervalSince1970, finished.timeIntervalSince(started), read,
                                     counts.added + counts.replaced, counts.unchanged,
                                     String(decoding: try JSONEncoder().encode(notes), as: UTF8.self), importID])
                // The join: the merge and the summaries now run on into these hours.
                if counts.added + counts.replaced + counts.removed > 0 { try FeedJoin.refresh(db) }
                if let last = hours.map(\.hour).max() {
                    try db.execute(sql: "UPDATE feeds SET data_up_to = max(coalesce(data_up_to, 0), ?) WHERE kind = 'totals'",
                                   arguments: [last + 3600])
                }
            }
        } catch {
            try? database.pool.write { db in
                try db.execute(sql: "UPDATE imports SET status = 'failed', finished_at = ?, error = ? WHERE id = ?",
                               arguments: [Date().timeIntervalSince1970, error.localizedDescription, importID])
            }
        }
        return try database.pool.read { db in try ImportRecord.fetchOne(db, key: importID)! }
    }

    static func read(_ url: URL) throws -> ([Hour], [SkippedItem], Int) {
        let data = try Data(contentsOf: url)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = root["data"] as? [String: Any] else { throw FeedError.notAFeedFile }
        var out: [Hour] = []
        var others = 0, unreadable = 0, read = 0
        for metric in body["metrics"] as? [[String: Any]] ?? [] {
            let entries = metric["data"] as? [[String: Any]] ?? []
            read += entries.count
            guard let identifier = metrics[metric["name"] as? String ?? ""] else { others += entries.count; continue }
            let unit = metric["units"] as? String ?? ""
            for e in entries {
                // The hour's start in UTC, from the time and the offset written with it.
                guard let s = e["date"] as? String, let d = ExportDate.parse(s),
                      let v = (e["qty"] as? NSNumber)?.doubleValue else { unreadable += 1; continue }
                out.append(Hour(identifier: identifier, hour: d.seconds, value: v, unit: unit))
            }
        }
        var skipped: [SkippedItem] = []
        if others > 0 {
            skipped.append(SkippedItem(what: "Rows for other metrics (heart rate, sleep and the like), which come from the Records feed.", count: others))
        }
        if unreadable > 0 { skipped.append(SkippedItem(what: "Rows missing a time or value.", count: unreadable)) }
        return (out, skipped, read)
    }

    static func write(_ hours: [Hour], importID: Int64, _ db: Database) throws -> Counts {
        var counts = Counts()
        counts.read = hours.count
        let upsert = try db.makeStatement(sql: """
            INSERT INTO feed_totals (measure_id, hour, value, import_id) VALUES (?,?,?,?)
            ON CONFLICT(measure_id, hour) DO UPDATE SET value = excluded.value, import_id = excluded.import_id
            """)
        var unitless = 0
        for (identifier, group) in Dictionary(grouping: hours, by: \.identifier) {
            let (measureID, unit) = try FeedImporter.measure(identifier, unit: exportUnits[identifier] ?? group.first?.unit, db)
            let lo = group.map(\.hour).min()!, hi = group.map(\.hour).max()!
            var held: [Int64: Double] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT hour, value FROM feed_totals WHERE measure_id = ? AND hour BETWEEN ? AND ?",
                                        arguments: [measureID, lo, hi]) {
                held[row["hour"]] = row["value"]
            }
            var seen = Set<Int64>()
            for h in group {
                guard let v = FeedImporter.convert(h.value, from: h.unit, to: unit) else { unitless += 1; continue }
                // One row per metric and hour is expected; should a file hold two, the first is kept.
                if seen.contains(h.hour) { continue }
                seen.insert(h.hour)
                if let old = held[h.hour] {
                    if FeedImporter.same(old.databaseValue, v.databaseValue) { counts.unchanged += 1; continue }
                    counts.replaced += 1
                } else {
                    counts.added += 1
                }
                try upsert.execute(arguments: [measureID, h.hour, v, importID])
            }
            // A rewritten week: an hour an earlier copy held, inside the stretch this copy covers,
            // that this copy no longer has.
            for (hour, _) in held where !seen.contains(hour) {
                try db.execute(sql: "DELETE FROM feed_totals WHERE measure_id = ? AND hour = ?", arguments: [measureID, hour])
                counts.removed += 1
            }
        }
        if unitless > 0 { counts.read -= unitless }
        return counts
    }
}

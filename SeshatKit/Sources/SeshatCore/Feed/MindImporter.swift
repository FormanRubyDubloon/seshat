import Foundation
import GRDB

/// Reads a State of Mind feed file (third brief, section 6, "Importing a State of Mind file").
///
/// Each entry is kept by its ID, with its kind (a moment, or the day as a whole), rating, labels and
/// associations. Its rating is also a reading of the Mood metric, so it can be charted and overlaid
/// like any other. An entry carries no source, so its readings are credited to one device named
/// for the feed.
public enum MindImporter {
    public static let identifier = "HKStateOfMindValence"
    static let deviceName = "State of Mind"

    @discardableResult
    public static func importFile(_ url: URL, into database: AppDatabase) throws -> ImportRecord {
        let started = Date()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let importID: Int64 = try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO imports (kind, feed, file_path, file_size, file_modified, started_at, status)
                VALUES ('feed', 'mind', ?, ?, ?, ?, 'running')
                """, arguments: [url.path, Int64(values?.fileSize ?? 0), values?.contentModificationDate?.timeIntervalSince1970,
                                 started.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
        do {
            let data = try Data(contentsOf: url)
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let body = root["data"] as? [String: Any] else { throw FeedError.notAFeedFile }
            let list = (body["stateOfMind"] ?? body["state_of_mind"] ?? body["stateOfMinds"]) as? [[String: Any]] ?? []
            try database.pool.write { db in
                var added = 0, held = 0, changed = 0, unreadable = 0
                var newest: Int64 = 0
                let (measureID, _) = try FeedImporter.measure(identifier, unit: "", db)
                var device: Int64?
                for e in list {
                    guard let id = e["id"] as? String, let s = (e["start"] as? String).flatMap(ExportDate.parse),
                          let v = (e["valence"] as? NSNumber)?.doubleValue else { unreadable += 1; continue }
                    let end = (e["end"] as? String).flatMap(ExportDate.parse)?.seconds ?? s.seconds
                    newest = max(newest, end)
                    func json(_ k: String) throws -> String? {
                        (e[k] as? [Any]).map { String(decoding: (try? JSONSerialization.data(withJSONObject: $0)) ?? Data(), as: UTF8.self) }
                    }
                    if let row = try Row.fetchOne(db, sql: "SELECT start, end, valence, record_id FROM mind_entries WHERE id = ?", arguments: [id]) {
                        if row["start"] as Int64 == s.seconds && row["end"] as Int64 == end && row["valence"] as Double == v {
                            held += 1; continue
                        }
                        // Edited on the phone since: the newer copy replaces it.
                        if let r = row["record_id"] as Int64? { try db.execute(sql: "DELETE FROM records WHERE id = ?", arguments: [r]) }
                        try db.execute(sql: "DELETE FROM mind_entries WHERE id = ?", arguments: [id])
                        changed += 1
                    } else {
                        added += 1
                    }
                    if device == nil { device = try FeedImporter.lookup("devices", "name", deviceName, db) }
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO records (measure_id, device_id, start, end, value, tz_offset, import_id) VALUES (?,?,?,?,?,?,?)
                        """, arguments: [measureID, device!, s.seconds, end, v,
                                         TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(s.seconds))) / 60, importID])
                    let recordID: Int64? = db.changesCount > 0 ? db.lastInsertedRowID : nil
                    try db.execute(sql: """
                        INSERT INTO mind_entries (id, kind, start, end, valence, classification, labels, associations, record_id, import_id)
                        VALUES (?,?,?,?,?,?,?,?,?,?)
                        """, arguments: [id, e["kind"] as? String ?? "", s.seconds, end, v, e["valenceClassification"] as? String,
                                         try json("labels"), try json("associations"), recordID, importID])
                }
                if added + changed > 0 { try FeedImporter.refresh([measureID], db) }
                var notes: [SkippedItem] = []
                if changed > 0 { notes.append(SkippedItem(what: "Entries changed on the phone since, replaced.", count: changed)) }
                if unreadable > 0 { notes.append(SkippedItem(what: "Entries missing an ID, a time or a rating.", count: unreadable)) }
                let finished = Date()
                try db.execute(sql: """
                    UPDATE imports SET status = 'finished', finished_at = ?, seconds = ?, records_read = ?, records_added = ?,
                      records_held = ?, skipped = ? WHERE id = ?
                    """, arguments: [finished.timeIntervalSince1970, finished.timeIntervalSince(started), list.count, added + changed, held,
                                     String(decoding: try JSONEncoder().encode(notes), as: UTF8.self), importID])
                if newest > 0 {
                    try db.execute(sql: "UPDATE feeds SET data_up_to = max(coalesce(data_up_to, 0), ?) WHERE kind = 'mind'", arguments: [newest])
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
}

import Foundation
import GRDB

/// Reads a Workouts feed file (third brief, section 6, "Importing a workouts file") into the
/// workouts table the full import fills, where the events lane above every chart finds them.
///
/// A workout is already held when its ID came in an earlier feed file, or when the full import has
/// one from the same source with the same start and end (the full import has no IDs; such a
/// workout takes the ID, so the next file finds it by that). Two sources' copies of one session
/// are both kept: matching them is the workouts step's.
public enum WorkoutsImporter {
    @discardableResult
    public static func importFile(_ url: URL, into database: AppDatabase) throws -> ImportRecord {
        let started = Date()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let importID: Int64 = try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO imports (kind, feed, file_path, file_size, file_modified, started_at, status)
                VALUES ('feed', 'workouts', ?, ?, ?, ?, 'running')
                """, arguments: [url.path, Int64(values?.fileSize ?? 0), values?.contentModificationDate?.timeIntervalSince1970,
                                 started.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
        do {
            let data = try Data(contentsOf: url)
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let body = root["data"] as? [String: Any], let list = body["workouts"] as? [[String: Any]]
            else { throw FeedError.notAFeedFile }
            try database.pool.write { db in
                var added = 0, held = 0, matched = 0, unreadable = 0, routes = 0
                var newest: Int64 = 0
                for w in list {
                    switch try write(w, importID: importID, db) {
                    case .added(let route, let end): added += 1; routes += route ? 1 : 0; newest = max(newest, end)
                    case .held(let end): held += 1; newest = max(newest, end)
                    case .matched(let end): held += 1; matched += 1; newest = max(newest, end)
                    case .unreadable: unreadable += 1
                    }
                }
                if added > 0 { try Devices.refreshAfterFeed(db) }
                var notes: [SkippedItem] = []
                if matched > 0 { notes.append(SkippedItem(what: "Workouts the full import already had, matched by source, start and end.", count: matched)) }
                if unreadable > 0 { notes.append(SkippedItem(what: "Workouts missing an ID, a source or a time.", count: unreadable)) }
                let finished = Date()
                try db.execute(sql: """
                    UPDATE imports SET status = 'finished', finished_at = ?, seconds = ?, records_read = ?, workouts_added = ?,
                      records_added = ?, records_held = ?, routes_added = ?, skipped = ? WHERE id = ?
                    """, arguments: [finished.timeIntervalSince1970, finished.timeIntervalSince(started), list.count, added, added, held,
                                     routes, String(decoding: try JSONEncoder().encode(notes), as: UTF8.self), importID])
                if newest > 0 {
                    try db.execute(sql: "UPDATE feeds SET data_up_to = max(coalesce(data_up_to, 0), ?) WHERE kind = 'workouts'", arguments: [newest])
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

    enum Result { case added(route: Bool, end: Int64), held(end: Int64), matched(end: Int64), unreadable }

    static func write(_ w: [String: Any], importID: Int64, _ db: Database) throws -> Result {
        guard let id = w["id"] as? String, let source = w["source"] as? [String: Any], let rawName = source["name"] as? String,
              let s = (w["start"] as? String).flatMap(ExportDate.parse), let e = (w["end"] as? String).flatMap(ExportDate.parse)
        else { return .unreadable }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM workouts WHERE hae_id = ?)", arguments: [id]) == true {
            return .held(end: e.seconds)
        }
        let name = clean(rawName)
        // The full import's copy: the same source, start and end, to the second.
        let devices = try Row.fetchAll(db, sql: "SELECT id, name FROM devices").filter { clean($0["name"]) == name }.map { $0["id"] as Int64 }
        if !devices.isEmpty {
            let marks = devices.map { _ in "?" }.joined(separator: ",")
            if let held = try Int64.fetchOne(db, sql: """
                SELECT id FROM workouts WHERE hae_id IS NULL AND device_id IN (\(marks)) AND abs(start - ?) <= 1 AND abs(end - ?) <= 1
                """, arguments: StatementArguments(devices + [s.seconds, e.seconds])) {
                try db.execute(sql: "UPDATE workouts SET hae_id = ? WHERE id = ?", arguments: [id, held])
                return .matched(end: e.seconds)
            }
        }
        let device = try devices.first ?? FeedImporter.lookup("devices", "name", rawName, db)
        func quantity(_ key: String) -> (Double, String)? {
            guard let q = w[key] as? [String: Any], let v = (q["qty"] as? NSNumber)?.doubleValue else { return nil }
            return (v, q["units"] as? String ?? "")
        }
        let energy = (quantity("activeEnergyBurned") ?? quantity("activeEnergy")).flatMap { FeedImporter.convert($0.0, from: $0.1, to: "kcal") }
        let distance = quantity("distance").flatMap { FeedImporter.convert($0.0, from: $0.1, to: "km") }
        let duration = (w["duration"] as? NSNumber)?.doubleValue ?? Double(e.seconds - s.seconds)
        let detail = try JSONSerialization.data(withJSONObject: w.filter { $0.key != "route" }, options: [.sortedKeys])
        var routeFile: String?
        let points = w["route"] as? [[String: Any]] ?? []
        if !points.isEmpty { routeFile = "feed-\(id)" }
        try db.execute(sql: """
            INSERT OR IGNORE INTO workouts (activity_type, device_id, start, end, tz_offset, duration, energy_kcal, distance_km, route_file,
                                            detail, import_id, hae_id, origin)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?, 'feed')
            """, arguments: [activityType(w["name"] as? String ?? "Other"), device, s.seconds, e.seconds, s.offset, duration, energy, distance,
                             routeFile, String(decoding: detail, as: UTF8.self), importID, id])
        guard db.changesCount > 0 else { return .held(end: e.seconds) }
        if let routeFile {
            try db.execute(sql: "INSERT OR IGNORE INTO routes (file, start, end, point_count, import_id) VALUES (?,?,?,?,?)",
                           arguments: [routeFile, s.seconds, e.seconds, points.count, importID])
            let routeID = db.lastInsertedRowID
            let insert = try db.makeStatement(sql: "INSERT INTO route_points (route_id, time, lat, lon, ele, speed, course, h_acc) VALUES (?,?,?,?,?,?,?,?)")
            for p in points {
                guard let lat = (p["latitude"] as? NSNumber)?.doubleValue, let lon = (p["longitude"] as? NSNumber)?.doubleValue,
                      let t = (p["timestamp"] as? String).flatMap(ExportDate.parse) else { continue }
                func n(_ k: String) -> Double? { (p[k] as? NSNumber)?.doubleValue }
                try insert.execute(arguments: [routeID, Double(t.seconds), lat, lon, n("altitude"), n("speed"), n("course"), n("horizontalAccuracy")])
            }
        }
        return .added(route: routeFile != nil, end: e.seconds)
    }

    /// Names as Health keeps them, without the non-breaking spaces and padding some sources add.
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// "Outdoor Walk" -> HKWorkoutActivityTypeWalking, "Traditional Strength Training" ->
    /// HKWorkoutActivityTypeTraditionalStrengthTraining: the names the full import uses.
    static func activityType(_ name: String) -> String {
        var words = name.split(separator: " ").map(String.init)
        if let f = words.first, ["Outdoor", "Indoor", "Open", "Pool"].contains(f), words.count > 1 { words.removeFirst() }
        if words.first == "Water", words.count > 1 { words.removeFirst() }
        let verbs = ["Walk": "Walking", "Run": "Running", "Cycle": "Cycling", "Swim": "Swimming", "Hike": "Hiking", "Row": "Rowing"]
        let joined = words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        return "HKWorkoutActivityType" + (verbs[joined] ?? joined)
    }
}

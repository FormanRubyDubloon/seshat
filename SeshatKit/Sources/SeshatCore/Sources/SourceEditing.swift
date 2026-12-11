import Foundation
import GRDB

/// The changes the Sources tab makes: renaming a source, splitting one up, combining several,
/// moving a device between sources or within one, and leaving a device out.
///
/// Each change returns the metrics it touches, the ones the changed devices record, so only those
/// are re-merged. A rename touches none.
public enum SourceEditing {
    /// Renames a source. A device's name, as it appears in the export, never changes.
    public static func rename(source: Int64, to name: String, in database: AppDatabase) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try database.pool.write { db in
            try db.execute(sql: "UPDATE sources SET name = ? WHERE id = ?", arguments: [trimmed, source])
        }
    }

    /// Leaves a device out of every metric, or puts it back.
    public static func setUsed(device: Int64, _ used: Bool, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.write { db in
            try db.execute(sql: "UPDATE devices SET used = ? WHERE id = ?", arguments: [used, device])
            return try measures(of: [device], db)
        }
    }

    /// Turns a combined source back into one source per device. They take the old source's place in
    /// the priority order, in its inner order; the first keeps the old source's id, so boards showing
    /// that source show its first device.
    public static func splitUp(source: Int64, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT position, used FROM sources WHERE id = ?", arguments: [source]) else { return [] }
            let position: Int = row["position"], used: Bool = row["used"]
            let devices = try Row.fetchAll(db, sql: "SELECT id, name, coalesce(kind, 'unsorted') AS kind FROM devices WHERE source_id = ? ORDER BY position, id", arguments: [source])
            guard devices.count > 1 else { return [] }
            try db.execute(sql: "UPDATE sources SET position = position + ? WHERE position > ?", arguments: [devices.count - 1, position])
            for (i, d) in devices.enumerated() {
                let name = (d["name"] as String).trimmingCharacters(in: .whitespaces)
                let kind: String = d["kind"]
                let id: Int64
                if i == 0 {
                    try db.execute(sql: "UPDATE sources SET name = ?, kind = ?, is_app = ? WHERE id = ?",
                                   arguments: [name, kind, isApp(kind), source])
                    id = source
                } else {
                    try db.execute(sql: "INSERT INTO sources (name, kind, position, used, is_app) VALUES (?,?,?,?,?)",
                                   arguments: [name, kind, position + i, used, isApp(kind)])
                    id = db.lastInsertedRowID
                }
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = 0 WHERE id = ?", arguments: [id, d["id"] as Int64])
            }
            return try measures(of: devices.map { $0["id"] }, db)
        }
    }

    /// Makes two or more sources one. It takes the place of the highest of them in the priority
    /// order, keeps its id, and is called `name` (or the highest one's name). Inside, devices keep
    /// the sources' order, then each source's inner order.
    public static func combine(sources ids: [Int64], name: String? = nil, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.write { db in
            let list = ids.map(String.init).joined(separator: ",")
            let sources = try Int64.fetchAll(db, sql: "SELECT id FROM sources WHERE id IN (\(list)) ORDER BY position")
            guard sources.count > 1, let target = sources.first else { return [] }
            let devices = try Int64.fetchAll(db, sql: """
                SELECT d.id FROM devices d JOIN sources s ON s.id = d.source_id WHERE s.id IN (\(list)) ORDER BY s.position, d.position, d.id
                """)
            for (i, d) in devices.enumerated() {
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = ? WHERE id = ?", arguments: [target, i, d])
            }
            for s in sources.dropFirst() {
                try db.execute(sql: "UPDATE boards SET source_id = ? WHERE source_id = ?", arguments: [target, s])
                try SourceOrder.removeSource(s, db)
            }
            try db.execute(sql: "UPDATE sources SET is_app = 0 WHERE id = ?", arguments: [target])
            if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                try db.execute(sql: "UPDATE sources SET name = ? WHERE id = ?", arguments: [name, target])
            }
            return try measures(of: devices, db)
        }
    }

    /// Moves a device to `index` in a source's inner order: inside its own source, a change of
    /// order; onto another source, a move. A source left with no devices goes.
    public static func move(device: Int64, to source: Int64, at index: Int, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.write { db in
            guard let from = try Int64.fetchOne(db, sql: "SELECT source_id FROM devices WHERE id = ?", arguments: [device]),
                  try Bool.fetchOne(db, sql: "SELECT count(*) > 0 FROM sources WHERE id = ?", arguments: [source]) == true else { return [] }
            var inner = try Int64.fetchAll(db, sql: "SELECT id FROM devices WHERE source_id = ? ORDER BY position, id", arguments: [source])
            let old = inner
            if let i = inner.firstIndex(of: device) {
                inner.remove(at: i)
                inner.insert(device, at: max(0, min(i < index ? index - 1 : index, inner.count)))
            } else {
                inner.insert(device, at: max(0, min(index, inner.count)))
            }
            if from == source && inner == old { return [] }
            for (i, d) in inner.enumerated() {
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = ? WHERE id = ?", arguments: [source, i, d])
            }
            var touched = inner
            if from != source {
                let left = try Int64.fetchAll(db, sql: "SELECT id FROM devices WHERE source_id = ? ORDER BY position, id", arguments: [from])
                if left.isEmpty {
                    try db.execute(sql: "UPDATE boards SET source_id = ? WHERE source_id = ?", arguments: [source, from])
                    try SourceOrder.removeSource(from, db)
                } else {
                    for (i, d) in left.enumerated() {
                        try db.execute(sql: "UPDATE devices SET position = ? WHERE id = ?", arguments: [i, d])
                    }
                    touched += left
                }
                try db.execute(sql: "UPDATE sources SET is_app = 0 WHERE id = ?", arguments: [source])
            }
            return try measures(of: touched, db)
        }
    }

    /// Clears the "new" mark on devices, once they've been shown.
    public static func markSeen(in database: AppDatabase) throws {
        try database.pool.write { db in try db.execute(sql: "UPDATE devices SET is_new = 0 WHERE is_new = 1") }
    }

    static func isApp(_ kind: String) -> Bool {
        kind != DeviceKind.watch.rawValue && kind != DeviceKind.phone.rawValue
    }

    /// The metrics these devices have records for.
    static func measures(of devices: [Int64], _ db: Database) throws -> Set<Int64> {
        guard !devices.isEmpty else { return [] }
        return Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT measure_id FROM measure_devices WHERE device_id IN (\(devices.map(String.init).joined(separator: ",")))"))
    }
}

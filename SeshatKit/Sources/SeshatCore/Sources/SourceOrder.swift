import Foundation
import GRDB

/// One source's place in the priority order: one app, or a set of devices of one type.
public struct PriorityRow: Sendable, Identifiable, Hashable {
    public var id: Int64 { sourceID }
    public var sourceID: Int64
    public var name: String
    public var kind: String
    public var position: Int
    public var used: Bool
    /// One app (true) or a set of devices (false).
    public var isApp: Bool
    public var deviceCount: Int
    public var recordCount: Int
    public var first: Date?
    public var last: Date?
}

/// Sources and the one priority order every metric is merged by.
///
/// On import, watches become one source ("Apple Watch") and phones another ("iPhone"); each app is
/// a source of its own, and so is a device that couldn't be sorted. Inside a combined source the
/// device with the most recent record comes first. A device first seen in a later import joins the
/// source for its type at the top, marked as new.
public enum SourceOrder {
    /// Wearables that are not Apple Watches, whose apps come after watches in the starting order.
    static let knownWearables = ["whoop", "oura", "garmin", "fitbit", "polar", "coros", "suunto", "withings", "amazfit", "ultrahuman"]

    /// The starting order's groups: watches, phones, apps from other wearables, other apps, then
    /// anything not sorted. Phones come above wearables' apps because Apple Health ranks its own
    /// devices above apps: with a band's app above the phones, steps on the developer's export no
    /// longer matched the Health app (3 of 5 checked days off by up to 22%).
    static func group(kind: String, name: String) -> Int {
        switch kind {
        case DeviceKind.watch.rawValue: return 0
        case DeviceKind.phone.rawValue: return 1
        case DeviceKind.unsorted.rawValue: return 4
        default:
            let lower = name.lowercased()
            return knownWearables.contains(where: { lower.contains($0) }) ? 2 : 3
        }
    }

    static func combinedName(_ kind: String) -> String {
        kind == DeviceKind.watch.rawValue ? "Apple Watch" : "iPhone"
    }

    private struct Dev {
        var id: Int64, name: String, kind: String, last: Int64
        var combined: Bool { kind == DeviceKind.watch.rawValue || kind == DeviceKind.phone.rawValue }
    }

    private static func devices(_ db: Database, where clause: String = "1 = 1") throws -> [Dev] {
        try Row.fetchAll(db, sql: "SELECT id, name, coalesce(kind, 'unsorted') AS kind, coalesce(last, 0) AS last FROM devices WHERE \(clause)").map {
            Dev(id: $0["id"], name: ($0["name"] as String).trimmingCharacters(in: .whitespaces), kind: $0["kind"], last: $0["last"])
        }
    }

    // MARK: Building

    /// Builds every source from scratch. `startingOrder` is a list of devices in the order to keep
    /// (the prototype's steps order, when moving over): their sources come first, in the order their
    /// devices first appear, and inside a combined source those devices keep that order. Every
    /// other source follows by group, most recent first. `used` carries over devices left out.
    static func build(_ db: Database, startingOrder: [Int64] = [], used: [Int64: Bool] = [:]) throws {
        let all = try devices(db)
        try db.execute(sql: "DELETE FROM sources")
        try db.execute(sql: "UPDATE devices SET source_id = NULL, position = 0, is_new = 0")
        guard !all.isEmpty else { return }

        // Sources: one per type for watches and phones, one per app or unsorted device (same id as the device).
        var nextID = (all.map(\.id).max() ?? 0) + 1
        var combinedID: [String: Int64] = [:]
        var sourceOf: [Int64: Int64] = [:]
        struct Src { var id: Int64, name: String, kind: String, isApp: Bool, last: Int64 }
        var sources: [Int64: Src] = [:]
        for d in all {
            if d.combined {
                let id = combinedID[d.kind] ?? { defer { nextID += 1 }; return nextID }()
                combinedID[d.kind] = id
                sourceOf[d.id] = id
                var s = sources[id] ?? Src(id: id, name: combinedName(d.kind), kind: d.kind, isApp: false, last: 0)
                s.last = max(s.last, d.last)
                sources[id] = s
            } else {
                sourceOf[d.id] = d.id
                sources[d.id] = Src(id: d.id, name: d.name, kind: d.kind, isApp: true, last: d.last)
            }
        }

        // The order of sources.
        var order: [Int64] = []
        for device in startingOrder {
            if let s = sourceOf[device], !order.contains(s) { order.append(s) }
        }
        let rest = sources.values.filter { !order.contains($0.id) }.sorted {
            let (a, b) = (group(kind: $0.kind, name: $0.name), group(kind: $1.kind, name: $1.name))
            if a != b { return a < b }
            if $0.last != $1.last { return $0.last > $1.last }
            return $0.id < $1.id
        }
        order += rest.map(\.id)
        for (position, id) in order.enumerated() {
            let s = sources[id]!
            try db.execute(sql: "INSERT INTO sources (id, name, kind, position, used, is_app) VALUES (?,?,?,?,1,?)",
                           arguments: [s.id, s.name, s.kind, position, s.isApp])
        }

        // Inner order: the starting order first, then most recent first.
        let startIndex = Dictionary(startingOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let bySource = Dictionary(grouping: all) { sourceOf[$0.id]! }
        for (source, members) in bySource {
            let inner = members.sorted {
                let (a, b) = (startIndex[$0.id] ?? Int.max, startIndex[$1.id] ?? Int.max)
                if a != b { return a < b }
                if $0.last != $1.last { return $0.last > $1.last }
                return $0.id < $1.id
            }
            for (position, d) in inner.enumerated() {
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = ?, used = ? WHERE id = ?",
                               arguments: [source, position, used[d.id] ?? true, d.id])
            }
        }
    }

    /// Moves over from the prototype, which held an order per measure for steps and resting heart
    /// rate. The steps order becomes the starting order. Boards that showed one device now show its source.
    static func moveFromPrototype(_ db: Database) throws {
        var startingOrder: [Int64] = []
        var used: [Int64: Bool] = [:]
        if let steps = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = 'HKQuantityTypeIdentifierStepCount'") {
            for row in try Row.fetchAll(db, sql: "SELECT source_id, used FROM priorities WHERE measure_id = ? ORDER BY position", arguments: [steps]) {
                let device: Int64 = row[0]
                startingOrder.append(device)
                used[device] = (row[1] as Int) != 0
            }
        }
        try build(db, startingOrder: startingOrder, used: used)
        try db.execute(sql: """
            UPDATE boards SET source_id = (SELECT d.source_id FROM devices d WHERE d.id = boards.source_id)
            WHERE source_id IS NOT NULL AND source_id != 0
            """)
    }

    /// Gives a source to every device without one: called after every import and feed file.
    ///
    /// - No sources yet (the first import): the whole starting order.
    /// - A new watch or phone joins the source for its type at the top of its inner order, marked new.
    /// - A new app (or unsorted device) becomes a source of its own, after the last source of its group.
    /// - A device that was Not sorted, alone in its own source, and is now known to be a watch or a
    ///   phone moves into the source for its type.
    public static func ensureSources(_ db: Database) throws {
        if try Int.fetchOne(db, sql: "SELECT count(*) FROM sources") == 0 {
            try build(db)
            return
        }
        // Sorted since: leave the lone unsorted source and join the right one.
        for row in try Row.fetchAll(db, sql: """
            SELECT d.id, s.id AS source FROM devices d JOIN sources s ON s.id = d.source_id
            WHERE d.kind IN ('watch', 'phone') AND s.is_app = 1
              AND (SELECT count(*) FROM devices x WHERE x.source_id = s.id) = 1
            """) {
            try removeSource(row["source"], db)
            try db.execute(sql: "UPDATE devices SET source_id = NULL WHERE id = ?", arguments: [row["id"] as Int64])
        }
        // An app's source follows its device's kind (app or unsorted).
        try db.execute(sql: """
            UPDATE sources SET kind = d.kind
              FROM (SELECT source_id, min(kind) AS kind FROM devices GROUP BY source_id HAVING count(*) = 1) AS d
              WHERE d.source_id = sources.id AND sources.is_app = 1 AND d.kind IN ('app', 'unsorted')
            """)
        // New devices, oldest first, so the newest ends on top.
        for d in try devices(db, where: "source_id IS NULL").sorted(by: { ($0.last, $0.id) < ($1.last, $1.id) }) {
            if d.combined, let source = try Int64.fetchOne(db, sql: """
                SELECT id FROM sources WHERE is_app = 0 AND kind = ? ORDER BY position LIMIT 1
                """, arguments: [d.kind]) {
                try db.execute(sql: "UPDATE devices SET position = position + 1 WHERE source_id = ?", arguments: [source])
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = 0, is_new = 1 WHERE id = ?", arguments: [source, d.id])
                continue
            }
            let name = d.combined ? combinedName(d.kind) : d.name
            let position = try insertionPoint(group: group(kind: d.kind, name: name), db)
            try db.execute(sql: "UPDATE sources SET position = position + 1 WHERE position >= ?", arguments: [position])
            if d.combined {
                try db.execute(sql: "INSERT INTO sources (name, kind, position, used, is_app) VALUES (?,?,?,1,0)", arguments: [name, d.kind, position])
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = 0, is_new = 1 WHERE id = ?", arguments: [db.lastInsertedRowID, d.id])
            } else {
                let taken = try Bool.fetchOne(db, sql: "SELECT count(*) > 0 FROM sources WHERE id = ?", arguments: [d.id]) ?? false
                if taken {
                    try db.execute(sql: "INSERT INTO sources (name, kind, position, used, is_app) VALUES (?,?,?,1,1)", arguments: [name, d.kind, position])
                } else {
                    try db.execute(sql: "INSERT INTO sources (id, name, kind, position, used, is_app) VALUES (?,?,?,?,1,1)", arguments: [d.id, name, d.kind, position])
                }
                try db.execute(sql: "UPDATE devices SET source_id = ?, position = 0, is_new = 1 WHERE id = ?", arguments: [db.lastInsertedRowID, d.id])
            }
        }
    }

    /// Just after the last source whose group comes no later than `group`.
    static func insertionPoint(group g: Int, _ db: Database) throws -> Int {
        var point = 0
        for row in try Row.fetchAll(db, sql: "SELECT name, kind, position FROM sources ORDER BY position") {
            if group(kind: row["kind"], name: row["name"]) <= g { point = (row["position"] as Int) + 1 }
        }
        return point
    }

    static func removeSource(_ id: Int64, _ db: Database) throws {
        guard let position = try Int.fetchOne(db, sql: "SELECT position FROM sources WHERE id = ?", arguments: [id]) else { return }
        try db.execute(sql: "DELETE FROM sources WHERE id = ?", arguments: [id])
        try db.execute(sql: "UPDATE sources SET position = position - 1 WHERE position > ?", arguments: [position])
        try db.execute(sql: "UPDATE boards SET source_id = NULL WHERE source_id = ?", arguments: [id])
    }

    // MARK: Reading the order

    /// The whole order, every source, with its devices' records counted together.
    public static func order(in database: AppDatabase) throws -> [PriorityRow] {
        try database.pool.read { db in try order(db) }
    }

    /// The order. With a measure: only the sources that have records for it, counted for it.
    public static func order(_ db: Database, measureID: Int64? = nil) throws -> [PriorityRow] {
        func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        let counts = measureID == nil
            ? "SELECT id AS device_id, record_count AS n, first AS f, last AS l FROM devices"
            : "SELECT device_id, record_count AS n, first AS f, last AS l FROM measure_devices WHERE measure_id = \(measureID!)"
        return try Row.fetchAll(db, sql: """
            SELECT s.id, s.name, s.kind, s.position, s.used, s.is_app, count(d.id) AS devices,
                   coalesce(sum(x.n), 0) AS n, min(x.f) AS f, max(x.l) AS l
            FROM sources s
            JOIN devices d ON d.source_id = s.id
            \(measureID == nil ? "LEFT " : "")JOIN (\(counts)) x ON x.device_id = d.id
            GROUP BY s.id ORDER BY s.position
            """).map { row in
            PriorityRow(sourceID: row["id"], name: row["name"], kind: row["kind"], position: row["position"],
                        used: (row["used"] as Int) != 0, isApp: (row["is_app"] as Int) != 0, deviceCount: row["devices"],
                        recordCount: row["n"], first: date(row["f"]), last: date(row["l"]))
        }
    }

    /// Section 5's flat list: each used source in order and, inside it, its used devices in their
    /// inner order. Merging takes this list, so a later step can pass a different one.
    public static func flatOrder(_ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT d.id FROM devices d JOIN sources s ON s.id = d.source_id
            WHERE s.used = 1 AND d.used = 1
            ORDER BY s.position, d.position, d.id
            """)
    }

    /// Used sources, in order.
    public static func usedSources(_ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: "SELECT id FROM sources WHERE used = 1 ORDER BY position")
    }

    // MARK: Changing the order

    /// Saves a new order of sources and their "used" ticks, then re-merges every metric, here or
    /// (with `remerge: false`) by the caller, as the app does in the background with `Remerger`.
    public static func setOrder(_ rows: [PriorityRow], remerge: Bool = true, in database: AppDatabase) throws {
        try database.pool.write { db in
            for (i, r) in rows.enumerated() {
                try db.execute(sql: "UPDATE sources SET position = ?, used = ? WHERE id = ?", arguments: [i, r.used, r.sourceID])
            }
            if remerge { try Self.remerge(db) }
        }
    }

    /// Back to the starting order: by group, most recent first, every source and device used.
    public static func resetOrder(remerge: Bool = true, in database: AppDatabase) throws {
        try database.pool.write { db in
            let boards = try Row.fetchAll(db, sql: "SELECT b.id, d.id AS device FROM boards b JOIN devices d ON d.source_id = b.source_id AND d.position = 0")
            try build(db)
            for b in boards {
                try db.execute(sql: "UPDATE boards SET source_id = (SELECT source_id FROM devices WHERE id = ?) WHERE id = ?",
                               arguments: [b["device"] as Int64, b["id"] as Int64])
            }
            if remerge { try Self.remerge(db) }
        }
    }

    static func remerge(_ db: Database) throws {
        try Merger.mergeAll(db)
        try Summaries.buildAll(db)
    }
}

extension SourceOrder {
    /// For each source that combines more than one device recording a metric, those devices
    /// (id and name) in their inner order: what the chart's sources popover can open (EXPL-02A).
    public static func combinedDevices(measureID: Int64, in database: AppDatabase) throws -> [Int64: [(id: Int64, name: String)]] {
        let rows = try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT d.id, d.name, d.source_id FROM devices d JOIN measure_devices md ON md.device_id = d.id AND md.measure_id = ?
                WHERE d.source_id IS NOT NULL
                ORDER BY d.position, d.id
                """, arguments: [measureID])
        }
        var bySource: [Int64: [(id: Int64, name: String)]] = [:]
        for r in rows {
            let name = (r[1] as String).trimmingCharacters(in: .whitespaces)
            bySource[r[2], default: []].append((r[0], name.isEmpty ? "Unnamed device" : name))
        }
        return bySource.filter { $0.value.count > 1 }
    }
}

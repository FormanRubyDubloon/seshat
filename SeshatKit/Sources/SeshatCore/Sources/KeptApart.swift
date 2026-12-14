import Foundation
import GRDB

/// Sources kept apart from a metric's merge (fourth brief: WHOOP and Apple disagree too much to
/// share a line).
///
/// A source kept apart from a metric is left out of that metric's merge and becomes a metric of its
/// own, "Resting heart rate (WHOOP)", in the same group. The new metric owns no records: it reads
/// its parent's records, from that source's devices only, so imports need to know nothing of it.
/// Its counts in `measure_devices` mirror the parent's for those devices, which is what lists it in
/// the Explorer, the merge queue and the summaries; `sync` brings them up to date.
///
/// The choice is held per metric and source in `kept_apart`, so later groupings of sources can build
/// on it.
public enum KeptApart {
    /// Kept apart from the start: WHOOP, for the metrics where it and the watch measure differently.
    /// Respiratory rate and blood oxygen agree closely and stay merged.
    static let defaultSource = "WHOOP"
    static let defaultMetrics = [
        "HKQuantityTypeIdentifierRestingHeartRate", "HKQuantityTypeIdentifierHeartRate",
        "HKQuantityTypeIdentifierActiveEnergyBurned", "HKQuantityTypeIdentifierStepCount",
        "HKCategoryTypeIdentifierSleepAnalysis",
    ]

    /// A kept-apart metric's identifier is its parent's, then "@" and the source's id.
    public static func base(_ identifier: String) -> String {
        identifier.firstIndex(of: "@").map { String(identifier[..<$0]) } ?? identifier
    }

    static func identifier(_ base: String, source: Int64) -> String { "\(base)@\(source)" }

    /// What one metric's merge reads: whose records, and which devices are left out.
    struct Scope {
        var records: Int64
        var leftOut: Set<Int64>
        var isApart: Bool
    }

    static func scope(measureID: Int64, _ db: Database) throws -> Scope {
        // Migrations before v12 merge without it.
        guard try exists(db) else { return Scope(records: measureID, leftOut: [], isApart: false) }
        if let parent = try Int64.fetchOne(db, sql: "SELECT parent_id FROM measures WHERE id = ?", arguments: [measureID]) {
            // Its own counts hold only its source's devices.
            return Scope(records: parent, leftOut: [], isApart: true)
        }
        let leftOut = Set(try Int64.fetchAll(db, sql: """
            SELECT d.id FROM devices d JOIN kept_apart k ON k.source_id = d.source_id WHERE k.measure_id = ?
            """, arguments: [measureID]))
        return Scope(records: measureID, leftOut: leftOut, isApart: false)
    }

    /// The sources kept apart from a metric.
    public static func sources(measureID: Int64, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.read { db in
            Set(try Int64.fetchAll(db, sql: "SELECT source_id FROM kept_apart WHERE measure_id = ?", arguments: [measureID]))
        }
    }

    /// Keeps a source apart from a metric, or puts it back. Returns the metrics to merge again: the
    /// metric itself and, while the source is apart, its own metric.
    @discardableResult
    public static func set(measureID: Int64, sourceID: Int64, apart: Bool, in database: AppDatabase) throws -> Set<Int64> {
        try database.pool.write { db in
            if apart {
                try db.execute(sql: "INSERT OR IGNORE INTO kept_apart (measure_id, source_id) VALUES (?, ?)", arguments: [measureID, sourceID])
            } else {
                try db.execute(sql: "DELETE FROM kept_apart WHERE measure_id = ? AND source_id = ?", arguments: [measureID, sourceID])
            }
            try sync(db)
            var ids: Set<Int64> = [measureID]
            if let child = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE parent_id = ? AND apart_source = ?",
                                              arguments: [measureID, sourceID]) { ids.insert(child) }
            return ids
        }
    }

    /// The metrics to merge again after the upgrade that set the defaults, once; nil when none.
    public static func takePendingRemerge(in database: AppDatabase) throws -> Set<Int64>? {
        try database.pool.write { db in
            guard try exists(db),
                  try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM app_state WHERE name = 'kept_apart_remerge')") ?? false else { return nil }
            try db.execute(sql: "DELETE FROM app_state WHERE name = 'kept_apart_remerge'")
            let parents = Set(try Int64.fetchAll(db, sql: "SELECT DISTINCT measure_id FROM kept_apart"))
            return parents.union(try children(of: parents, db))
        }
    }

    /// The kept-apart metrics of these metrics.
    static func children(of measures: Set<Int64>, _ db: Database) throws -> Set<Int64> {
        guard !measures.isEmpty else { return [] }
        return Set(try Int64.fetchAll(db, sql: "SELECT id FROM measures WHERE parent_id IN (\(measures.map(String.init).joined(separator: ",")))"))
    }

    /// Brings the kept-apart metrics in line with `kept_apart`: sets WHOOP apart the first time it is
    /// seen, makes or renames each metric, removes those no longer wanted, and copies their counts
    /// from their parents. Run whenever the parents' counts or the sources change.
    public static func sync(_ db: Database) throws {
        guard try exists(db) else { return }
        let done = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM app_state WHERE name = 'kept_apart_defaults')") ?? false
        if !done, let whoop = try Int64.fetchOne(db, sql: "SELECT id FROM sources WHERE name = ? ORDER BY id LIMIT 1", arguments: [defaultSource]) {
            for identifier in defaultMetrics {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO kept_apart (measure_id, source_id) SELECT id, ? FROM measures WHERE identifier = ?
                    """, arguments: [whoop, identifier])
            }
            try db.execute(sql: "INSERT INTO app_state (name, value) VALUES ('kept_apart_defaults', '1')")
        }
        try db.execute(sql: "DELETE FROM kept_apart WHERE source_id NOT IN (SELECT id FROM sources)")

        // Each wanted metric, made or renamed.
        let chosen = try hasNames(db) ? "k.name" : "NULL"
        for row in try Row.fetchAll(db, sql: """
            SELECT m.id, m.identifier, m.name, m.unit, m.group_name, m.kind, s.id AS source, s.name AS source_name,
              \(chosen) AS chosen
            FROM kept_apart k JOIN measures m ON m.id = k.measure_id JOIN sources s ON s.id = k.source_id
            """) {
            let identifier = identifier(row["identifier"], source: row["source"])
            let name = (row["chosen"] as String?) ?? defaultName(row["name"], source: row["source_name"])
            try db.execute(sql: """
                INSERT INTO measures (identifier, name, unit, group_name, kind, parent_id, apart_source) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(identifier) DO UPDATE SET name = excluded.name, unit = excluded.unit, group_name = excluded.group_name,
                    kind = excluded.kind, parent_id = excluded.parent_id, apart_source = excluded.apart_source
                """, arguments: [identifier, name, row["unit"], row["group_name"], row["kind"], row["id"], row["source"]])
        }
        // Those no longer wanted, with everything kept for them.
        let gone = try Int64.fetchAll(db, sql: """
            SELECT id FROM measures m WHERE parent_id IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM kept_apart k WHERE k.measure_id = m.parent_id AND k.source_id = m.apart_source)
            """)
        for id in gone {
            for table in ["merged", "summaries", "measure_devices", "tiles"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE measure_id = ?", arguments: [id])
            }
            try db.execute(sql: "DELETE FROM measures WHERE id = ?", arguments: [id])
        }
        // Counts: the parent's, for the source's devices.
        try db.execute(sql: """
            DELETE FROM measure_devices WHERE measure_id IN (SELECT id FROM measures WHERE parent_id IS NOT NULL);
            INSERT INTO measure_devices (measure_id, device_id, record_count, first, last)
              SELECT c.id, md.device_id, md.record_count, md.first, md.last
              FROM measures c JOIN measure_devices md ON md.measure_id = c.parent_id
              JOIN devices d ON d.id = md.device_id AND d.source_id = c.apart_source
              WHERE c.parent_id IS NOT NULL;
            """)
    }

    /// "Sleep (WHOOP)": a kept-apart metric's name until one is chosen.
    public static func defaultName(_ metric: String, source: String) -> String { "\(metric) (\(source))" }

    /// Names the metric a source kept apart from `measureID` makes. An empty name goes back to
    /// "Metric (Source)". Merging the source back forgets the name.
    public static func rename(measureID: Int64, sourceID: Int64, to name: String, in database: AppDatabase) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try database.pool.write { db in
            try db.execute(sql: "UPDATE kept_apart SET name = ? WHERE measure_id = ? AND source_id = ?",
                           arguments: [trimmed.isEmpty ? nil : trimmed, measureID, sourceID])
            try sync(db)
        }
    }

    /// One source of a metric, for the Settings tab that lists them.
    public struct SourceRow: Sendable, Hashable, Identifiable {
        public var id: Int64 { sourceID }
        public var sourceID: Int64
        public var sourceName: String
        public var recordCount: Int
        /// Kept apart: the metric it makes, and that metric's name.
        public var ownMetricID: Int64?
        public var ownName: String?
        /// The name it would have, or has, before one is chosen.
        public var defaultName: String
        public var isApart: Bool { ownMetricID != nil }
    }

    /// A metric recorded by more than one source, and those sources.
    public struct MetricRow: Sendable, Hashable, Identifiable {
        public var id: Int64 { metricID }
        public var metricID: Int64
        public var name: String
        public var group: String
        public var sources: [SourceRow]
    }

    /// Every metric that more than one source records, or that has a source kept apart, by group and
    /// name, with its sources, most records first.
    public static func overview(in database: AppDatabase) throws -> [MetricRow] {
        try database.pool.read { db in
            guard try exists(db) else { return [] }
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id, m.name, m.group_name, s.id AS source, s.name AS source_name, sum(md.record_count) AS n,
                  c.id AS own, c.name AS own_name
                FROM measures m
                JOIN measure_devices md ON md.measure_id = m.id
                JOIN devices d ON d.id = md.device_id
                JOIN sources s ON s.id = d.source_id
                LEFT JOIN measures c ON c.parent_id = m.id AND c.apart_source = s.id
                WHERE m.parent_id IS NULL
                GROUP BY m.id, s.id
                ORDER BY m.group_name, m.name, n DESC
                """)
            var out: [MetricRow] = []
            for row in rows {
                let id: Int64 = row["id"]
                if out.last?.metricID != id {
                    out.append(MetricRow(metricID: id, name: row["name"], group: row["group_name"] ?? "", sources: []))
                }
                out[out.count - 1].sources.append(SourceRow(
                    sourceID: row["source"], sourceName: row["source_name"], recordCount: row["n"],
                    ownMetricID: row["own"], ownName: row["own_name"],
                    defaultName: defaultName(row["name"], source: row["source_name"])))
            }
            return out.filter { $0.sources.count > 1 || $0.sources.contains(where: \.isApart) }
        }
    }

    /// Whether the database has come as far as v13, which holds chosen names.
    static func hasNames(_ db: Database) throws -> Bool {
        try db.columns(in: "kept_apart").contains { $0.name == "name" }
    }

    /// Leaves out of a sum over `measure_devices` the rows that mirror a parent's.
    static let notMirrored = "measure_id NOT IN (SELECT id FROM measures WHERE parent_id IS NOT NULL)"

    /// Whether the database has come as far as v12.
    static func exists(_ db: Database) throws -> Bool { try db.tableExists("kept_apart") }
}

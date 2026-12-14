import Foundation
import GRDB

/// Metrics made from an app's own extras on its sleep records, such as a band's recovery score:
/// one value a night, named for what it is ("Recovery (WHOOP)").
///
/// An app key counts when it holds a number on at least 30 nights. Its value for a night is the
/// one on the record that ends last. The values become records of a metric of their own, so they
/// chart, merge and appear in the Explorer like any other; the originals stay in the sleep records.
public enum ExtraMetrics {
    static let prefix = "SeshatExtra:"

    public static func isExtra(_ identifier: String) -> Bool { identifier.hasPrefix(prefix) }

    /// "WHOOP Recovery" from WHOOP → "Recovery (WHOOP)"; another key keeps its words.
    static func name(key: String, source: String) -> String {
        let words = SourceProfiles.extraName(key) ?? key
        guard !source.isEmpty else { return words }
        if words.lowercased().hasPrefix(source.lowercased() + " ") {
            let rest = words.dropFirst(source.count + 1)
            return rest.prefix(1).uppercased() + rest.dropFirst() + " (\(source))"
        }
        return "\(words) (\(source))"
    }

    /// Removes extra metrics whose records all hold one value, with everything kept for them
    /// (merged values, summaries, dashboard tiles, source choices). Returns how many went.
    @discardableResult
    public static func removeConstant(_ db: Database) throws -> Int {
        let ids = try Int64.fetchAll(db, sql: """
            SELECT m.id FROM measures m WHERE substr(m.identifier, 1, ?) = ?
              AND (SELECT count(DISTINCT value) FROM records r WHERE r.measure_id = m.id) <= 1
            """, arguments: [prefix.count, prefix])
        guard !ids.isEmpty else { return 0 }
        let list = ids.map(String.init).joined(separator: ",")
        let tables = try String.fetchAll(db, sql: """
            SELECT t.name FROM sqlite_master t WHERE t.type = 'table'
              AND EXISTS (SELECT 1 FROM pragma_table_info(t.name) c WHERE c.name = 'measure_id')
            """)
        for table in tables {
            try db.execute(sql: "DELETE FROM \"\(table)\" WHERE measure_id IN (\(list))")
        }
        try db.execute(sql: "DELETE FROM measures WHERE id IN (\(list))")
        return ids.count
    }

    /// Finds the extras and writes their nightly values. Returns the metrics that gained records.
    @discardableResult
    public static func sync(_ db: Database) throws -> Set<Int64> {
        guard let sleep = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [Summaries.sleepIdentifier]) else { return [] }
        // A device's source name, or its own before sources are built (the first import).
        let sourceNames = Dictionary(try Row.fetchAll(db, sql: """
            SELECT d.id, coalesce(s.name, trim(d.name)) FROM devices d LEFT JOIN sources s ON s.id = d.source_id
            """).map { ($0[0] as Int64, $0[1] as String) }, uniquingKeysWith: { a, _ in a })
        // Candidate keys: an app's own (not Apple's), not bookkeeping, holding numbers.
        var keys: [(device: Int64, key: String)] = []
        for row in try Row.fetchAll(db, sql: """
            SELECT r.device_id AS d, j.key AS k, count(DISTINCT r.end / 86400) AS nights,
                   count(DISTINCT CAST(j.value AS TEXT)) AS vals
            FROM records r, json_each(r.metadata) j
            WHERE r.measure_id = ? AND r.metadata IS NOT NULL AND j.key NOT LIKE 'HK%'
              AND CAST(j.value AS TEXT) GLOB '[0-9-]*'
            GROUP BY 1, 2
            """, arguments: [sleep]) {
            let key: String = row["k"], nights: Int = row["nights"], values: Int = row["vals"]
            // A value that never changes (a setting, such as Sleep Cycle's analysis method) is no metric.
            guard nights >= 30, values >= 2, SourceProfiles.extraName(key) != nil else { continue }
            keys.append((row["d"], key))
        }
        var changed: Set<Int64> = []
        for (device, key) in keys {
            let identifier = "\(prefix)\(Summaries.sleepIdentifier):\(key)"
            try db.execute(sql: """
                INSERT INTO measures (identifier, name, unit, group_name, kind) VALUES (?, ?, '', 'Sleep', 'reading')
                ON CONFLICT(identifier) DO NOTHING
                """, arguments: [identifier, name(key: key, source: sourceNames[device] ?? "")])
            guard let measure = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [identifier]) else { continue }
            // The night's value: on the record that ends last.
            var best: [Int64: (end: Int64, value: Double, importID: Int64)] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT r.start, r.end, CAST(json_extract(r.metadata, '$."' || ? || '"') AS REAL) AS v, r.import_id
                FROM records r WHERE r.measure_id = ? AND r.device_id = ? AND r.metadata IS NOT NULL
                  AND json_extract(r.metadata, '$."' || ? || '"') IS NOT NULL
                """, arguments: [key, sleep, device, key]) {
                let start: Int64 = row[0], end: Int64 = row[1], importID: Int64 = row[3]
                let value: Double? = row[2]
                guard let v = value else { continue }
                let night = Merger.countingDay(kind: .stretch, start: start, end: end)
                if let b = best[night], b.end >= end { continue }
                best[night] = (end, v, importID)
            }
            let before = try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE measure_id = ?", arguments: [measure]) ?? 0
            // A night whose value moved (a later record) replaces the old one.
            for (night, b) in best {
                try db.execute(sql: """
                    DELETE FROM records WHERE measure_id = ? AND device_id = ? AND start >= ? AND start < ? AND NOT (start = ? AND value = ?)
                    """, arguments: [measure, device, night, Merger.dayEnd(night), b.end, b.value])
                try db.execute(sql: """
                    INSERT OR IGNORE INTO records (measure_id, device_id, start, end, value, import_id) VALUES (?, ?, ?, ?, ?, ?)
                    """, arguments: [measure, device, b.end, b.end, b.value, b.importID])
            }
            let after = try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE measure_id = ?", arguments: [measure]) ?? 0
            if after != before { changed.insert(measure) }
        }
        return changed
    }
}

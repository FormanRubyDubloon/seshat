import Foundation
import GRDB

/// What the finished-import screen shows: totals, sources found, and what was skipped.
public struct ImportSummary: Sendable {
    public struct SourceRow: Sendable, Identifiable {
        public var id: String { name }
        public var name: String
        public var kind: String          // "Device" or "App"
        public var recordCount: Int
        public var first: Date?
        public var last: Date?
    }

    public var lastImport: ImportRecord
    public var records: Int
    public var measures: Int
    public var workouts: Int
    public var ecgs: Int
    public var firstDate: Date?
    public var lastDate: Date?
    public var exportDate: Date?
    public var sources: [SourceRow]

    /// Whole years between the first and last record, at least 1.
    public var yearsCovered: Int {
        guard let firstDate, let lastDate else { return 0 }
        let years = Calendar(identifier: .gregorian).dateComponents([.year], from: firstDate, to: lastDate).year ?? 0
        return max(1, years + 1)
    }

    /// The latest finished export import, or nil if none has run.
    public static func load(_ database: AppDatabase) throws -> ImportSummary? {
        try database.pool.read { db in
            guard let last = try ImportRecord.fetchOne(db, sql: """
                SELECT * FROM imports WHERE status = 'finished' AND kind = 'export' ORDER BY id DESC LIMIT 1
                """) else { return nil }
            let totals = try Row.fetchOne(db, sql: """
                SELECT sum(record_count) AS n, count(DISTINCT measure_id) AS m, min(first) AS f, max(last) AS l FROM measure_devices WHERE \(KeptApart.notMirrored)
                """)!
            let workouts = try Int.fetchOne(db, sql: "SELECT count(*) FROM workouts") ?? 0
            let ecgs = try Int.fetchOne(db, sql: "SELECT count(*) FROM ecgs") ?? 0
            let rows = try Row.fetchAll(db, sql: """
                SELECT d.name, d.kind, sum(ms.record_count) AS n, min(ms.first) AS f, max(ms.last) AS l
                FROM measure_devices ms JOIN devices d ON d.id = ms.device_id
                WHERE ms.\(KeptApart.notMirrored)
                GROUP BY d.id ORDER BY n DESC
                """)
            func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
            let sources = rows.map { row in
                SourceRow(name: (row["name"] as String).trimmingCharacters(in: .whitespaces),
                          kind: row["kind"] ?? "app", recordCount: row["n"], first: date(row["f"]), last: date(row["l"]))
            }
            return ImportSummary(lastImport: last, records: totals["n"] ?? 0, measures: totals["m"] ?? 0, workouts: workouts,
                                 ecgs: ecgs, firstDate: date(totals["f"]), lastDate: date(totals["l"]),
                                 exportDate: date(last.export_date), sources: sources)
        }
    }

    /// Sources grouped the way the finished screen lists them: watches together, phones together,
    /// the four largest apps on their own, and the rest in one line.
    public var groupedSources: [SourceRow] {
        var out: [SourceRow] = []
        func merge(_ rows: [SourceRow], name: String, kind: String) -> SourceRow {
            SourceRow(name: name, kind: kind, recordCount: rows.reduce(0) { $0 + $1.recordCount },
                      first: rows.compactMap(\.first).min(), last: rows.compactMap(\.last).max())
        }
        let watches = sources.filter { $0.kind == "watch" }
        let phones = sources.filter { $0.kind == "phone" }
        let apps = sources.filter { $0.kind != "watch" && $0.kind != "phone" }
        if !watches.isEmpty {
            out.append(merge(watches, name: watches.count == 1 ? "Apple Watch" : "Apple Watch (\(watches.count) devices)", kind: "Device"))
        }
        if !phones.isEmpty {
            out.append(merge(phones, name: phones.count == 1 ? "iPhone" : "iPhone (\(phones.count) devices)", kind: "Device"))
        }
        for app in apps.prefix(4) {
            out.append(SourceRow(name: app.name.isEmpty ? "Unnamed source" : app.name, kind: app.kind == "unsorted" ? "Not sorted" : "App",
                                 recordCount: app.recordCount, first: app.first, last: app.last))
        }
        if apps.count > 4 {
            let rest = Array(apps.dropFirst(4))
            out.append(merge(rest, name: "\(rest.count) other apps", kind: "App"))
        }
        return out.sorted { $0.recordCount > $1.recordCount }
    }
}

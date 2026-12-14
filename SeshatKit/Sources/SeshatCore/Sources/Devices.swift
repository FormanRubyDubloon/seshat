import Foundation
import GRDB

/// What a device is. Apps are sources of their own; watches and phones are combined by type
/// (step 2 of the second brief).
public enum DeviceKind: String, Sendable, CaseIterable {
    case watch, phone, app
    /// An app for something worn day and night, such as a fitness band or a ring: told apart by what
    /// it records, not by its name (see `Devices.bandEvidence`).
    case band
    /// The export didn't say clearly enough. Shown as "Not sorted".
    case unsorted

    public var title: String {
        switch self {
        case .watch: "Watch"
        case .phone: "Phone"
        case .app: "App"
        case .band: "Fitness band"
        case .unsorted: "Not sorted"
        }
    }
}

/// One name as it appears in the export (`sourceName`), such as a watch, a phone or an app.
public struct DeviceRow: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var name: String
    public var sourceID: Int64?
    public var kind: DeviceKind
    /// Why the device was given its kind, in words, from the evidence in the export.
    public var reason: String
    public var position: Int
    public var used: Bool
    public var recordCount: Int
    public var first: Date?
    public var last: Date?
    /// First seen in the latest import or feed file, and not yet shown on the Sources tab.
    public var isNew: Bool = false
}

/// Devices and the evidence for each one's kind.
///
/// A device's name says nothing about what it is, so its kind comes from the hardware details
/// (`HKDevice`) the export carries with each record, workout and correlation:
///
/// - A record written by a watch or phone itself names Apple hardware (`Watch6,2`, `iPhone14,2`)
///   **and** its `sourceVersion` is that hardware's system version (`10.2` on a watch running 10.2).
/// - An app running on a watch or phone (Clock, Blood Oxygen, Strong) names the same hardware, but
///   its `sourceVersion` is the app's own version (`50`, `1`, `7191`), so it is an app.
/// - Apps elsewhere (WHOOP, Withings, MyFitnessPal) name no Apple hardware, or none at all.
///
/// Records without any hardware details belong to their device by name like every other record:
/// the kind is decided once per device, from the records that do carry details.
public enum Devices {
    /// Rebuilds per-measure counts, each device's counts and dates, its kind, and a source for
    /// any device without one. Run after every full import.
    public static func refresh(_ db: Database) throws {
        // Nightly values from apps' extras on their sleep records ("Recovery (WHOOP)").
        if try db.tableExists("source_reviews") { try ExtraMetrics.sync(db) }
        try db.execute(sql: """
            DELETE FROM measure_devices;
            INSERT INTO measure_devices (measure_id, device_id, record_count, first, last)
              SELECT measure_id, device_id, count(*), min(start), max(end) FROM records GROUP BY measure_id, device_id;
            """)
        try refreshCounts(db)
        try classify(db)
        try SourceOrder.ensureSources(db)
        try KeptApart.sync(db)
    }

    /// After a feed file: counts and dates, and a kind and source for any device seen for the first
    /// time. The feed carries no hardware details, so a device known only from it is Not sorted
    /// until a full import shows what it is.
    public static func refreshAfterFeed(_ db: Database) throws {
        try refreshCounts(db)
        try db.execute(sql: "UPDATE devices SET kind = ?, kind_reason = ? WHERE kind IS NULL",
                       arguments: [DeviceKind.unsorted.rawValue, "Seen only in the Health Auto Export feed, which gives no hardware details."])
        try SourceOrder.ensureSources(db)
    }

    /// Records, workouts and correlations per device, with the first and last dates among them.
    static func refreshCounts(_ db: Database) throws {
        let mine = try KeptApart.exists(db) ? "WHERE \(KeptApart.notMirrored)" : ""
        try db.execute(sql: """
            UPDATE devices SET record_count = 0, first = NULL, last = NULL;
            WITH items(device_id, n, f, l) AS (
                SELECT device_id, sum(record_count), min(first), max(last) FROM measure_devices \(mine) GROUP BY device_id
                UNION ALL SELECT device_id, count(*), min(start), max(end) FROM workouts GROUP BY device_id
                UNION ALL SELECT device_id, count(*), min(start), max(end) FROM correlations GROUP BY device_id
            ), totals AS (
                SELECT device_id, sum(n) AS n, min(f) AS f, max(l) AS l FROM items GROUP BY device_id
            )
            UPDATE devices SET record_count = totals.n, first = totals.f, last = totals.l
            FROM totals WHERE totals.device_id = devices.id;
            """)
    }

    /// The evidence for one device, counted over its records, workouts and correlations.
    public struct Evidence: Sendable, Hashable {
        /// Written by a watch's or phone's own system: Apple hardware, and the source version is its system version.
        public var watchOwn = 0, phoneOwn = 0
        /// Naming Apple watch or phone hardware at all.
        public var watchHardware = 0, phoneHardware = 0
        /// Naming any hardware, Apple's or another maker's.
        public var anyHardware = 0
        public var total = 0
        /// From a full export, rather than the feed.
        public var fromExport = 0
        /// Example of an app's own version, for the reason text.
        public var appVersion: String?
    }

    /// Gathers the evidence for every device. One pass over records, workouts and correlations.
    public static func evidence(_ db: Database) throws -> [Int64: Evidence] {
        let exportImports = Set(try Int64.fetchAll(db, sql: "SELECT id FROM imports WHERE kind = 'export'"))
        let hardware = try Row.fetchAll(db, sql: "SELECT id, hardware, model, software FROM hardware")
        var hw: [Int64: (kind: DeviceKind?, software: String?)] = [:]
        for row in hardware {
            let code = (row["hardware"] as String?) ?? ""
            let model = (row["model"] as String?) ?? ""
            let kind: DeviceKind? = code.hasPrefix("Watch") || model == "Watch" ? .watch
                : code.hasPrefix("iPhone") || model == "iPhone" ? .phone : nil
            hw[row["id"]] = (kind, row["software"])
        }
        let versions = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, version FROM source_versions")
            .map { ($0["id"] as Int64, $0["version"] as String) })

        var out: [Int64: Evidence] = [:]
        func add(device: Int64, hardware: Int64?, version: Int64?, fromExport: Bool, n: Int) {
            var e = out[device] ?? Evidence()
            e.total += n
            if fromExport { e.fromExport += n }
            if let hardware, let h = hw[hardware] {
                e.anyHardware += n
                let v = version.flatMap { versions[$0] }
                let own = v != nil && v == h.software
                switch h.kind {
                case .watch?: e.watchHardware += n; if own { e.watchOwn += n }
                case .phone?: e.phoneHardware += n; if own { e.phoneOwn += n }
                default: break
                }
                if h.kind != nil, !own, let v, e.appVersion == nil { e.appVersion = v }
            }
            out[device] = e
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT device_id, hardware_id, version_id, import_id, count(*) AS n FROM records
            GROUP BY device_id, hardware_id, version_id, import_id
            """) {
            add(device: row["device_id"], hardware: row["hardware_id"], version: row["version_id"],
                fromExport: exportImports.contains(row["import_id"]), n: row["n"])
        }
        for table in ["workouts", "correlations"] {
            for row in try Row.fetchAll(db, sql: "SELECT device_id, hardware_id, version_id, count(*) AS n FROM \(table) GROUP BY 1, 2, 3") {
                add(device: row["device_id"], hardware: row["hardware_id"], version: row["version_id"], fromExport: true, n: row["n"])
            }
        }
        return out
    }

    /// The kind the evidence points to, and why.
    public static func kind(for e: Evidence) -> (DeviceKind, String) {
        let own = e.watchOwn + e.phoneOwn
        let apple = e.watchHardware + e.phoneHardware
        func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "0%" : "\(Int((Double(a) / Double(b) * 100).rounded()))%" }
        // Written mostly by a watch's or phone's own system.
        if own > 0, own * 2 >= apple {
            let minority = min(e.watchOwn, e.phoneOwn)
            if minority * 20 > own {
                return (.unsorted, "Its records name both a watch (\(e.watchOwn)) and a phone (\(e.phoneOwn)).")
            }
            let kind: DeviceKind = e.watchOwn > e.phoneOwn ? .watch : .phone
            let what = kind == .watch ? "an Apple Watch" : "an iPhone"
            return (kind, "\(pct(own, e.total)) of its records name \(what) whose system wrote them.")
        }
        // Apple hardware, but the version is an app's.
        if apple > 0 {
            let on = e.watchHardware >= e.phoneHardware ? "an Apple Watch" : "an iPhone"
            let version = e.appVersion.map { " (\($0))" } ?? ""
            return (.app, "An app on \(on): its version\(version) isn't the device's system version.")
        }
        if e.total == 0 {
            return (.unsorted, "No records are held for it.")
        }
        if e.fromExport > 0 {
            if e.anyHardware > 0 {
                return (.app, "Its records name only another maker's hardware.")
            }
            return (.app, "None of its records name a watch or phone.")
        }
        return (.unsorted, "Seen only in the Health Auto Export feed, which gives no hardware details.")
    }

    /// Sets every device's kind from the evidence.
    static func classify(_ db: Database) throws {
        let evidence = try evidence(db)
        let worn = try bandEvidence(db)
        for id in try Int64.fetchAll(db, sql: "SELECT id FROM devices") {
            var (kind, reason) = Self.kind(for: evidence[id] ?? Evidence())
            if kind == .app, let w = worn[id], w.isBand {
                kind = .band
                reason = w.reason
            }
            try db.execute(sql: "UPDATE devices SET kind = ?, kind_reason = ? WHERE id = ?", arguments: [kind.rawValue, reason, id])
        }
        // An app's source follows its device when that is all it holds.
        try db.execute(sql: """
            UPDATE sources SET kind = d.kind
              FROM (SELECT source_id, min(kind) AS kind FROM devices GROUP BY source_id HAVING count(*) = 1) AS d
              WHERE d.source_id = sources.id AND sources.is_app = 1 AND d.kind IN ('app', 'band', 'unsorted')
            """)
    }

    /// What an app's records say about being worn: heart rate on how many days, how often on those
    /// days, and sleep on how many nights.
    public struct Worn: Sendable, Hashable {
        public var heartRateDays = 0
        public var heartRateReadings = 0
        public var sleepNights = 0
        public var perDay: Double { heartRateDays == 0 ? 0 : Double(heartRateReadings) / Double(heartRateDays) }

        /// Worn day and night: heart rate on at least two weeks of days, at least once an hour on
        /// average, and sleep on at least a week of nights. A blood pressure cuff or a scale writes a
        /// heart rate a day at most; a chest strap's app writes heart rate in workouts but no sleep.
        public var isBand: Bool { heartRateDays >= 14 && perDay >= 24 && sleepNights >= 7 }

        public var reason: String {
            "Worn day and night: heart rate on \(heartRateDays) days, about \(Int(perDay.rounded())) readings a day, and sleep on \(sleepNights) nights."
        }
    }

    static let heartRate = "HKQuantityTypeIdentifierHeartRate"
    static let sleep = "HKCategoryTypeIdentifierSleepAnalysis"

    /// Heart rate and sleep per device. Read from the records, so any band or ring counts, whatever
    /// it is called.
    public static func bandEvidence(_ db: Database) throws -> [Int64: Worn] {
        var out: [Int64: Worn] = [:]
        if let hr = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [heartRate]) {
            for row in try Row.fetchAll(db, sql: """
                SELECT device_id, count(*) AS n, count(DISTINCT start / 86400) AS days FROM records WHERE measure_id = ? GROUP BY device_id
                """, arguments: [hr]) {
                out[row["device_id"], default: Worn()].heartRateReadings = row["n"]
                out[row["device_id"], default: Worn()].heartRateDays = row["days"]
            }
        }
        if let sl = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [sleep]) {
            // A night counts on the day it ends.
            for row in try Row.fetchAll(db, sql: """
                SELECT device_id, count(DISTINCT end / 86400) AS nights FROM records WHERE measure_id = ? GROUP BY device_id
                """, arguments: [sl]) {
                out[row["device_id"], default: Worn()].sleepNights = row["nights"]
            }
        }
        return out
    }

    /// The first step's sources: each device a source of its own, with the same id. Kept as it was
    /// for the v6 migration only; `SourceOrder.ensureSources` combines devices by type.
    static func ensureSourcesOneToOne(_ db: Database) throws {
        let next = (try Int.fetchOne(db, sql: "SELECT max(position) FROM sources") ?? -1) + 1
        try db.execute(sql: """
            INSERT INTO sources (id, name, kind, position, used, is_app)
              SELECT id, trim(name), coalesce(kind, 'unsorted'), ? + row_number() OVER (ORDER BY id) - 1, 1, coalesce(kind, 'unsorted') = 'app'
              FROM devices WHERE source_id IS NULL;
            UPDATE devices SET source_id = id, position = 0 WHERE source_id IS NULL;
            """, arguments: [next])
    }

    /// Per-measure counts, device counts and kinds, as the v6 migration left them.
    static func refreshForV6(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM measure_devices;
            INSERT INTO measure_devices (measure_id, device_id, record_count, first, last)
              SELECT measure_id, device_id, count(*), min(start), max(end) FROM records GROUP BY measure_id, device_id;
            """)
        try refreshCounts(db)
        try classify(db)
        try ensureSourcesOneToOne(db)
    }

    /// Each device's source, for reading records (which point at devices) by source.
    public static func sourceOf(_ db: Database) throws -> [Int64: Int64] {
        var out: [Int64: Int64] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT id, coalesce(source_id, id) FROM devices") { out[row[0]] = row[1] }
        return out
    }

    /// Every device, by source and position inside it.
    public static func all(in database: AppDatabase) throws -> [DeviceRow] {
        try database.pool.read { db in try all(db) }
    }

    public static func all(_ db: Database) throws -> [DeviceRow] {
        func date(_ v: Int64?) -> Date? { v.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
        return try Row.fetchAll(db, sql: """
            SELECT id, name, source_id, kind, kind_reason, position, used, record_count, first, last, is_new
            FROM devices ORDER BY source_id, position, id
            """).map { row in
            DeviceRow(id: row["id"], name: row["name"], sourceID: row["source_id"],
                      kind: (row["kind"] as String?).flatMap(DeviceKind.init(rawValue:)) ?? .unsorted,
                      reason: row["kind_reason"] ?? "", position: row["position"], used: (row["used"] as Int) != 0,
                      recordCount: row["record_count"], first: date(row["first"]), last: date(row["last"]),
                      isNew: (row["is_new"] as Int?) == 1)
        }
    }
}

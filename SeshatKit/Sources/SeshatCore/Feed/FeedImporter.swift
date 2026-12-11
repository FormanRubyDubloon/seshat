import Foundation
import GRDB

public enum FeedError: LocalizedError {
    case notAFeedFile
    public var errorDescription: String? {
        switch self {
        case .notAFeedFile: "This isn't a Health Auto Export JSON file."
        }
    }
}

/// Reads Health Auto Export's JSON files (the records feed: Summarize Data off) on top of the full import.
///
/// A record the database already holds, from the import or an earlier file, is counted as "already
/// had" and left alone. Each file overlaps the one before, so for the days a file is named after, its
/// copy replaces what earlier feed files said about those days. Records from the full import are never
/// removed by the feed; a later full import takes over the feed's records instead.
public enum FeedImporter {
    /// Running totals arrive one row a second with blended source labels, so they're left to the full import.
    static let runningTotals: Set<String> = [
        "step_count", "active_energy", "basal_energy_burned", "walking_running_distance", "flights_climbed",
        "apple_stand_time", "apple_exercise_time", "time_in_daylight", "apple_stand_hour",
    ]

    /// Health Auto Export's metric names, and the Health types they hold.
    static let readings: [String: String] = {
        let q = [
            "heart_rate": "HeartRate", "resting_heart_rate": "RestingHeartRate",
            "heart_rate_variability": "HeartRateVariabilitySDNN", "walking_heart_rate_average": "WalkingHeartRateAverage",
            "respiratory_rate": "RespiratoryRate", "blood_oxygen_saturation": "OxygenSaturation", "vo2_max": "VO2Max",
            "weight_body_mass": "BodyMass", "body_mass_index": "BodyMassIndex", "body_fat_percentage": "BodyFatPercentage",
            "lean_body_mass": "LeanBodyMass", "height": "Height", "body_temperature": "BodyTemperature",
            "environmental_audio_exposure": "EnvironmentalAudioExposure", "headphone_audio_exposure": "HeadphoneAudioExposure",
            "walking_speed": "WalkingSpeed", "walking_step_length": "WalkingStepLength",
            "walking_asymmetry_percentage": "WalkingAsymmetryPercentage",
            "walking_double_support_percentage": "WalkingDoubleSupportPercentage",
            "stair_speed_up": "StairAscentSpeed", "stair_speed_down": "StairDescentSpeed",
            "six_minute_walking_test_distance": "SixMinuteWalkTestDistance", "apple_walking_steadiness": "AppleWalkingSteadiness",
            "running_speed": "RunningSpeed", "running_power": "RunningPower", "running_stride_length": "RunningStrideLength",
            "running_vertical_oscillation": "RunningVerticalOscillation", "running_ground_contact_time": "RunningGroundContactTime",
            "cardio_recovery": "HeartRateRecoveryOneMinute", "physical_effort": "PhysicalEffort",
            "dietary_caffeine": "DietaryCaffeine", "dietary_water": "DietaryWater", "dietary_energy": "DietaryEnergyConsumed",
            "protein": "DietaryProtein", "carbohydrates": "DietaryCarbohydrates", "total_fat": "DietaryFatTotal",
            "fiber": "DietaryFiber", "dietary_sugar": "DietarySugar", "sodium": "DietarySodium",
            "cycling_distance": "DistanceCycling", "swimming_distance": "DistanceSwimming",
            "swimming_stroke_count": "SwimmingStrokeCount",
        ]
        return q.mapValues { "HKQuantityTypeIdentifier" + $0 }
    }()

    static let sleepValues: [String: String] = [
        "Core": "AsleepCore", "Deep": "AsleepDeep", "REM": "AsleepREM", "Awake": "Awake",
        "In Bed": "InBed", "Asleep": "AsleepUnspecified", "Unspecified": "AsleepUnspecified",
    ].mapValues { "HKCategoryValueSleepAnalysis" + $0 }

    static let systolic = "HKQuantityTypeIdentifierBloodPressureSystolic"
    static let diastolic = "HKQuantityTypeIdentifierBloodPressureDiastolic"

    struct Incoming {
        var measure: String
        var source: String
        var start: Int64
        var end: Int64
        var number: Double = 0
        var text: String?
        var offset: Int16
        var unit: String
    }

    // MARK: Finding files

    /// JSON files in the folder that haven't been imported as they are now, oldest first. A file that
    /// failed is tried again only when asked, or once it changes.
    public static func pending(in folder: URL, database: AppDatabase, retryFailed: Bool) throws -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])
        // iCloud Drive may hold a file only as a placeholder until it's asked for.
        for u in urls where u.lastPathComponent.hasPrefix(".") && u.pathExtension == "icloud" {
            var name = u.deletingPathExtension().lastPathComponent
            name.removeFirst()
            try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(name))
        }
        let done = try database.pool.read { db in
            try ImportRecord.fetchAll(db, sql: "SELECT * FROM imports WHERE kind = 'feed' AND status != 'running' ORDER BY id")
        }
        var last: [String: ImportRecord] = [:]
        for r in done { last[r.file_path] = r }
        var out: [(URL, Date)] = []
        for u in urls where u.pathExtension.lowercased() == "json" && !u.lastPathComponent.hasPrefix(".") {
            let v = try? u.resourceValues(forKeys: Set(keys))
            let size = Int64(v?.fileSize ?? 0), modified = v?.contentModificationDate ?? .distantPast
            if let r = last[u.path], r.file_size == size, abs((r.file_modified ?? 0) - modified.timeIntervalSince1970) < 1 {
                if !(retryFailed && r.status == "failed") { continue }
            }
            out.append((u, modified))
        }
        return out.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// The date the full import's data runs to: the feed joins on from there.
    public static func joinedAt(in database: AppDatabase) throws -> Date? {
        try database.pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT export_date FROM imports WHERE kind = 'export' AND status = 'finished' ORDER BY id DESC LIMIT 1")
        }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }

    public static func recent(in database: AppDatabase, limit: Int = 20) throws -> [ImportRecord] {
        try database.pool.read { db in
            try ImportRecord.fetchAll(db, sql: "SELECT * FROM imports WHERE kind = 'feed' ORDER BY id DESC LIMIT ?", arguments: [limit])
        }
    }

    // MARK: Importing one file

    @discardableResult
    public static func importFile(_ url: URL, into database: AppDatabase) throws -> ImportRecord {
        let started = Date()
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        let modified = values?.contentModificationDate?.timeIntervalSince1970
        let importID: Int64 = try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO imports (kind, file_path, file_size, file_modified, started_at, status) VALUES ('feed', ?, ?, ?, ?, 'running')
                """, arguments: [url.path, size, modified, started.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
        do {
            let (incoming, skipped, read) = try read(url)
            let days = namedDays(url.lastPathComponent)
            try database.pool.write { db in
                let counts = try write(incoming, replacing: days, importID: importID, db)
                var notes = skipped
                if counts.unitless > 0 {
                    notes.append(SkippedItem(what: "Readings in a unit the app can't convert to the one it keeps.", count: counts.unitless))
                }
                if counts.removed > 0 {
                    notes.append(SkippedItem(what: "Records an earlier feed file had for these days and this one doesn't, removed.", count: counts.removed))
                }
                let finished = Date()
                try db.execute(sql: """
                    UPDATE imports SET status = 'finished', finished_at = ?, seconds = ?, records_read = ?, records_added = ?,
                      records_held = ?, skipped = ? WHERE id = ?
                    """, arguments: [finished.timeIntervalSince1970, finished.timeIntervalSince(started), read,
                                     counts.added, counts.held, String(decoding: try JSONEncoder().encode(notes), as: UTF8.self), importID])
            }
        } catch {
            try? database.pool.write { db in
                try db.execute(sql: "UPDATE imports SET status = 'failed', finished_at = ?, error = ? WHERE id = ?",
                               arguments: [Date().timeIntervalSince1970, error.localizedDescription, importID])
            }
        }
        return try database.pool.read { db in try ImportRecord.fetchOne(db, key: importID)! }
    }

    /// The days a file is named after: "HealthAutoExport-2026-12-10.json", or a range of two dates.
    static func namedDays(_ name: String) -> ClosedRange<Int64>? {
        let pattern = try! NSRegularExpression(pattern: #"(\d{4})-(\d{2})-(\d{2})"#)
        let ns = name as NSString
        let found = pattern.matches(in: name, range: NSRange(location: 0, length: ns.length)).compactMap { m -> Int64? in
            var c = DateComponents()
            c.year = Int(ns.substring(with: m.range(at: 1)))
            c.month = Int(ns.substring(with: m.range(at: 2)))
            c.day = Int(ns.substring(with: m.range(at: 3)))
            return Calendar.current.date(from: c).map { Int64($0.timeIntervalSince1970) }
        }
        guard let first = found.min(), let last = found.max() else { return nil }
        let end = Calendar.current.date(byAdding: .day, value: 1, to: Date(timeIntervalSince1970: TimeInterval(last)))!
        return first...(Int64(end.timeIntervalSince1970) - 1)
    }

    static func read(_ url: URL) throws -> ([Incoming], [SkippedItem], Int) {
        let data = try Data(contentsOf: url)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = root["data"] as? [String: Any] else { throw FeedError.notAFeedFile }
        var out: [Incoming] = []
        var totals = 0, unknown: [String: Int] = [:], unreadable = 0, read = 0, blended = 0
        for metric in body["metrics"] as? [[String: Any]] ?? [] {
            let name = metric["name"] as? String ?? ""
            let unit = metric["units"] as? String ?? ""
            let entries = metric["data"] as? [[String: Any]] ?? []
            read += entries.count
            if runningTotals.contains(name) { totals += entries.count; continue }
            for e in entries {
                let source = (e["source"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Health Auto Export"
                // "Watch| Phone": a reading blended from two sources, which no source recorded as such.
                if source.contains("|") { blended += 1; continue }
                func date(_ keys: String...) -> (seconds: Int64, offset: Int16)? {
                    for k in keys { if let s = e[k] as? String, let d = ExportDate.parse(s) { return d } }
                    return nil
                }
                func number(_ keys: String...) -> Double? {
                    for k in keys { if let n = e[k] as? NSNumber { return n.doubleValue } }
                    return nil
                }
                if name == "sleep_analysis" {
                    guard let s = date("startDate", "start"), let f = date("endDate", "end"),
                          let v = (e["value"] as? String).flatMap({ sleepValues[$0] }) else { unreadable += 1; continue }
                    out.append(Incoming(measure: "HKCategoryTypeIdentifierSleepAnalysis", source: source, start: s.seconds,
                                        end: f.seconds, text: v, offset: s.offset, unit: ""))
                } else if name == "mindful_minutes" {
                    guard let s = date("start", "date"), let f = date("end") else { unreadable += 1; continue }
                    out.append(Incoming(measure: "HKCategoryTypeIdentifierMindfulSession", source: source, start: s.seconds,
                                        end: f.seconds, text: "HKCategoryValueNotApplicable", offset: s.offset, unit: ""))
                } else if name == "blood_pressure" {
                    guard let d = date("date", "start"), let sys = number("systolic"), let dia = number("diastolic") else { unreadable += 1; continue }
                    out.append(Incoming(measure: systolic, source: source, start: d.seconds, end: d.seconds, number: sys, offset: d.offset, unit: unit))
                    out.append(Incoming(measure: diastolic, source: source, start: d.seconds, end: d.seconds, number: dia, offset: d.offset, unit: unit))
                } else if let identifier = readings[name] {
                    guard let d = date("date", "start"), let v = number("qty", "Avg") else { unreadable += 1; continue }
                    let end = date("end")?.seconds ?? d.seconds
                    out.append(Incoming(measure: identifier, source: source, start: d.seconds, end: max(end, d.seconds),
                                        number: v, offset: d.offset, unit: unit))
                } else {
                    unknown[name, default: 0] += entries.count
                    break
                }
            }
        }
        var skipped: [SkippedItem] = []
        if totals > 0 {
            skipped.append(SkippedItem(what: "Running totals (steps, energy, distance and the like) and stand hours, left to the full import.", count: totals))
        }
        if blended > 0 { skipped.append(SkippedItem(what: "Readings credited to two sources at once.", count: blended)) }
        for (name, n) in unknown.sorted(by: { $0.key < $1.key }) {
            skipped.append(SkippedItem(what: "\(name) entries, which the feed doesn't read yet.", count: n))
        }
        if unreadable > 0 { skipped.append(SkippedItem(what: "Entries missing a date or value.", count: unreadable)) }
        let workouts = (body["workouts"] as? [Any])?.count ?? 0
        if workouts > 0 { skipped.append(SkippedItem(what: "Workouts, which the records feed leaves out.", count: workouts)) }
        return (out, skipped, read)
    }

    struct Counts { var added = 0, held = 0, removed = 0, unitless = 0 }

    static func write(_ incoming: [Incoming], replacing days: ClosedRange<Int64>?, importID: Int64, _ db: Database) throws -> Counts {
        var counts = Counts()
        var touched = Set<Int64>()
        let insert = try db.makeStatement(sql: """
            INSERT OR IGNORE INTO records (measure_id, device_id, start, end, value, unit_id, tz_offset, import_id)
            VALUES (?,?,?,?,?,?,?,?)
            """)
        var sources: [String: Int64] = [:]
        for (identifier, group) in Dictionary(grouping: incoming, by: \.measure) {
            let (measureID, unit) = try measure(identifier, unit: group.first?.unit, db)
            let unitID = try unit.map { try lookup("units", "unit", $0, db) }

            // What the database holds over the same stretch, by source and start time.
            var low = group.map(\.start).min()!, high = group.map(\.start).max()!
            if let days { low = min(low, days.lowerBound); high = max(high, days.upperBound) }
            var held: [String: [(id: Int64, value: DatabaseValue, feed: Bool)]] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT r.id, r.device_id, r.start, r.value, i.kind = 'feed' AS feed
                FROM records r JOIN imports i ON i.id = r.import_id
                WHERE r.measure_id = ? AND r.start BETWEEN ? AND ?
                """, arguments: [measureID, low, high]) {
                let key = "\(row["device_id"] as Int64)/\(row["start"] as Int64)"
                held[key, default: []].append((row["id"], row["value"], row["feed"]))
            }

            var matched = Set<Int64>()
            for r in group {
                if sources[r.source] == nil { sources[r.source] = try lookup("devices", "name", r.source, db) }
                let source = sources[r.source]!
                var value: DatabaseValue
                if let text = r.text {
                    value = text.databaseValue
                } else if let v = convert(r.number, from: r.unit, to: unit) {
                    value = v.databaseValue
                } else {
                    counts.unitless += 1
                    continue
                }
                if let hit = held["\(source)/\(r.start)"]?.first(where: { same($0.value, value) }) {
                    matched.insert(hit.id)
                    counts.held += 1
                    continue
                }
                // The feed writes times in UTC; keep the offset the clock here had, as the import does.
                let offset = TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(r.start))) / 60
                try insert.execute(arguments: [measureID, source, r.start, r.end, value, unitID, offset, importID])
                if db.changesCount > 0 {
                    counts.added += 1
                    touched.insert(measureID)
                } else {
                    counts.held += 1
                }
            }

            // The newer copy of a day replaces the older: earlier feed records for the named days that
            // this file no longer has are removed.
            if let days {
                let stale = held.values.joined().filter { $0.feed && !matched.contains($0.id) }.map(\.id)
                var removed = 0
                for id in stale {
                    try db.execute(sql: "DELETE FROM records WHERE id = ? AND import_id != ? AND start BETWEEN ? AND ?",
                                   arguments: [id, importID, days.lowerBound, days.upperBound])
                    removed += db.changesCount
                }
                if removed > 0 { touched.insert(measureID) }
                counts.removed += removed
            }
        }
        try refresh(touched, db)
        return counts
    }

    /// Brings the per-measure counts, the merges and the summaries up to date for the measures that changed.
    static func refresh(_ measures: Set<Int64>, _ db: Database) throws {
        for id in measures {
            try db.execute(sql: """
                DELETE FROM measure_devices WHERE measure_id = ?;
                INSERT INTO measure_devices (measure_id, device_id, record_count, first, last)
                  SELECT measure_id, device_id, count(*), min(start), max(end) FROM records WHERE measure_id = ? GROUP BY device_id;
                """, arguments: [id, id])
        }
        // Device counts and dates, and a kind and source for any device first seen in this file.
        if !measures.isEmpty { try Devices.refreshAfterFeed(db) }
        for id in measures {
            let identifier = try String.fetchOne(db, sql: "SELECT identifier FROM measures WHERE id = ?", arguments: [id])
            if let merged = identifier.flatMap(MergedMeasure.init(rawValue:)) { try Merger.merge(merged, db) }
            try Summaries.build(measureID: id, db)
        }
    }

    /// A full import takes over the feed's records up to its export date: copies it also holds are
    /// dropped, and the rest are counted as its own, so the next feed file can't remove them.
    static func handOver(toExport importID: Int64, _ db: Database) throws {
        guard let until = try Int64.fetchOne(db, sql: "SELECT export_date FROM imports WHERE id = ?", arguments: [importID]) else { return }
        try db.execute(sql: """
            DELETE FROM records AS r
            WHERE r.import_id IN (SELECT id FROM imports WHERE kind = 'feed') AND r.start < ?
              AND EXISTS (SELECT 1 FROM records o WHERE o.measure_id = r.measure_id AND o.start = r.start
                          AND o.device_id = r.device_id AND o.import_id = ?);
            UPDATE records SET import_id = ?
            WHERE import_id IN (SELECT id FROM imports WHERE kind = 'feed') AND start < ?;
            """, arguments: [until, importID, importID, until])
    }

    // MARK: Helpers

    static func lookup(_ table: String, _ column: String, _ value: String, _ db: Database) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM \(table) WHERE \(column) = ?", arguments: [value]) { return id }
        try db.execute(sql: "INSERT INTO \(table) (\(column)) VALUES (?)", arguments: [value])
        return db.lastInsertedRowID
    }

    /// The measure's row, made if the import never had it, and the unit its values are kept in.
    static func measure(_ identifier: String, unit: String?, _ db: Database) throws -> (Int64, String?) {
        if let row = try Row.fetchOne(db, sql: "SELECT id, unit FROM measures WHERE identifier = ?", arguments: [identifier]) {
            return (row["id"], row["unit"])
        }
        let info = MeasureCatalog.info(for: identifier)
        let kept = info.kind == .category ? nil : unit.flatMap { $0.isEmpty ? nil : $0 }
        try db.execute(sql: "INSERT INTO measures (identifier, name, unit, group_name, kind) VALUES (?,?,?,?,?)",
                       arguments: [identifier, info.name, kept, info.group, info.kind.rawValue])
        return (db.lastInsertedRowID, kept)
    }

    /// Equal values, allowing for rounding in the feed.
    static func same(_ a: DatabaseValue, _ b: DatabaseValue) -> Bool {
        if let x = Double.fromDatabaseValue(a), let y = Double.fromDatabaseValue(b) {
            return abs(x - y) <= max(abs(x), abs(y)) * 1e-4 + 1e-9
        }
        return a == b
    }

    static func norm(_ u: String) -> String {
        u.lowercased().filter { !" ()·*_".contains($0) }
    }

    /// Converts a value from the feed's unit to the one the import keeps; nil when the units can't be matched.
    static func convert(_ v: Double, from: String, to: String?) -> Double? {
        guard let to else { return v }
        let f = norm(from), t = norm(to)
        // Health Auto Export writes percentages out of 100; Apple's export keeps them as fractions.
        if t == "%" { return f == "%" ? v / 100 : v }
        if f == t || f.isEmpty { return v }
        let same: [Set<String>] = [["count/min", "bpm", "beats/min"], ["ml/minkg", "ml/kgmin", "ml/kg/min", "ml/min/kg"],
                                   ["dbaspl", "db", "dbspl"], ["kcal/hrkg", "kcal/kg/hr", "kcal/hr/kg"], ["count", "steps"]]
        if same.contains(where: { $0.contains(f) && $0.contains(t) }) { return v }
        switch (f, t) {
        case ("lb", "kg"), ("lbs", "kg"): return v * 0.45359237
        case ("kg", "lb"): return v / 0.45359237
        case ("mi", "km"): return v * 1.609344
        case ("km", "mi"): return v / 1.609344
        case ("m", "km"): return v / 1000
        case ("km", "m"): return v * 1000
        case ("mi", "m"): return v * 1609.344
        case ("yd", "m"): return v * 0.9144
        case ("in", "cm"): return v * 2.54
        case ("ft", "cm"): return v * 30.48
        case ("m", "cm"): return v * 100
        case ("cm", "m"): return v / 100
        case ("mm", "cm"): return v / 10
        case ("degf", "degc"), ("ºf", "degc"), ("°f", "degc"): return (v - 32) * 5 / 9
        case ("degc", "degf"): return v * 9 / 5 + 32
        case ("mi/hr", "km/hr"), ("mph", "km/hr"): return v * 1.609344
        case ("m/s", "km/hr"): return v * 3.6
        case ("ft/s", "m/s"): return v * 0.3048
        case ("kj", "kcal"): return v / 4.184
        case ("floz", "ml"), ("flozus", "ml"): return v * 29.5735295625
        case ("l", "ml"): return v * 1000
        case ("s", "ms"): return v * 1000
        default: return nil
        }
    }
}

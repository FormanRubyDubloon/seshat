import Foundation
import GRDB
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Writes parsed batches into the database. Runs on one thread, inside one GRDB write access.
///
/// The hot path, inserting records, binds straight through SQLite's C API on a statement GRDB
/// prepared. Everything else goes through GRDB as usual.
final class RecordWriter {
    let db: Database
    let importID: Int64
    let progress: ImportProgress

    // Parse-side string table, and per-role maps from string index to row id (-1 = not yet looked up).
    private var strings: [String] = []
    private var measureIDs: [Int64] = []
    private var deviceIDs: [Int64] = []
    private var versionIDs: [Int64] = []
    private var hardwareIDs: [Int64] = []
    private var unitIDs: [Int64] = []

    private var measuresSeen = Set<Int64>()
    private var sourcesSeen = Set<Int64>()

    private(set) var recordsAdded = 0
    private(set) var recordsHeld = 0
    private(set) var workoutsAdded = 0
    private(set) var routesAdded = 0
    private(set) var ecgsAdded = 0
    private(set) var checkpoint = 0
    private(set) var exportDate: Int64?

    private let insertRecord: Statement

    init(db: Database, importID: Int64, progress: ImportProgress, resumeFrom row: Row?) throws {
        self.db = db
        self.importID = importID
        self.progress = progress
        insertRecord = try db.makeStatement(sql: """
            INSERT OR IGNORE INTO records
              (measure_id, device_id, start, end, value, unit_id, version_id, hardware_id, created, tz_offset, metadata, import_id)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            """)
        if let row {
            recordsAdded = row["records_added"]
            recordsHeld = row["records_held"]
            workoutsAdded = row["workouts_added"]
            routesAdded = row["routes_added"]
            ecgsAdded = row["ecgs_added"]
            checkpoint = row["checkpoint"]
        }
    }

    /// Writes one batch in its own transaction, together with the progress checkpoint, so an
    /// interrupted import can carry on from the last batch.
    func write(_ batch: ParseBatch) throws {
        try db.inTransaction {
            appendStrings(batch.newStrings)
            try writeRecords(batch.records)
            for element in batch.elements { try writeElement(element) }
            for route in batch.routes { try writeRoute(route) }
            for ecg in batch.ecgs { try writeECG(ecg) }
            if batch.lastOrdinal > checkpoint { checkpoint = batch.lastOrdinal }
            try saveCounts()
            return .commit
        }
        let measures = measuresSeen.count, sources = sourcesSeen.count
        let added = recordsAdded, held = recordsHeld
        progress.update {
            $0.measuresFound = measures
            $0.sourcesFound = sources
            $0.recordsAdded = added
            $0.recordsHeld = held
        }
    }

    func saveCounts() throws {
        try db.execute(sql: """
            UPDATE imports SET checkpoint = ?, records_added = ?, records_held = ?, workouts_added = ?,
              routes_added = ?, ecgs_added = ?, export_date = COALESCE(?, export_date)
            WHERE id = ?
            """, arguments: [checkpoint, recordsAdded, recordsHeld, workoutsAdded, routesAdded, ecgsAdded, exportDate, importID])
    }

    private func appendStrings(_ new: [String]) {
        guard !new.isEmpty else { return }
        strings.append(contentsOf: new)
        let extra = repeatElement(Int64(-1), count: new.count)
        measureIDs.append(contentsOf: extra)
        deviceIDs.append(contentsOf: extra)
        versionIDs.append(contentsOf: extra)
        hardwareIDs.append(contentsOf: extra)
        unitIDs.append(contentsOf: extra)
    }

    // MARK: Lookups

    private func lookup(_ table: String, _ column: String, _ value: String, insert extra: [String: (any DatabaseValueConvertible)?] = [:]) throws -> Int64 {
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM \(table) WHERE \(column) = ?", arguments: [value]) {
            return id
        }
        var columns = [column]
        var values: [(any DatabaseValueConvertible)?] = [value]
        for (k, v) in extra { columns.append(k); values.append(v) }
        try db.execute(
            sql: "INSERT INTO \(table) (\(columns.joined(separator: ","))) VALUES (\(columns.map { _ in "?" }.joined(separator: ",")))",
            arguments: StatementArguments(values))
        return db.lastInsertedRowID
    }

    private func measureID(_ index: Int32, unit: Int32) throws -> Int64 {
        let i = Int(index)
        if measureIDs[i] >= 0 { return measureIDs[i] }
        let identifier = strings[i]
        let info = MeasureCatalog.info(for: identifier)
        let id = try lookup("measures", "identifier", identifier, insert: [
            "name": info.name, "group_name": info.group, "kind": info.kind.rawValue,
            "unit": unit >= 0 ? strings[Int(unit)] : nil,
        ])
        if unit >= 0 {
            try db.execute(sql: "UPDATE measures SET unit = ? WHERE id = ? AND unit IS NULL", arguments: [strings[Int(unit)], id])
        }
        measureIDs[i] = id
        measuresSeen.insert(id)
        return id
    }

    private func measureID(identifier: String) throws -> Int64 {
        let info = MeasureCatalog.info(for: identifier)
        let id = try lookup("measures", "identifier", identifier, insert: ["name": info.name, "group_name": info.group, "kind": info.kind.rawValue])
        return id
    }

    private func deviceID(_ index: Int32) throws -> Int64 {
        let i = Int(index)
        if deviceIDs[i] >= 0 { return deviceIDs[i] }
        let id = try deviceID(name: strings[i])
        deviceIDs[i] = id
        return id
    }

    private func deviceID(name: String) throws -> Int64 {
        let id = try lookup("devices", "name", name)
        sourcesSeen.insert(id)
        return id
    }

    private func versionID(_ index: Int32) throws -> Int64? {
        guard index >= 0 else { return nil }
        let i = Int(index)
        if versionIDs[i] >= 0 { return versionIDs[i] }
        let id = try lookup("source_versions", "version", strings[i])
        versionIDs[i] = id
        return id
    }

    private func versionID(_ s: String?) throws -> Int64? {
        guard let s else { return nil }
        return try lookup("source_versions", "version", s)
    }

    private func unitID(_ index: Int32) throws -> Int64? {
        guard index >= 0 else { return nil }
        let i = Int(index)
        if unitIDs[i] >= 0 { return unitIDs[i] }
        let id = try lookup("units", "unit", strings[i])
        unitIDs[i] = id
        return id
    }

    private func hardwareID(_ index: Int32) throws -> Int64? {
        guard index >= 0 else { return nil }
        let i = Int(index)
        if hardwareIDs[i] >= 0 { return hardwareIDs[i] }
        guard let id = try hardwareID(description: strings[i]) else { return nil }
        hardwareIDs[i] = id
        return id
    }

    private func hardwareID(description raw: String?) throws -> Int64? {
        guard let raw else { return nil }
        let description = Self.cleanDevice(raw)
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM hardware WHERE description = ?", arguments: [description]) {
            return id
        }
        let f = Self.deviceFields(description)
        try db.execute(sql: """
            INSERT INTO hardware (description, name, manufacturer, model, hardware, software) VALUES (?,?,?,?,?,?)
            """, arguments: [description, f["name"], f["manufacturer"], f["model"], f["hardware"], f["software"]])
        return db.lastInsertedRowID
    }

    /// Removes the "<<HKDevice: 0x…>, " wrapper, as the record reader does.
    static func cleanDevice(_ s: String) -> String {
        guard s.hasPrefix("<<"), let close = s.firstIndex(of: ">") else { return s }
        var rest = s[s.index(after: close)...].drop { $0 == "," || $0 == " " }
        if rest.hasSuffix(">") { rest = rest.dropLast() }
        return String(rest)
    }

    /// "name:Scale, manufacturer:Maker, model:Scale 2" -> fields.
    static func deviceFields(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in s.components(separatedBy: ", ") {
            guard let colon = part.firstIndex(of: ":") else { continue }
            out[String(part[..<colon])] = String(part[part.index(after: colon)...])
        }
        return out
    }

    // MARK: Records

    private func writeRecords(_ records: [ParsedRecord]) throws {
        guard !records.isEmpty else { return }
        let stmt = insertRecord.sqliteStatement
        var added = 0, held = 0
        var lastStart: Int64 = 0
        for r in records {
            let measure = try measureID(r.measure, unit: r.unit)
            let device = try deviceID(r.source)
            let unit = try unitID(r.unit)
            let version = try versionID(r.version)
            let hardware = try hardwareID(r.device)

            sqlite3_bind_int64(stmt, 1, measure)
            sqlite3_bind_int64(stmt, 2, device)
            sqlite3_bind_int64(stmt, 3, r.start)
            sqlite3_bind_int64(stmt, 4, r.end)
            if r.text < 0 {
                sqlite3_bind_double(stmt, 5, r.number)
            } else {
                strings[Int(r.text)].withCString { sqlite3_bind_text(stmt, 5, $0, -1, SQLITE_TRANSIENT) }
            }
            bind(stmt, 6, unit)
            bind(stmt, 7, version)
            bind(stmt, 8, hardware)
            if r.created == .min { sqlite3_bind_null(stmt, 9) } else { sqlite3_bind_int64(stmt, 9, r.created) }
            sqlite3_bind_int(stmt, 10, Int32(r.tzOffset))
            if let m = r.metadata {
                m.withCString { sqlite3_bind_text(stmt, 11, $0, -1, SQLITE_TRANSIENT) }
            } else {
                sqlite3_bind_null(stmt, 11)
            }
            sqlite3_bind_int64(stmt, 12, importID)

            let rc = sqlite3_step(stmt)
            sqlite3_reset(stmt)
            guard rc == SQLITE_DONE else {
                throw DatabaseError(resultCode: ResultCode(rawValue: rc), message: String(cString: sqlite3_errmsg(db.sqliteConnection)))
            }
            if sqlite3_changes(db.sqliteConnection) > 0 { added += 1 } else { held += 1 }
            lastStart = r.start
        }
        recordsAdded += added
        recordsHeld += held
        let year = Calendar(identifier: .gregorian).component(.year, from: Date(timeIntervalSince1970: TimeInterval(lastStart)))
        progress.update { $0.currentYear = year }
    }

    @inline(__always)
    private func bind(_ stmt: OpaquePointer, _ i: Int32, _ v: Int64?) {
        if let v { sqlite3_bind_int64(stmt, i, v) } else { sqlite3_bind_null(stmt, i) }
    }

    // MARK: Kept elements

    private func writeElement(_ e: XMLElementNode) throws {
        switch e.name {
        case "Workout": try writeWorkout(e)
        case "Correlation": try writeCorrelation(e)
        case "ActivitySummary":
            guard let date = e["dateComponents"] else { return }
            try db.execute(sql: "INSERT OR IGNORE INTO activity_summaries (date, detail, import_id) VALUES (?,?,?)",
                           arguments: [date, e.jsonString(), importID])
        case "ExportDate":
            exportDate = e["value"].flatMap(ExportDate.parse)?.seconds
        default:
            break
        }
    }

    private func writeWorkout(_ e: XMLElementNode) throws {
        guard let type = e["workoutActivityType"], let sourceName = e["sourceName"],
              let start = e["startDate"].flatMap(ExportDate.parse), let end = e["endDate"].flatMap(ExportDate.parse)
        else { return }
        let device = try deviceID(name: sourceName)
        var duration: Double?
        if let d = e["duration"].flatMap(Double.init) {
            switch e["durationUnit"] ?? "min" {
            case "s", "sec": duration = d
            case "hr", "h": duration = d * 3600
            default: duration = d * 60
            }
        }
        var energy: Double?
        var distance: Double?
        func statistics(_ node: XMLElementNode) {
            for child in node.children {
                if child.name == "WorkoutStatistics", let t = child["type"], let sum = child["sum"].flatMap(Double.init) {
                    let unit = child["unit"] ?? ""
                    if t.hasSuffix("ActiveEnergyBurned") {
                        energy = (energy ?? 0) + (unit == "kJ" ? sum / 4.184 : sum)
                    } else if t.contains("Distance") {
                        distance = (distance ?? 0) + Self.kilometres(sum, unit)
                    }
                }
            }
        }
        statistics(e)
        if energy == nil, let v = e["totalEnergyBurned"].flatMap(Double.init) {
            energy = e["totalEnergyBurnedUnit"] == "kJ" ? v / 4.184 : v
        }
        if distance == nil, let v = e["totalDistance"].flatMap(Double.init) {
            distance = Self.kilometres(v, e["totalDistanceUnit"] ?? "km")
        }
        let routeFile = e.children.first { $0.name == "WorkoutRoute" }?
            .children.first { $0.name == "FileReference" }?["path"]
            .map { ExportSource.fileName($0) }
        try db.execute(sql: """
            INSERT OR IGNORE INTO workouts (activity_type, device_id, start, end, version_id, hardware_id, created, tz_offset,
              duration, energy_kcal, distance_km, route_file, detail, import_id)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, arguments: [type, device, start.seconds, end.seconds, try versionID(e["sourceVersion"]),
                             try hardwareID(description: e["device"]), e["creationDate"].flatMap(ExportDate.parse)?.seconds,
                             start.offset, duration, energy, distance, routeFile, e.jsonString(), importID])
        if db.changesCount > 0 { workoutsAdded += 1 }
        progress.update { $0.workoutsRead += 1 }
    }

    static func kilometres(_ v: Double, _ unit: String) -> Double {
        switch unit {
        case "mi": v * 1.609344
        case "m": v / 1000
        case "yd": v * 0.0009144
        case "ft": v * 0.0003048
        default: v
        }
    }

    private func writeCorrelation(_ e: XMLElementNode) throws {
        guard let type = e["type"], let sourceName = e["sourceName"],
              let start = e["startDate"].flatMap(ExportDate.parse), let end = e["endDate"].flatMap(ExportDate.parse)
        else { return }
        try db.execute(sql: """
            INSERT OR IGNORE INTO correlations (measure_id, device_id, start, end, version_id, hardware_id, created, tz_offset, detail, import_id)
            VALUES (?,?,?,?,?,?,?,?,?,?)
            """, arguments: [try measureID(identifier: type), try deviceID(name: sourceName), start.seconds, end.seconds,
                             try versionID(e["sourceVersion"]), try hardwareID(description: e["device"]),
                             e["creationDate"].flatMap(ExportDate.parse)?.seconds, start.offset, e.jsonString(), importID])
    }

    // MARK: Routes and ECGs

    private func writeRoute(_ route: ParsedRoute) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO routes (file, start, end, point_count, import_id) VALUES (?,?,?,?,?)",
                       arguments: [route.file, route.points.first.map { Int64($0.time) }, route.points.last.map { Int64($0.time) },
                                   route.points.count, importID])
        guard db.changesCount > 0 else { return }
        let routeID = db.lastInsertedRowID
        let stmt = try db.cachedStatement(sql: """
            INSERT INTO route_points (route_id, time, lat, lon, ele, speed, course, h_acc, v_acc) VALUES (?,?,?,?,?,?,?,?,?)
            """)
        let s = stmt.sqliteStatement
        func bindD(_ i: Int32, _ v: Double?) {
            if let v { sqlite3_bind_double(s, i, v) } else { sqlite3_bind_null(s, i) }
        }
        for p in route.points {
            sqlite3_bind_int64(s, 1, routeID)
            sqlite3_bind_double(s, 2, p.time)
            sqlite3_bind_double(s, 3, p.lat)
            sqlite3_bind_double(s, 4, p.lon)
            bindD(5, p.ele); bindD(6, p.speed); bindD(7, p.course); bindD(8, p.hAcc); bindD(9, p.vAcc)
            let rc = sqlite3_step(s)
            sqlite3_reset(s)
            guard rc == SQLITE_DONE else {
                throw DatabaseError(resultCode: ResultCode(rawValue: rc), message: String(cString: sqlite3_errmsg(db.sqliteConnection)))
            }
        }
        routesAdded += 1
    }

    private func writeECG(_ ecg: ParsedECG) throws {
        let samples = ecg.samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let h = ecg.header
        try db.execute(sql: """
            INSERT OR IGNORE INTO ecgs (recorded_at, classification, symptoms, software_version, device, sample_rate, lead, unit,
              sample_count, samples, file, import_id)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            """, arguments: [ecg.recordedAt, h["Classification"], h["Symptoms"].flatMap { $0.isEmpty ? nil : $0 },
                             h["Software Version"], h["Device"],
                             h["Sample Rate"].flatMap { Double($0.split(separator: " ").first ?? "") },
                             h["Lead"], h["Unit"], ecg.samples.count, samples, ecg.file, importID])
        if db.changesCount > 0 { ecgsAdded += 1 }
    }
}

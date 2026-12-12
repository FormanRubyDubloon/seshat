import Foundation
import GRDB
import Testing
@testable import SeshatCore

func makeExport(records: [String], extra: String = "", exportDate: String = "2026-12-10 15:19:07 +0000") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-test-\(UUID().uuidString)/apple_health_export")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let xml = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE HealthData [
    <!ELEMENT HealthData (ExportDate,Me,(Record|Correlation|Workout|ActivitySummary)*)>
    ]>
    <HealthData locale="en_GB">
     <ExportDate value="\(exportDate)"/>
     <Me HKCharacteristicTypeIdentifierDateOfBirth="1980-01-01"/>
    \(records.joined(separator: "\n"))
    \(extra)
    </HealthData>
    """
    try xml.write(to: dir.appendingPathComponent("export.xml"), atomically: true, encoding: .utf8)
    return dir.deletingLastPathComponent()
}

let watchHardware = "name:Apple Watch, manufacturer:Apple Inc., model:Watch, hardware:Watch6,2, software:10.0"

func record(_ type: String = "HKQuantityTypeIdentifierStepCount", source: String = "Watch", version: String = "10.0",
                    hardware: String? = watchHardware, start: String, value: String, meta: String = "") -> String {
    let device = hardware.map { #" device="&lt;&lt;HKDevice: 0x\#(Int.random(in: 1000...9999))&gt;, \#($0)&gt;""# } ?? ""
    let open = #" <Record type="\#(type)" sourceName="\#(source)" sourceVersion="\#(version)"\#(device) unit="count" creationDate="\#(start)" startDate="\#(start)" endDate="\#(start)" value="\#(value)""#
    return meta.isEmpty ? open + "/>" : open + ">\n" + meta + "\n </Record>"
}

private func tempDatabase() throws -> AppDatabase {
    try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-test-\(UUID().uuidString).sqlite"))
}

@Test func datesAreReadAsUTC() {
    #expect(ExportDate.parse("2026-10-30 11:00:00 +0000")?.seconds == 1_793_358_000)
    #expect(ExportDate.parse("2026-10-30 12:00:00 +0100")?.seconds == 1_793_358_000)
    #expect(ExportDate.parse("2026-10-30 12:00:00 +0100")?.offset == 60)
    #expect(ExportDate.parse("2026-10-30 06:00:00 -0500")?.seconds == 1_793_358_000)
    #expect(ExportDate.parse("2023-05-12T05:12:55Z")?.seconds == 1_683_868_375)
    #expect(ExportDate.parse("not a date") == nil)
}

@Test func importStoresRecordsAndReimportAddsNothing() throws {
    let url = try makeExport(records: [
        record(start: "2026-01-01 10:00:00 +0000", value: "100"),
        record(start: "2026-01-01 10:00:00 +0000", value: "100"),   // exact repeat: stored once
        record(start: "2026-01-01 10:00:00 +0000", value: "120"),   // same time, different value: kept
        record("HKCategoryTypeIdentifierSleepAnalysis", start: "2026-01-01 23:00:00 +0000", value: "HKCategoryValueSleepAnalysisAsleepCore"),
        record("HKQuantityTypeIdentifierHeartRate", start: "2026-01-01 10:05:00 +0000", value: "61",
               meta: #"  <MetadataEntry key="HKMetadataKeyHeartRateMotionContext" value="1"/>"#),
    ])
    let db = try tempDatabase()
    let first = try HealthImporter(database: db).run(url: url)
    #expect(first.records_read == 5)
    #expect(first.records_added == 4)
    #expect(first.records_held == 1)

    let second = try HealthImporter(database: db).run(url: url)
    #expect(second.records_added == 0)
    #expect(second.records_held == 5)

    try db.pool.read { (db: Database) throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM records") == 4)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM hardware") == 1) // memory address dropped
        #expect(try String.fetchOne(db, sql: "SELECT metadata FROM records WHERE metadata IS NOT NULL") == #"{"HKMetadataKeyHeartRateMotionContext":"1"}"#)
        #expect(try String.fetchOne(db, sql: "SELECT value FROM records WHERE typeof(value) = 'text'") == "HKCategoryValueSleepAnalysisAsleepCore")
        #expect(try String.fetchOne(db, sql: "SELECT kind FROM devices") == "watch")
        #expect(try String.fetchOne(db, sql: "SELECT kind FROM sources") == "watch")
        #expect(try Int.fetchOne(db, sql: "SELECT record_count FROM devices") == 4)
        #expect(try Int.fetchOne(db, sql: "SELECT record_count FROM measure_devices ms JOIN measures m ON m.id = ms.measure_id WHERE m.identifier LIKE '%StepCount'") == 2)
    }
}

@Test func newerExportAddsOnlyNewAndDiscardKeepsEarlier() throws {
    let a = record(start: "2026-01-01 10:00:00 +0000", value: "100")
    let b = record(start: "2026-01-02 10:00:00 +0000", value: "200")
    let db = try tempDatabase()
    try HealthImporter(database: db).run(url: try makeExport(records: [a]))
    let newer = try HealthImporter(database: db).run(url: try makeExport(records: [a, b]))
    #expect(newer.records_added == 1)
    #expect(newer.records_held == 1)

    try HealthImporter.discard(importID: newer.id, in: db)
    try db.pool.read { (db: Database) throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM records") == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM imports") == 1)
    }
}

@Test func cancelledImportLeavesNothing() throws {
    let db = try tempDatabase()
    let importer = HealthImporter(database: db)
    importer.progress.cancel()
    #expect(throws: CancellationError.self) {
        try importer.run(url: try makeExport(records: [record(start: "2026-01-01 10:00:00 +0000", value: "1")]))
    }
    try db.pool.read { (db: Database) throws -> Void in
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM imports") == 0)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM records") == 0)
    }
}

@Test func workoutsAndCorrelationsAreKept() throws {
    let extra = """
     <Correlation type="HKCorrelationTypeIdentifierBloodPressure" sourceName="Cuff" sourceVersion="1" creationDate="2026-01-01 08:00:00 +0000" startDate="2026-01-01 08:00:00 +0000" endDate="2026-01-01 08:00:00 +0000">
      <MetadataEntry key="HKTimeZone" value="Europe/London"/>
      <Record type="HKQuantityTypeIdentifierBloodPressureSystolic" sourceName="Cuff" sourceVersion="1" unit="mmHg" creationDate="2026-01-01 08:00:00 +0000" startDate="2026-01-01 08:00:00 +0000" endDate="2026-01-01 08:00:00 +0000" value="120"/>
     </Correlation>
     <Workout workoutActivityType="HKWorkoutActivityTypeRunning" duration="30" durationUnit="min" sourceName="Watch" sourceVersion="10" creationDate="2026-01-01 09:31:00 +0000" startDate="2026-01-01 09:00:00 +0000" endDate="2026-01-01 09:30:00 +0000">
      <WorkoutStatistics type="HKQuantityTypeIdentifierActiveEnergyBurned" startDate="2026-01-01 09:00:00 +0000" endDate="2026-01-01 09:30:00 +0000" sum="300" unit="kcal"/>
      <WorkoutStatistics type="HKQuantityTypeIdentifierDistanceWalkingRunning" startDate="2026-01-01 09:00:00 +0000" endDate="2026-01-01 09:30:00 +0000" sum="5" unit="km"/>
      <WorkoutRoute sourceName="Watch" sourceVersion="10" creationDate="2026-01-01 09:31:00 +0000" startDate="2026-01-01 09:00:00 +0000" endDate="2026-01-01 09:30:00 +0000">
       <FileReference path="/workout-routes/route_2026-01-01_9.00am.gpx"/>
      </WorkoutRoute>
     </Workout>
     <ActivitySummary dateComponents="2026-01-01" activeEnergyBurned="400" activeEnergyBurnedGoal="500" activeEnergyBurnedUnit="kcal"/>
    """
    let url = try makeExport(records: [], extra: extra)
    let db = try tempDatabase()
    let result = try HealthImporter(database: db).run(url: url)
    #expect(result.workouts_added == 1)
    try db.pool.read { (db: Database) throws -> Void in
        let w = try Row.fetchOne(db, sql: "SELECT * FROM workouts")!
        #expect(w["duration"] as Double == 1800)
        #expect(w["energy_kcal"] as Double == 300)
        #expect(w["distance_km"] as Double == 5)
        #expect(w["route_file"] as String == "route_2026-01-01_9.00am.gpx")
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM correlations") == 1)
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM records") == 1) // the systolic reading inside it
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM activity_summaries") == 1)
        #expect(result.export_date == 1_796_915_947)
    }
}

@Test func notAnExportIsRejected() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-empty-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    #expect(throws: ImportError.notAnExport) { try HealthImporter.validate(dir) }

    let bogusZip = dir.appendingPathComponent("export.zip")
    try Data("PK\u{03}\u{04}garbage".utf8).write(to: bogusZip)
    #expect {
        try HealthImporter.validate(bogusZip)
    } throws: { error in
        if case .damagedZip = error as? ImportError { return true }
        return false
    }
}

@Test func devicesAreSortedByTheHardwareThatWroteThem() throws {
    let phone = "name:iPhone, manufacturer:Apple Inc., model:iPhone, hardware:iPhone14,2, software:17.1"
    let t = "2026-01-01 10:00:00 +0000"
    let url = try makeExport(records: [
        // A watch: Apple Watch hardware, and the version is the watch's own system version.
        record(source: "Buck", start: t, value: "1"),
        record(source: "Buck", hardware: nil, start: "2026-01-01 11:00:00 +0000", value: "2"), // no details: still Buck's
        // A phone, likewise.
        record(source: "Isaac's iPhone", version: "17.1", hardware: phone, start: t, value: "3"),
        // Apps running on a phone and a watch: the hardware is Apple's, the version the app's.
        record("HKCategoryTypeIdentifierSleepAnalysis", source: "Clock", version: "50", hardware: phone, start: t, value: "HKCategoryValueSleepAnalysisInBed"),
        record("HKQuantityTypeIdentifierOxygenSaturation", source: "Blood Oxygen", version: "1", start: t, value: "0.97"),
        // Apps with another maker's hardware, or none.
        record("HKQuantityTypeIdentifierBodyMass", source: "Withings", version: "6.1", hardware: "name:Body Comp, manufacturer:Withings, model:Withings Scale", start: t, value: "80"),
        record(source: "WHOOP", version: "70255", hardware: nil, start: t, value: "4"),
    ])
    let db = try tempDatabase()
    _ = try HealthImporter(database: db).run(url: url)
    let kinds = Dictionary(uniqueKeysWithValues: try Devices.all(in: db).map { ($0.name, $0.kind) })
    #expect(kinds == ["Buck": .watch, "Isaac's iPhone": .phone, "Clock": .app, "Blood Oxygen": .app, "Withings": .app, "WHOOP": .app])
    try db.pool.read { (db: Database) throws -> Void in
        // Every device has a source: one for the watch, one for the phone, and one for each app.
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM devices WHERE source_id IS NULL") == 0)
        #expect(try String.fetchAll(db, sql: "SELECT name FROM sources ORDER BY position") ==
                ["Apple Watch", "iPhone", "Withings", "WHOOP", "Clock", "Blood Oxygen"])
        #expect(try Int.fetchOne(db, sql: "SELECT record_count FROM devices WHERE name = 'Buck'") == 2)
    }
}

@Test func mixedOrMissingEvidenceIsNotSorted() {
    var e = Devices.Evidence()
    e.watchOwn = 50; e.phoneOwn = 50; e.watchHardware = 50; e.phoneHardware = 50; e.anyHardware = 100; e.total = 100; e.fromExport = 100
    #expect(Devices.kind(for: e).0 == .unsorted)
    var feedOnly = Devices.Evidence()
    feedOnly.total = 10
    #expect(Devices.kind(for: feedOnly).0 == .unsorted)
    #expect(Devices.kind(for: Devices.Evidence()).0 == .unsorted)
}

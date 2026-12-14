import Foundation
import GRDB
import Testing
@testable import SeshatCore

private let day = Merger.dayStart(key: "2026-12-05")!
private let hr = "HKQuantityTypeIdentifierHeartRate"
private let sleep = "HKCategoryTypeIdentifierSleepAnalysis"
private let steps = "HKQuantityTypeIdentifierStepCount"

private func tempDB(_ name: String) throws -> AppDatabase {
    try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-\(name)-\(UUID().uuidString).sqlite"))
}

private func addMeasures(_ db: Database) throws {
    try db.execute(sql: """
        INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES
          ('\(hr)', 'Heart rate', 'Heart', 'reading', 'count/min'),
          ('\(sleep)', 'Sleep', 'Sleep', 'category', NULL),
          ('\(steps)', 'Steps', 'Activity', 'total', 'count');
        INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished');
        """)
}

private func add(_ db: Database, _ measure: String, _ device: String, _ start: Int64, _ end: Int64, _ value: DatabaseValueConvertible,
                 metadata: String? = nil) throws {
    try db.execute(sql: "INSERT OR IGNORE INTO devices (name) VALUES (?)", arguments: [device])
    try db.execute(sql: """
        INSERT INTO records (measure_id, device_id, start, end, value, metadata, import_id)
        VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, ?, 1)
        """, arguments: [measure, device, start, end, value, metadata])
}

/// A band is known by what it records, not its name: heart rate many times a day on many days, and
/// sleep. It goes above other apps in the starting order and is kept apart from the default metrics.
/// A blood pressure cuff, with a heart rate a day, is just an app.
@Test func aFitnessBandIsToldApartByItsRecords() throws {
    let database = try tempDB("band")
    try database.pool.write { db in
        try addMeasures(db)
        for d in 0..<20 {
            let t = day + Int64(d) * 86400
            try add(db, hr, "Cuff", t + 8 * 3600, t + 8 * 3600, 70.0)
            for i in 0..<30 { try add(db, hr, "Ring", t + Int64(i) * 2800, t + Int64(i) * 2800, 60.0 + Double(i % 5)) }
            if d < 8 { try add(db, sleep, "Ring", t - 3 * 3600, t + 4 * 3600, "HKCategoryValueSleepAnalysisAsleepUnspecified") }
        }
        try Devices.refresh(db)
    }
    let devices = try Devices.all(in: database)
    #expect(devices.first { $0.name == "Ring" }?.kind == .band)
    #expect(devices.first { $0.name == "Cuff" }?.kind == .app)
    let order = try SourceOrder.order(in: database)
    #expect(order.map(\.name) == ["Ring", "Cuff"])
    #expect(order.first?.kind == "band")

    let ring = order[0].sourceID
    let ids = try database.pool.read { db in
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT identifier, id FROM measures WHERE parent_id IS NULL").map { ($0[0] as String, $0[1] as Int64) })
    }
    #expect(try KeptApart.sources(measureID: ids[hr]!, in: database) == [ring])
    #expect(try KeptApart.sources(measureID: ids[sleep]!, in: database) == [ring])

    // Merged back by hand, it stays merged after the next import.
    try KeptApart.setUse(.merged, measureID: ids[hr]!, sourceID: ring, in: database)
    try database.pool.write { db in try Devices.refresh(db) }
    #expect(try KeptApart.sources(measureID: ids[hr]!, in: database).isEmpty)
}

/// A source can be left out of one metric: out of its merge, with no metric of its own, and back in
/// the check against Apple Health, which counts it.
@Test func aSourceCanBeLeftOutOfOneMetric() throws {
    let database = try tempDB("left-out")
    try database.pool.write { db in
        try addMeasures(db)
        try add(db, steps, "Watch", day + 9 * 3600, day + 9 * 3600 + 600, 1000.0)
        try add(db, steps, "Diary", day + 15 * 3600, day + 15 * 3600 + 600, 400.0)
        try Devices.refresh(db)
        try db.execute(sql: "UPDATE devices SET kind = 'watch' WHERE name = 'Watch'")
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
    func value() throws -> Double? {
        try database.pool.read { db in try MergeCheck.value(identifier: steps, dayStart: day, db) }
    }
    #expect(try value() == 1400)
    let row = try #require(try KeptApart.overview(in: database).first)
    let diary = try #require(row.sources.first { $0.sourceName == "Diary" })
    #expect(row.kinds == [.watch, .app])

    let touched = try KeptApart.setUse(.leftOut, measureID: row.metricID, sourceID: diary.sourceID, in: database)
    try Remerger.run(database, only: touched)
    #expect(try value() == 1000)
    #expect(try KeptApart.use(measureID: row.metricID, sourceID: diary.sourceID, in: database) == .leftOut)
    #expect(try MeasureListItem.all(in: database).filter(\.isKeptApart).isEmpty)
    #expect(try KeptApart.overview(in: database).first?.sources.first { $0.sourceID == diary.sourceID }?.use == .leftOut)
    // The check counts it back in, and its records say so.
    #expect(try MergeCheck.separateSourceNames(identifier: steps, in: database) == ["Diary"])
    let records = try MergeCheck.records(identifier: steps, day: "2026-12-05", in: database)
    #expect(records.first { $0.source == "Diary" }?.isLeftOut == true)

    // Separate instead: no longer left out, and a metric of its own.
    let apart = try KeptApart.setUse(.separate, measureID: row.metricID, sourceID: diary.sourceID, in: database)
    try Remerger.run(database, only: apart)
    #expect(try KeptApart.leftOut(measureID: row.metricID, in: database).isEmpty)
    #expect(try MeasureListItem.all(in: database).filter(\.isKeptApart).count == 1)

    // And back in.
    let back = try KeptApart.setUse(.merged, measureID: row.metricID, sourceID: diary.sourceID, in: database)
    try Remerger.run(database, only: back)
    #expect(try value() == 1400)
}

/// What each source gives: record lengths, a running total written as whole days, sleep without
/// stages, and the extras in metadata with bookkeeping left out.
@Test func eachSourcesProfileSaysWhatItGives() throws {
    let database = try tempDB("profiles")
    try database.pool.write { db in
        try addMeasures(db)
        for d in 0..<10 {
            let t = day + Int64(d) * 86400
            // A band's steps as one record a day; the watch's in ten-minute pieces.
            try add(db, steps, "Band", t, t + 86400, 9000.0)
            for i in 0..<6 { try add(db, steps, "Watch", t + Int64(i) * 3600, t + Int64(i) * 3600 + 600, 100.0) }
            // Sleep: the band without stages, with its recovery score; the watch with stages.
            let meta = #"{"WHOOP Recovery":"\#(50 + d)","HKMetadataKeySyncIdentifier":"whoop://sleep/\#(d)"}"#
            try add(db, sleep, "Band", t - 3600, t + 3600, "HKCategoryValueSleepAnalysisAsleepUnspecified", metadata: meta)
            try add(db, sleep, "Band", t + 3600, t + 3700, "HKCategoryValueSleepAnalysisAwake", metadata: meta)
            try add(db, sleep, "Watch", t - 3600, t, "HKCategoryValueSleepAnalysisAsleepCore")
            try add(db, sleep, "Watch", t, t + 1800, "HKCategoryValueSleepAnalysisAsleepREM")
        }
        try add(db, steps, "Watch", day - 86400, day - 86400 + 60, 12.0, metadata: #"{"HKWasUserEntered":"1"}"#)
        try Devices.refresh(db)
    }
    let all = try SourceProfiles.all(in: database)
    let (ids, sources) = try database.pool.read { db in
        (Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT identifier, id FROM measures").map { ($0[0] as String, $0[1] as Int64) }),
         Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT name, id FROM sources").map { ($0[0] as String, $0[1] as Int64) }))
    }
    let bandSteps = try #require(all[ids[steps]!]?[sources["Band"]!])
    let watchSteps = try #require(all[ids[steps]!]?[sources["Watch"]!])
    #expect(bandSteps.writesLongRecords && !watchSteps.writesLongRecords)
    #expect(SourceProfiles.longRecordWarning(bandSteps, source: "Band", metric: "Steps")?.hasPrefix("Band writes steps as long records: 100%") == true)
    #expect(watchSteps.enteredByHand == 1)
    #expect(SourceProfiles.extrasText(watchSteps) == "Entered by hand on 1")

    let bandSleep = try #require(all[ids[sleep]!]?[sources["Band"]!])
    let watchSleep = try #require(all[ids[sleep]!]?[sources["Watch"]!])
    #expect(SourceProfiles.sleepText(bandSleep) == "Asleep and awake, no stages")
    #expect(SourceProfiles.sleepText(watchSleep) == "Core and REM")
    #expect(bandSleep.extras.map(\.name) == ["WHOOP Recovery"])
    #expect(bandSleep.extras.first?.low == 50 && bandSleep.extras.first?.high == 59)
    #expect(SourceProfiles.extrasText(bandSleep) == "WHOOP Recovery (50 to 59)")

    // One metric alone gives the same.
    #expect(try SourceProfiles.profiles(measureID: ids[sleep]!, in: database)[sources["Band"]!] == bandSleep)
}

@Test func metadataKeysReadAsWords() {
    #expect(SourceProfiles.extraName("HKMetadataKeyHeartRateMotionContext") == "Heart rate motion context")
    #expect(SourceProfiles.extraName("HKMetadataKeyBarometricPressure") == "Barometric pressure")
    #expect(SourceProfiles.extraName("WHOOP Recovery") == "WHOOP Recovery")
    #expect(SourceProfiles.extraName("HKMetadataKeySyncIdentifier") == nil)
    #expect(SourceProfiles.extraName("Withings User Identifier") == nil)
    #expect(SourceProfiles.extraName("Health Mate App Version") == nil)
    #expect(SourceProfiles.extraName("analysisMethod") == "Analysis method")
}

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

/// The sources check: each other source of a metric is merged, left out or given a metric of its
/// own named for what it measures, from what its records show.
@Test func theSourcesCheckSuggestsWhatEachSourceIs() throws {
    let database = try tempDB("review")
    let rhr = "HKQuantityTypeIdentifierRestingHeartRate"
    let energy = "HKQuantityTypeIdentifierActiveEnergyBurned"
    let systolic = "HKQuantityTypeIdentifierBloodPressureSystolic"
    try database.pool.write { db in
        try addMeasures(db)
        try db.execute(sql: """
            INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES
              ('\(rhr)', 'Resting heart rate', 'Heart', 'reading', 'count/min'),
              ('\(energy)', 'Active energy', 'Activity', 'total', 'kcal'),
              ('\(systolic)', 'Blood pressure, systolic', 'Heart', 'reading', 'mmHg');
            INSERT INTO hardware (description, name, manufacturer, model) VALUES ('relay', 'Apple Watch via Apple Health', 'Relay Co', 'Tracker');
            """)
        for d in 0..<40 {
            let t = day + Int64(d) * 86400
            // The watch: heart rate through the day, resting heart rate, energy.
            for i in 0..<24 { try add(db, hr, "Watch", t + Int64(i) * 3600, t + Int64(i) * 3600, 70.0) }
            try add(db, rhr, "Watch", t + 20 * 3600, t + 20 * 3600, 60.0)
            for i in 0..<12 { try add(db, energy, "Watch", t + Int64(i) * 3600, t + Int64(i) * 3600 + 600, 20.0) }
            try add(db, steps, "Watch", t + 3600, t + 4200, 500.0)
            try add(db, steps, "Phone", t + 7200, t + 7800, 300.0)
            // The band: heart rate in a workout only, sleep, and a resting heart rate at waking.
            try add(db, sleep, "Band", t - 4 * 3600, t + 3 * 3600, "HKCategoryValueSleepAnalysisAsleepUnspecified")
            try add(db, rhr, "Band", t + 3 * 3600, t + 3 * 3600, 52.0)
            for i in 0..<30 { try add(db, hr, "Band", t + 17 * 3600 + Int64(i) * 60, t + 17 * 3600 + Int64(i) * 60, 120.0) }
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name) VALUES ('Band')")
            try db.execute(sql: """
                INSERT INTO workouts (activity_type, device_id, start, end, detail, import_id)
                VALUES ('Run', (SELECT id FROM devices WHERE name = 'Band'), ?, ?, '{}', 1)
                """, arguments: [t + 17 * 3600 - 60, t + 18 * 3600])
            // A cuff: a heart rate with each blood pressure reading.
            try add(db, systolic, "Cuff", t + 8 * 3600, t + 8 * 3600, 120.0)
            try add(db, hr, "Cuff", t + 8 * 3600, t + 8 * 3600, 66.0)
            // A tracker app passing on the watch's energy.
            try add(db, energy, "Relay", t + 3600, t + 3600 + 1800, 25.0)
        }
        try db.execute(sql: "UPDATE records SET hardware_id = (SELECT id FROM hardware WHERE description = 'relay') WHERE device_id = (SELECT id FROM devices WHERE name = 'Relay')")
        try Devices.refresh(db)
        try db.execute(sql: "UPDATE devices SET kind = 'watch' WHERE name = 'Watch'")
        try db.execute(sql: "UPDATE devices SET kind = 'phone' WHERE name = 'Phone'")
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
    let rows = try SourceReview.pending(in: database)
    func row(_ metric: String, _ source: String) -> SourceReview.Row? { rows.first { $0.metric == metric && $0.source == source } }
    #expect(row("Heart rate", "Band")?.suggested == .separate)
    #expect(row("Heart rate", "Band")?.suggestedName == "Workout heart rate (Band)")
    #expect(row("Resting heart rate", "Band")?.suggestedName == "Overnight resting heart rate (Band)")
    #expect(row("Heart rate", "Cuff")?.suggestedName == "Heart rate at blood pressure check (Cuff)")
    #expect(row("Active energy", "Relay")?.suggested == .leftOut)
    #expect(row("Active energy", "Relay")?.finding == .copies)
    // The phone fills the watch's gaps, as in Apple Health: nothing to ask.
    #expect(row("Steps", "Phone") == nil)

    // Applied: nothing is pending, and the choices stand.
    let touched = try SourceReview.apply(rows.map { ($0, $0.suggested, $0.suggestedName) }, in: database)
    try Remerger.run(database, only: touched)
    #expect(try SourceReview.pending(in: database).isEmpty)
    let names = try MeasureListItem.all(in: database).filter(\.isKeptApart).map(\.name)
    #expect(names.contains("Workout heart rate (Band)"))
    #expect(!names.contains("Heart rate (Band)"))
    let hrID = try #require(rows.first { $0.metric == "Heart rate" }?.metricID)
    #expect(try KeptApart.use(measureID: try #require(row("Active energy", "Relay")?.metricID), sourceID: try #require(row("Active energy", "Relay")?.sourceID), in: database) == .leftOut)

    // A new source that measures the same as the watch, on as many days: the check asks about it only.
    try database.pool.write { db in
        for d in 0..<40 {
            let t = day + Int64(d) * 86400
            for i in 0..<24 { try add(db, hr, "Ring", t + Int64(i) * 3600 + 60, t + Int64(i) * 3600 + 60, 68.0) }
        }
        try Devices.refresh(db)
    }
    let next = try SourceReview.pending(in: database)
    #expect(next.map(\.source) == ["Ring"])
    #expect(next.first?.metricID == hrID && next.first?.finding == .sameMeasure && next.first?.rival == "Apple Watch" && next.first?.needsChoice == true)
    #expect(next.first?.suggested == .fillsGaps)
}

/// A source that only fills gaps is used on days the others have nothing, and never mixed into a
/// day they have.
@Test func aGapFillingSourceIsUsedOnlyOnEmptyDays() throws {
    let database = try tempDB("gaps")
    try database.pool.write { db in
        try addMeasures(db)
        // The watch on day 0; the app on days 0 and 1.
        try add(db, steps, "Watch", day + 3600, day + 4200, 1000.0)
        try add(db, steps, "Diary", day + 15 * 3600, day + 15 * 3600 + 600, 400.0)
        try add(db, steps, "Diary", day + 86400 + 3600, day + 86400 + 4200, 700.0)
        try Devices.refresh(db)
        try db.execute(sql: "UPDATE devices SET kind = 'watch' WHERE name = 'Watch'")
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
    func value(_ d: Int64) throws -> Double? {
        try database.pool.read { db in try MergeCheck.value(identifier: steps, dayStart: Merger.dayStart(day + d * 86400 + 3600), db) }
    }
    #expect(try value(0) == 1400)
    let row = try #require(try KeptApart.overview(in: database).first)
    let diary = try #require(row.sources.first { $0.sourceName == "Diary" })
    let touched = try KeptApart.setUse(.fillsGaps, measureID: row.metricID, sourceID: diary.sourceID, in: database)
    try Remerger.run(database, only: touched)
    #expect(try value(0) == 1000)
    #expect(try value(1) == 700)
    #expect(try KeptApart.use(measureID: row.metricID, sourceID: diary.sourceID, in: database) == .fillsGaps)
}

/// A band's nightly extra on its sleep records becomes a metric of its own: one value a night,
/// the one on the record that ends last.
@Test func aNightlyExtraBecomesAMetric() throws {
    let database = try tempDB("extra")
    try database.pool.write { db in
        try addMeasures(db)
        for d in 0..<35 {
            let t = day + Int64(d) * 86400
            let meta = #"{"WHOOP Recovery":"\#(40 + d)","analysisMethod":"4","HKMetadataKeySyncIdentifier":"whoop://sleep/\#(d)"}"#
            try add(db, sleep, "WHOOP", t - 4 * 3600, t + 2 * 3600, "HKCategoryValueSleepAnalysisAsleepUnspecified", metadata: meta)
            try add(db, sleep, "WHOOP", t + 2 * 3600, t + 2 * 3600 + 600, "HKCategoryValueSleepAnalysisAwake", metadata: meta)
        }
        try Devices.refresh(db)
        try Merger.mergeAll(db)
    }
    let recovery = try #require(try MeasureListItem.all(in: database).first { $0.name == "Recovery (WHOOP)" })
    #expect(recovery.group == "Sleep")
    let values = try database.pool.read { db in
        try Double.fetchAll(db, sql: "SELECT value FROM merged WHERE measure_id = ? ORDER BY start", arguments: [recovery.id])
    }
    #expect(values.count == 35 && values.first == 40 && values.last == 74)
    // Again, as after the next import: nothing doubles.
    try database.pool.write { db in try Devices.refresh(db) }
    let count = try database.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE measure_id = ?", arguments: [recovery.id]) }
    #expect(count == 35)
    // A setting that never changes makes no metric; one left from an earlier build is removed.
    #expect(try MeasureListItem.all(in: database).allSatisfy { !$0.name.hasPrefix("Analysis method") })
    let removed = try database.pool.write { db in
        try db.execute(sql: """
            INSERT INTO measures (identifier, name, unit, group_name, kind) VALUES ('SeshatExtra:x:analysisMethod', 'Analysis method (WHOOP)', '', 'Sleep', 'reading');
            INSERT INTO records (measure_id, device_id, start, end, value, import_id)
              SELECT (SELECT id FROM measures WHERE identifier = 'SeshatExtra:x:analysisMethod'), device_id, start, end, 4, import_id
              FROM records WHERE measure_id = \(recovery.id);
            """)
        return try ExtraMetrics.removeConstant(db)
    }
    #expect(removed == 1)
    let left = try database.pool.read { db in
        (try Int.fetchOne(db, sql: "SELECT count(*) FROM measures WHERE identifier = 'SeshatExtra:x:analysisMethod'"),
         try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE measure_id = ?", arguments: [recovery.id]))
    }
    #expect(left.0 == 0 && left.1 == 35)
}

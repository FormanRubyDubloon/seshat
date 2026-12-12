import Foundation
import GRDB
import Testing
@testable import SeshatCore

/// Step 3 of the third brief: a running total reads the app's own merge up to the join point and
/// the Totals feed's hours after it, as one line.
@Test func stepsJoinTheFeedsHoursAtTheEndOfTheFullImport() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-join-\(UUID().uuidString).sqlite"))
    let day = Merger.dayStart(key: "2026-12-10")!
    let join = day + 15 * 3600 + 19 * 60          // the export ends at 15:19
    let steps = MergedMeasure.steps.rawValue
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind) VALUES (?, 'Steps', 'Activity', 'total')", arguments: [steps])
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, export_date, started_at, status) VALUES (1, 'export', '', 0, ?, 0, 'finished')",
                       arguments: [join])
        try db.execute(sql: "INSERT INTO devices (name, kind) VALUES ('Watch', 'watch')")
        // The watch's own records: 100 steps a quarter hour from 14:00, and one 14:50-15:10 record
        // of 200 crossing into the join hour.
        for q in 0..<4 {
            let a = day + 14 * 3600 + Int64(q) * 900
            try db.execute(sql: "INSERT INTO records (measure_id, device_id, start, end, value, import_id) VALUES (1, 1, ?, ?, 100, 1)", arguments: [a, a + 600])
        }
        try db.execute(sql: "INSERT INTO records (measure_id, device_id, start, end, value, import_id) VALUES (1, 1, ?, ?, 999, 1)",
                       arguments: [day + 15 * 3600 + 1200, day + 15 * 3600 + 1800])    // in the join hour: left to the feed
        try db.execute(sql: "INSERT INTO records (measure_id, device_id, start, end, value, import_id) VALUES (1, 1, ?, ?, 200, 1)",
                       arguments: [day + 14 * 3600 + 3000, day + 15 * 3600 + 600])
        try Devices.refresh(db)
        try db.execute(sql: "UPDATE devices SET kind = 'watch'")
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
        try Summaries.buildAll(db)
    }
    func dayTotal() throws -> Double? { try database.pool.read { try MergeCheck.value(identifier: steps, dayStart: day, $0) } }
    // Before any totals file, the app's own merge carries on alone.
    #expect(try dayTotal() == 1599)

    // A totals file with Apple Health's hours for 15:00 (the join hour) and 16:00.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-join-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    f.timeZone = TimeZone(secondsFromGMT: 0)
    func at(_ h: Int64) -> String { f.string(from: Date(timeIntervalSince1970: TimeInterval(day + h * 3600))) }
    let file = dir.appendingPathComponent("HealthAutoExport-2026-50.json")
    func write(_ hours: [(Int64, Double)]) throws {
        try JSONSerialization.data(withJSONObject: ["data": ["metrics": [["name": "step_count", "units": "count",
            "data": hours.map { ["date": at($0.0), "qty": $0.1, "source": "Watch|Phone"] }]]]]).write(to: file)
        try TotalsImporter.importFile(file, into: database)
    }
    try write([(15, 250), (16, 1000)])

    // 14:00 is the merge's (400, and half the crossing record, 100); the join hour and after are
    // the feed's (250 + 1000), and the watch's steps in the join hour are not counted twice.
    #expect(abs(try dayTotal()! - 1750) < 1e-9)
    try database.pool.read { db in
        let hours = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
            SELECT bucket, sum, top_source FROM summaries WHERE measure_id = 1 AND source_id = 0 AND size = 'hour'
            """).map { (($0["bucket"] as Int64 - day) / 3600, ($0["sum"] as Double, $0["top_source"] as Int64)) })
        #expect(abs(hours[14]!.0 - 500) < 1e-9 && hours[15]?.0 == 250 && hours[16]?.0 == 1000)
        #expect(hours[16]?.1 == FeedJoin.appleHealthSource)
        // The watch's own line stops at the join hour: there is no source to filter by after it.
        let watch = try Int64.fetchAll(db, sql: "SELECT bucket FROM summaries WHERE measure_id = 1 AND source_id > 0 AND size = 'hour'")
        #expect(watch.allSatisfy { $0 < day + 15 * 3600 } && !watch.isEmpty)
        let daySum = try Double.fetchOne(db, sql: "SELECT sum FROM summaries WHERE measure_id = 1 AND source_id = 0 AND size = 'day' AND bucket = ?", arguments: [day])
        #expect(abs(daySum! - 1750) < 1e-9)
    }
    // The day's detail lists the feed's hours as Apple Health's, counted.
    let detail = try MergeCheck.records(identifier: steps, day: "2026-12-10", in: database)
    let feed = detail.filter { $0.source == FeedJoin.appleHealthName }
    #expect(feed.map(\.counted) == [250, 1000])
    #expect(abs(detail.filter { $0.source != FeedJoin.appleHealthName }.reduce(0) { $0 + $1.counted } - 500) < 1e-9)

    // The week's file rewritten with the join day's earlier hours too (Apple Health has steps the
    // export never saw, 600 at 14:00 against the export's 500): the feed takes the whole join day.
    try write([(14, 600), (15, 250), (16, 1000)])
    #expect(try database.pool.read { try FeedJoin.joinHour($0) } == day)
    #expect(abs(try dayTotal()! - 1850) < 1e-9)
    let watchAfter = try database.pool.read {
        try Int64.fetchAll($0, sql: "SELECT bucket FROM summaries WHERE measure_id = 1 AND source_id > 0 AND size = 'hour' AND bucket >= ?", arguments: [day])
    }
    #expect(watchAfter.isEmpty)
}

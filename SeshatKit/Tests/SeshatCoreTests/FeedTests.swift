import Foundation
import Testing
@testable import SeshatCore

/// The step 5 pass check: a feed file that overlaps the import adds only the records that are new.
@Test func overlappingFeedFilesAddOnlyNewRecords() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-feed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 7
    let day = Calendar.current.date(from: c)!
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    func at(_ hours: Double) -> String { f.string(from: day.addingTimeInterval(hours * 3600)) }
    let t0 = Int64(day.timeIntervalSince1970)

    // The full import: two heart rate readings from the watch.
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, export_date, started_at, status) VALUES (1, 'export', '', 0, ?, 0, 'finished')", arguments: [t0])
        try db.execute(sql: "INSERT INTO sources (id, name) VALUES (1, 'Watch')")
        try db.execute(sql: "INSERT INTO measures (id, identifier, name, unit, group_name, kind) VALUES (1, 'HKQuantityTypeIdentifierHeartRate', 'Heart rate', 'count/min', 'Heart', 'reading')")
        for (h, v) in [(1.0, 60.0), (2.0, 62.0)] {
            try db.execute(sql: "INSERT INTO records (measure_id, source_id, start, end, value, import_id) VALUES (1, 1, ?, ?, ?, 1)",
                           arguments: [t0 + Int64(h * 3600), t0 + Int64(h * 3600), v])
        }
    }

    func file(heart: [(Double, Double)], extra: Bool) throws -> URL {
        var metrics: [[String: Any]] = [[
            "name": "heart_rate", "units": "count/min",
            "data": heart.map { ["date": at($0.0), "Min": $0.1, "Avg": $0.1, "Max": $0.1, "source": "Watch"] },
        ], [
            "name": "step_count", "units": "count", "data": [["date": at(3), "qty": 12, "source": "Watch"]],
        ]]
        if extra {
            metrics.append(["name": "sleep_analysis", "units": "hr", "data": [
                ["startDate": at(-2), "endDate": at(-1), "qty": 1, "value": "Core", "source": "Watch"]]])
            metrics.append(["name": "blood_pressure", "units": "mmHg", "data": [
                ["date": at(8), "systolic": 120, "diastolic": 80, "source": "Scale"]]])
        }
        let url = dir.appendingPathComponent("HealthAutoExport-2026-12-07.json")
        try JSONSerialization.data(withJSONObject: ["data": ["metrics": metrics]]).write(to: url)
        return url
    }

    // First file overlaps both imported readings and brings two new ones, a sleep segment and a blood pressure.
    let first = try FeedImporter.importFile(try file(heart: [(1, 60), (2, 62), (3, 70), (4, 72)], extra: true), into: database)
    #expect(first.status == "finished")
    #expect(first.records_added == 5)
    #expect(first.records_held == 2)

    // The newer copy of the day drops 4 h and 2 h and adds 5 h. 2 h came from the full import, so it stays.
    let second = try FeedImporter.importFile(try file(heart: [(1, 60), (3, 70), (5, 75)], extra: true), into: database)
    #expect(second.records_added == 1)
    #expect(second.records_held == 5)
    let hours = try database.pool.read { db in
        try Int64.fetchAll(db, sql: "SELECT start FROM records WHERE measure_id = 1 ORDER BY start")
    }.map { ($0 - t0) / 3600 }
    #expect(hours == [1, 2, 3, 5])

    // The same file again adds nothing.
    let third = try FeedImporter.importFile(try file(heart: [(1, 60), (3, 70), (5, 75)], extra: true), into: database)
    #expect(third.records_added == 0)
    #expect(third.records_held == 6)

    // Heart rate has summaries for the new readings.
    let summarised = try database.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM summaries WHERE measure_id = 1")! }
    #expect(summarised > 0)

    // A later full import takes over: its own copy of 3 h wins, and 5 h becomes its record.
    let (left, feedLeft) = try database.pool.write { db in
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, export_date, started_at, status) VALUES (9, 'export', '', 0, ?, 0, 'finished')", arguments: [t0 + 10 * 3600])
        try db.execute(sql: "INSERT INTO records (measure_id, source_id, start, end, value, import_id) VALUES (1, 1, ?, ?, 70, 9)", arguments: [t0 + 3 * 3600, t0 + 3 * 3600 + 1])
        try FeedImporter.handOver(toExport: 9, db)
        return (try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE measure_id = 1")!,
                try Int.fetchOne(db, sql: "SELECT count(*) FROM records WHERE import_id IN (SELECT id FROM imports WHERE kind = 'feed') AND start < ?", arguments: [t0 + 10 * 3600])!)
    }
    #expect(left == 4)
    #expect(feedLeft == 0)
}

@Test func feedReadsUnitsAndFileDays() {
    #expect(FeedImporter.convert(180, from: "lb", to: "kg")! - 81.6466 < 0.001)
    #expect(FeedImporter.convert(97, from: "%", to: "%") == 0.97)
    #expect(FeedImporter.convert(0.5, from: "%", to: "%") == 0.005)
    #expect(FeedImporter.convert(60, from: "bpm", to: "count/min") == 60)
    #expect(FeedImporter.convert(1, from: "furlong", to: "km") == nil)
    let one = FeedImporter.namedDays("HealthAutoExport-2026-12-07.json")!
    #expect(one.upperBound - one.lowerBound == 86399)
    let two = FeedImporter.namedDays("HealthAutoExport-2026-12-06-2026-12-07.json")!
    #expect(two.upperBound - two.lowerBound == 2 * 86400 - 1)
    #expect(FeedImporter.namedDays("export.json") == nil)
}

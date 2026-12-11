import Foundation
import GRDB
import Testing
@testable import SeshatCore

private func db() throws -> AppDatabase {
    try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-summary-\(UUID().uuidString).sqlite"))
}

private let day = Merger.dayStart(key: "2026-12-05")!

@Test func chartResolutionKeepsAboutAPointAPixel() {
    let hour = 3600.0, dayLength = 86400.0
    // A day grouping over 90 days on a wide chart stays at days.
    #expect(ChartData.resolution(span: 90 * dayLength, maxPoints: 1500, grouping: .day) == .summary(.day))
    // Ten years of days is too many points, so it coarsens.
    let tenYears = ChartData.resolution(span: 3650 * dayLength, maxPoints: 1500, grouping: .day)
    #expect(tenYears == .summary(.week))
    // A week grouping over 7 days would leave 1 point, so it refines to hours.
    #expect(ChartData.resolution(span: 7 * dayLength, maxPoints: 1500, grouping: .week) == .summary(.day))
    // The grouping is kept when it fits, however few points that gives.
    #expect(ChartData.resolution(span: 90 * dayLength, maxPoints: 1500, grouping: .month) == .summary(.month))
    #expect(ChartData.resolution(span: 365 * dayLength, maxPoints: 1500, grouping: .month) == .summary(.month))
    // Under a day in view: raw records.
    #expect(ChartData.resolution(span: 6 * hour, maxPoints: 1500, grouping: .day) == .raw)
}

@Test func readingSummariesKeepHighsLowsAndATimeWeightedAverage() throws {
    let database = try db()
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind) VALUES ('HKQuantityTypeIdentifierHeartRate', 'Heart rate', 'Heart', 'reading')")
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        try db.execute(sql: "INSERT INTO devices (name, kind) VALUES ('Watch', 'watch')")
        // Hour 1: three readings averaging 60. Hour 2: one reading of 120.
        for (t, v) in [(day + 3600, 50.0), (day + 3700, 60), (day + 3800, 70), (day + 7200, 120)] {
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id) VALUES (1, 1, ?, ?, ?, 1)
                """, arguments: [t, t, v])
        }
        try Devices.refresh(db)
        try Merger.mergeAll(db)
        try Summaries.buildAll(db)
    }
    let row = try database.pool.read { db in
        try Row.fetchOne(db, sql: "SELECT min, max, sum, count FROM summaries WHERE measure_id = 1 AND source_id = 0 AND size = 'day'")
    }
    let r = try #require(row)
    #expect(r["min"] as Double == 50)
    #expect(r["max"] as Double == 120)
    // The day's average is the mean of its hours (60 and 120), not of its readings.
    #expect(abs((r["sum"] as Double) / (r["count"] as Double) - 90) < 1e-9)
}

import Foundation
import GRDB
import Testing
@testable import SeshatCore

private func db() throws -> AppDatabase {
    try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-merge-\(UUID().uuidString).sqlite"))
}

/// Adds a source, its records for a measure, and refreshes the per-source counts.
private func seed(_ database: AppDatabase, _ measure: MergedMeasure, _ rows: [(source: String, kind: String, start: Int64, end: Int64, value: Double)]) throws {
    try database.pool.write { db in
        try db.execute(sql: "INSERT OR IGNORE INTO measures (identifier, name, group_name, kind) VALUES (?, 'x', 'x', 'total')", arguments: [measure.rawValue])
        try db.execute(sql: "INSERT OR IGNORE INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        for r in rows {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, ?)", arguments: [r.source, r.kind])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [measure.rawValue, r.source, r.start, r.end, r.value])
        }
        try Devices.refresh(db)
        // Devices.refresh sorts devices by their hardware, which these records lack; keep the test's kinds.
        for r in rows { try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [r.kind, r.source]) }
        try Merger.mergeAll(db)
    }
}

private let day = Merger.dayStart(key: "2026-12-05")!

@Test func slotsFollowTheQuarterHours() {
    #expect(Merger.slots(0, 900) == 0...0)
    #expect(Merger.slots(899, 901) == 0...1)
    #expect(Merger.slots(1800, 1800) == 2...2)
}

@Test func aQuarterHourBelongsToTheHighestSourceThatTouchesIt() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch", "watch", day + 3600, day + 3900, 100),          // 01:00-01:05
        ("Phone", "phone", day + 3600, day + 4500, 300),          // 01:00-01:15: same quarter hour, so left out
        ("Phone", "phone", day + 4500, day + 5400, 200),          // 01:15-01:30: the phone's own
        ("Band", "app", day, day + 86400, 9600),                  // the whole day, 100 a quarter hour
    ])
    let total = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    // Watch 100 + phone 200 + the band's 94 other quarter hours.
    let expected: Double = 100 + 200 + 9400
    #expect(abs((total ?? 0) - expected) < 1e-6)
}

@Test func stepsCountOverlapsOnceInProportion() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch", "watch", day + 3600, day + 7200, 1000),         // 01:00-02:00
        ("Phone", "phone", day + 5400, day + 9000, 600),          // 01:30-02:30: half covered by the watch
        ("Phone", "phone", day + 36000, day + 36600, 50),         // 10:00, phone only
    ])
    let total = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(abs((total ?? 0) - 1350) < 1e-6)

    // Put the phone first: now the watch only adds its first, uncovered half.
    let order = try Merger.priorities(.steps, in: database)
    #expect(order.map(\.name) == ["Watch", "Phone"])
    try Merger.setPriorities(.steps, order.reversed(), in: database)
    let reversed = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(abs((reversed ?? 0) - 1150) < 1e-6)

    // Leave the phone out altogether.
    var unused = try Merger.priorities(.steps, in: database)
    unused[0].used = false
    try Merger.setPriorities(.steps, unused, in: database)
    #expect(try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) } == 1000)
}

@Test func recordAcrossMidnightIsSplitBetweenDays() throws {
    let database = try db()
    try seed(database, .steps, [("Band", "app", day - 6 * 3600, day + 18 * 3600, 2400)])
    let total = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(abs((total ?? 0) - 1800) < 0.001)
}

@Test func restingHeartRateTakesHighestSourceEachDay() throws {
    let database = try db()
    try seed(database, .restingHeartRate, [
        ("Watch", "watch", day + 3600, day + 3600, 58),
        ("Band", "app", day + 7200, day + 7200, 52),
        ("Band", "app", day + 86400 + 7200, day + 86400 + 7200, 54),   // next day: Band only
    ])
    let (a, b) = try database.pool.read { db in
        (try MergeCheck.value(.restingHeartRate, dayStart: day, db), try MergeCheck.value(.restingHeartRate, dayStart: Merger.dayEnd(day), db))
    }
    #expect(a == 58)
    #expect(b == 54)
}

@Test func checkDaysMatchWithinOnePercent() throws {
    let database = try db()
    try seed(database, .steps, [("Watch", "watch", day + 3600, day + 7200, 10_000)])
    try MergeCheck.setDay(.steps, day: "2026-12-05", appleValue: 10_080, in: database)
    let d = try MergeCheck.days(.steps, in: database)
    #expect(d.count == 1)
    #expect(d[0].isMatch(.steps))
    try MergeCheck.setDay(.steps, day: "2026-12-05", appleValue: 10_200, in: database)
    #expect(try MergeCheck.days(.steps, in: database)[0].isMatch(.steps) == false)
    let records = try MergeCheck.records(.steps, day: "2026-12-05", in: database)
    #expect(records.count == 1 && records[0].counted == 10_000)
}

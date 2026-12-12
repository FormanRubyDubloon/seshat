import Foundation
import GRDB
import Testing
@testable import SeshatCore

@Test func eachFeedShowsTheRightStatus() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-status-\(UUID().uuidString)")
    for f in ["records", "totals", "mind"] {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(f), withIntermediateDirectories: true)
    }
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try FeedFolders.setFolder(.records, dir.appendingPathComponent("records"), in: database)
    try FeedFolders.setFolder(.totals, dir.appendingPathComponent("totals"), in: database)
    try FeedFolders.setFolder(.workouts, dir.appendingPathComponent("moved away"), in: database)
    try database.pool.write { db in
        for (feed, ago) in [("records", 3600.0), ("totals", 3.2 * 86400)] {
            try db.execute(sql: "INSERT INTO feed_files (feed, path, size, modified, digest, result, seen_at) VALUES (?, ?, 1, ?, '', 'imported', 0)",
                           arguments: [feed, "/\(feed)/HealthAutoExport-2026-50.json", now.timeIntervalSince1970 - ago])
        }
    }
    var s = try FeedFolders.states(in: database, paused: false, now: now)
    #expect(s.map(\.status) == [.upToDate, .quiet(days: 3), .folderNotFound, .notSetUp])
    #expect(s.map(\.status.title) == ["Up to date", "Quiet for 3 days", "Folder not found", "Not set up"])
    // A folder chosen that no file has come to yet is not set up either.
    try FeedFolders.setFolder(.mind, dir.appendingPathComponent("mind"), in: database)
    s = try FeedFolders.states(in: database, paused: false, now: now)
    #expect(s[3].status == .notSetUp)
    // Paused: every feed with a folder says so, but a missing folder still says it's missing.
    s = try FeedFolders.states(in: database, paused: true, now: now)
    #expect(s.map(\.status) == [.paused, .paused, .folderNotFound, .paused])
}

@Test func recentImportsSayWhatEachFileWas() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-recent-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    try database.pool.write { db in
        let notes = String(decoding: try JSONEncoder().encode([SkippedItem(what: "Hours already held, replaced by this file's newer figures.", count: 31)]), as: UTF8.self)
        try db.execute(sql: """
            INSERT INTO imports (kind, feed, file_path, file_size, started_at, status, records_added, records_held, skipped)
            VALUES ('feed', 'totals', '/t/HealthAutoExport-2026-50.json', 1, 1, 'finished', 6, 0, '[]'),
                   ('feed', 'totals', '/t/HealthAutoExport-2026-50.json', 1, 2, 'finished', 55, 100, ?),
                   ('feed', 'records', '/r/HealthAutoExport-2026-49.json', 1, 3, 'failed', 0, 0, '[]'),
                   ('feed', 'workouts', '/w/HealthAutoExport-2026-50.json', 1, 4, 'finished', 0, 7, '[]')
            """, arguments: [notes])
        try db.execute(sql: "UPDATE imports SET workouts_added = 1 WHERE feed = 'workouts'")
    }
    let rows = try FeedFolders.recentImports(in: database)
    #expect(rows.map(\.fileTitle) == ["Week 50", "Week 49", "Week 50", "Week 50"])
    #expect(rows.map(\.isNew) == [true, true, false, true])
    #expect(rows[0].added == "1 workout" && rows[0].heldOrReplaced == "7 workouts already had")
    #expect(rows[1].record.status == "failed" && !rows[1].superseded)
    #expect(rows[2].added == "24 hours" && rows[2].heldOrReplaced == "100 hours already had, 31 hours replaced")
    #expect(rows[3].added == "6 hours" && rows[3].heldOrReplaced == "None")
}

@Test func aQuietTotalsFeedHoldsBackTheAsOfTimeAndWarns() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func state(_ k: FeedKind, _ upTo: Double?, _ s: FeedStatus) -> FeedState {
        FeedState(kind: k, folder: URL(fileURLWithPath: "/f"), dataUpTo: upTo.map { now.addingTimeInterval(-$0) }, lastFile: nil, status: s)
    }
    // Both needed feeds fresh: as of the one further behind; Workouts going quiet doesn't count.
    var f = Freshness([state(.records, 3600, .upToDate), state(.totals, 7200, .upToDate),
                       state(.workouts, 9 * 86400, .quiet(days: 9)), state(.mind, nil, .notSetUp)])
    #expect(f.asOf == now.addingTimeInterval(-7200) && f.warning == nil)
    // The Totals automation stopped two days ago.
    f = Freshness([state(.records, 3600, .upToDate), state(.totals, 2.1 * 86400, .quiet(days: 2)),
                   state(.workouts, nil, .notSetUp), state(.mind, nil, .notSetUp)])
    #expect(f.asOf == now.addingTimeInterval(-2.1 * 86400))
    #expect(f.warning == "The Totals feed has been quiet for 2 days")
}

@Test func aLowFirstDayOfAWeeksFileIsMarked() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-firstday-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    func day(_ n: Int) -> Int64 { Merger.dayStart(1_796_000_000 + Int64(n) * 86400 + 43200) }
    try database.pool.write { db in
        let (m, _) = try FeedImporter.measure("HKQuantityTypeIdentifierStepCount", unit: "count", db)
        // The full import runs to midday on day 0; the feed has the whole of day 0 on.
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status, export_date) VALUES (1, 'export', '', 0, 0, 'finished', ?)",
                       arguments: [day(0) + 12 * 3600])
        try db.execute(sql: """
            INSERT INTO imports (id, kind, feed, file_path, file_size, started_at, status) VALUES
            (2, 'feed', 'totals', '/t/HealthAutoExport-2026-49.json', 0, 0, 'finished'),
            (3, 'feed', 'totals', '/t/HealthAutoExport-2026-50.json', 0, 0, 'finished')
            """)
        for (d, imp) in [(0, 2), (1, 2), (2, 2), (3, 3), (4, 3)] {
            try db.execute(sql: "INSERT INTO feed_totals (measure_id, hour, value, import_id) VALUES (?, ?, 100, ?)",
                           arguments: [m, day(d) + 9 * 3600, imp])
        }
        // Eight weeks of about 10,000 steps a day, then the week's days.
        for d in -56..<0 { try summary(m, day(d), 10_000 + Double(d % 7) * 300, db) }
        for (d, v) in [(0, 9_800.0), (1, 10_400), (2, 9_900), (3, 5_700), (4, 10_100)] { try summary(m, day(d), v, db) }
        // Day 3 starts the second week's file and is well below the usual range; day 0 starts the
        // first file but is in range.
        #expect(try FirstDayCheck.incompleteDays(measureID: m, db) == [Date(timeIntervalSince1970: TimeInterval(day(3)))])
        // A newer full import past day 3 clears the mark.
        try db.execute(sql: "UPDATE imports SET export_date = ? WHERE id = 1", arguments: [day(4) + 12 * 3600])
        #expect(try FirstDayCheck.incompleteDays(measureID: m, db).isEmpty)
    }
}

private func summary(_ m: Int64, _ bucket: Int64, _ sum: Double, _ db: Database) throws {
    try db.execute(sql: """
        INSERT INTO summaries (measure_id, source_id, size, bucket, min, max, sum, count, days, top_source) VALUES (?, 0, 'day', ?, 0, 0, ?, 1, 1, 0)
        """, arguments: [m, bucket, sum])
}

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

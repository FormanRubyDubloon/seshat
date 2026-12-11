import Foundation
import Testing
import GRDB
@testable import SeshatCore

/// Runs the real feed files against a copy of the real database. Only when SESHAT_REAL_FEED names
/// the database copy; the files are the arguments in SESHAT_FEED_FILES, separated by ":".
@Test func realFeedFiles() throws {
    let env = ProcessInfo.processInfo.environment
    guard let dbPath = env["SESHAT_REAL_FEED"], let files = env["SESHAT_FEED_FILES"] else { return }
    let database = try AppDatabase(url: URL(fileURLWithPath: dbPath))
    for path in files.split(separator: ":") {
        let t = Date()
        let r = try FeedImporter.importFile(URL(fileURLWithPath: String(path)), into: database)
        print("FEED \(URL(fileURLWithPath: String(path)).lastPathComponent): \(r.status) read \(r.records_read) added \(r.records_added) held \(r.records_held) in \(String(format: "%.1f", Date().timeIntervalSince(t))) s \(r.error ?? "")")
        for s in r.skippedItems { print("  note: \(s.what) \(s.count ?? 0)") }
        let rows = try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.identifier, s.name, count(*) AS n, datetime(min(r.start), 'unixepoch') AS first, datetime(max(r.start), 'unixepoch') AS last
                FROM records r JOIN measures m ON m.id = r.measure_id JOIN devices s ON s.id = r.device_id
                WHERE r.import_id = ? GROUP BY 1, 2 ORDER BY 3 DESC
                """, arguments: [r.id])
        }
        for row in rows { print("  added \(row["n"] as Int) \(row["identifier"] as String) [\(row["name"] as String)] \(row["first"] as String) … \(row["last"] as String)") }
    }
}

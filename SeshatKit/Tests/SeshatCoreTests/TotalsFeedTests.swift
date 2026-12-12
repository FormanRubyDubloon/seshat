import Foundation
import Testing
import GRDB
@testable import SeshatCore

/// A made-up totals file: steps by the hour, energy in kJ, and a summarised heart rate to ignore.
private func totalsFile(_ dir: URL, steps: [(Int, Double)], energyKJ: Double = 418.4) throws -> URL {
    func at(_ h: Int) -> String { "2026-12-07 \(String(format: "%02d", h)):00:00 +0000" }
    let body: [String: Any] = ["data": ["metrics": [
        ["name": "step_count", "units": "count", "data": steps.map { ["date": at($0.0), "qty": $0.1, "source": "Watch|Phone|WHOOP"] }],
        ["name": "active_energy", "units": "kJ", "data": [["date": at(8), "qty": energyKJ, "source": "Watch|Phone"]]],
        ["name": "heart_rate", "units": "count/min", "data": [["date": at(8), "Avg": 70, "Min": 60, "Max": 90, "source": "Watch"]]],
    ]]]
    let url = dir.appendingPathComponent("HealthAutoExport-2026-50.json")
    try JSONSerialization.data(withJSONObject: body, options: .prettyPrinted).write(to: url)
    return url
}

private func held(_ database: AppDatabase) throws -> [String: Double] {
    try database.pool.read { db in
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: """
            SELECT m.identifier, t.hour, t.value FROM feed_totals t JOIN measures m ON m.id = t.measure_id
            """).map { ("\(($0["identifier"] as String).replacingOccurrences(of: "HKQuantityTypeIdentifier", with: ""))@\($0["hour"] as Int64)", $0["value"] as Double) })
    }
}

@Test func aTotalsFileIsReadIntoHours() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-totals-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    let h8 = Int64(ExportDate.parse("2026-12-07 08:00:00 +0000")!.seconds)

    let first = try TotalsImporter.importFile(try totalsFile(dir, steps: [(8, 500), (9, 1200), (10, 40)]), into: database)
    #expect(first.status == "finished" && first.feed == "totals")
    #expect(first.records_added == 4 && first.records_held == 0)
    var h = try held(database)
    #expect(h.count == 4 && h["StepCount@\(h8)"] == 500 && h["StepCount@\(h8 + 7200)"] == 40)
    // Energy arrives in kJ and is kept in kcal; the blended source and the heart rate are left out.
    #expect(abs(h["ActiveEnergyBurned@\(h8)"]! - 100) < 1e-9)
    #expect(first.skippedItems.contains { $0.what.hasPrefix("Rows for other metrics") && $0.count == 1 })
    let devices = try database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM devices") }
    #expect(devices == 0)

    // The same file twice changes nothing.
    let again = try TotalsImporter.importFile(try totalsFile(dir, steps: [(8, 500), (9, 1200), (10, 40)]), into: database)
    #expect(again.records_added == 0 && again.records_held == 4)
    #expect(try held(database) == h)

    // Rewritten later in the day: the unfinished 10:00 hour grows, 11:00 arrives, and 9:00 is
    // corrected. The newer file's figures replace the hours held.
    let later = try TotalsImporter.importFile(try totalsFile(dir, steps: [(8, 500), (9, 1180), (10, 900), (11, 300)]), into: database)
    h = try held(database)
    #expect(h["StepCount@\(h8 + 3600)"] == 1180 && h["StepCount@\(h8 + 7200)"] == 900 && h["StepCount@\(h8 + 10800)"] == 300)
    #expect(later.records_added == 3 && later.records_held == 2)
    #expect(later.skippedItems.contains { $0.what.hasPrefix("Hours already held, replaced") && $0.count == 2 })
    let upTo = try database.pool.read { try Int64.fetchOne($0, sql: "SELECT data_up_to FROM feeds WHERE kind = 'totals'") }
    #expect(upTo == h8 + 4 * 3600)
}

@Test func theFolderWatcherImportsTotalsFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-totals-\(UUID().uuidString)")
    let folder = dir.appendingPathComponent("totals")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    try FeedFolders.setFolder(.totals, folder, in: database)
    let url = try totalsFile(folder, steps: [(8, 500)])
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: url.path)
    let out = try FeedFolders.scan(database)
    guard case .imported(let id) = out.first?.1 else { Issue.record("not imported: \(out)"); return }
    let r = try database.pool.read { try ImportRecord.fetchOne($0, key: id)! }
    #expect(r.records_added == 2)
    #expect(try FeedFolders.scan(database).isEmpty)
}

import Foundation
import Testing
import GRDB
@testable import SeshatCore

/// Small made-up files of each kind, shaped as Health Auto Export writes them.
private enum Sample {
    static func pretty(_ o: Any) throws -> Data { try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) }
    static func records(_ minutes: [Int] = [12, 47]) throws -> Data {
        try pretty(["data": ["metrics": [["name": "heart_rate", "units": "count/min",
            "data": minutes.map { ["date": "2026-12-07 08:\(String(format: "%02d", $0)):13 +0000", "Avg": 70, "Min": 70, "Max": 70, "source": "Watch"] }]]]])
    }
    static func totals(_ hours: [Int] = [7, 8, 9]) throws -> Data {
        try pretty(["data": ["metrics": [["name": "step_count", "units": "count",
            "data": hours.map { ["date": "2026-12-07 \(String(format: "%02d", $0)):00:00 +0000", "qty": 500, "source": "Watch|Phone"] }]]]])
    }
    static func daily() throws -> Data {
        try pretty(["data": ["metrics": [["name": "step_count", "units": "count",
            "data": [7, 8].map { ["date": "2026-12-0\($0) 00:00:00 +0000", "qty": 9000, "source": "Watch|Phone"] }]]]])
    }
    static func workouts() throws -> Data {
        try pretty(["data": ["workouts": [["id": "A1", "name": "Walk", "start": "2026-12-07 08:13:00 +0000", "end": "2026-12-07 09:00:00 +0000",
            "metrics": ["activeEnergy": ["qty": 200, "units": "kcal"]]]]]])
    }
    static func mind() throws -> Data {
        try pretty(["data": ["stateOfMind": [["id": "B2", "kind": "daily_mood", "start": "2026-12-10T21:43:11Z", "end": "2026-12-10T21:43:11Z", "valence": 0.4]]]])
    }
}

private func folders() throws -> (AppDatabase, [FeedKind: URL]) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-feeds-\(UUID().uuidString)")
    var out: [FeedKind: URL] = [:]
    for k in FeedKind.allCases {
        out[k] = dir.appendingPathComponent(k.rawValue)
        try FileManager.default.createDirectory(at: out[k]!, withIntermediateDirectories: true)
    }
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    for k in FeedKind.allCases { try FeedFolders.setFolder(k, out[k], in: database) }
    return (database, out)
}

/// Writes a file and dates it a minute ago, so it counts as finished arriving.
private func put(_ data: Data, _ url: URL, ago: TimeInterval = 60) throws {
    try data.write(to: url)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ago)], ofItemAtPath: url.path)
}

@Test func eachKindOfFileIsRecognisedFromItsContents() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-kinds-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func kind(_ d: Data) throws -> FileContents {
        let u = dir.appendingPathComponent(UUID().uuidString + ".json"); try d.write(to: u); return try FeedFileKind.of(u)
    }
    #expect(try kind(Sample.records()) == .kind(.records))
    #expect(try kind(Sample.totals()) == .kind(.totals))
    #expect(try kind(Sample.daily()) == .dailySummary)
    #expect(try kind(Sample.workouts()) == .kind(.workouts))
    #expect(try kind(Sample.mind()) == .kind(.mind))
    #expect(try kind(Data("not json at all".utf8)) == .unknown)
    #expect(try kind(Data(#"{"something": ["else"]}"#.utf8)) == .unknown)
    // Compact JSON too, and a records row split across the 1MB read boundary.
    #expect(try kind(JSONSerialization.data(withJSONObject: ["data": ["metrics": [["name": "x", "data": [["date": "2026-12-07 08:00:00 +0000"]]]]]])) == .kind(.totals))
    var big = #"{"data":{"metrics":[{"name":"step_count","data":["#
    let row = #"{"date":"2026-12-07 08:00:00 +0000","qty":1},"#
    while big.utf8.count < (1 << 20) - 20 { big += row }
    big += #"{"date":"2026-12-07 08:00:13 +0000","qty":1}]}]}}"#
    #expect(try kind(Data(big.utf8)) == .kind(.records))
}

@Test func aRewrittenFileIsPickedUpAndAnUnchangedOneIsNot() throws {
    let (database, folder) = try folders()
    let file = folder[.records]!.appendingPathComponent("HealthAutoExport-2026-50.json")
    try put(Sample.records([12]), file)
    let first = try FeedFolders.scan(database)
    #expect(first.count == 1)
    guard case .imported = first[0].1 else { Issue.record("not imported: \(first[0].1)"); return }

    // Unchanged: nothing to do.
    #expect(try FeedFolders.scan(database).isEmpty)
    // Only its date changes: still nothing.
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: file.path)
    #expect(try FeedFolders.scan(database).isEmpty)
    // Rewritten, as each day of the week goes on: imported again, adding only what's new.
    try put(Sample.records([12, 47]), file, ago: 20)
    let again = try FeedFolders.scan(database)
    #expect(again.count == 1)
    guard case .imported(let id) = again.first?.1 else { Issue.record("not imported again"); return }
    let r = try database.pool.read { try ImportRecord.fetchOne($0, key: id)! }
    #expect(r.records_added == 1 && r.records_held == 1 && r.feed == "records")

    // A file still being written (changed seconds ago) waits for a later look.
    try put(Sample.records([12, 47, 55]), file, ago: 1)
    #expect(try FeedFolders.scan(database).isEmpty)
}

@Test func aFileOfTheWrongKindIsRefusedAndLeftAlone() throws {
    let (database, folder) = try folders()
    let inRecords = folder[.records]!.appendingPathComponent("HealthAutoExport-2026-50.json")
    try put(Sample.totals(), inRecords)
    let daily = folder[.totals]!.appendingPathComponent("HealthAutoExport-2026-50.json")
    try put(Sample.daily(), daily)
    let stray = folder[.mind]!.appendingPathComponent("notes.json")
    try put(Data(#"{"hello": 1}"#.utf8), stray)
    let inWorkouts = folder[.workouts]!.appendingPathComponent("HealthAutoExport-2026-49.json")
    try put(Sample.workouts(), inWorkouts)

    // Keyed by folder and name: the temporary folder may come back as /private/var or /var.
    func key(_ u: URL) -> String { u.deletingLastPathComponent().lastPathComponent + "/" + u.lastPathComponent }
    let scanned = try FeedFolders.scan(database).map { (key($0.0.url), $0.1) }
    let out = Dictionary(uniqueKeysWithValues: scanned)
    guard case .refused(let a) = out[key(inRecords)] else { Issue.record("totals in records folder not refused"); return }
    #expect(a.hasPrefix("This is a totals file in the Records folder."))
    guard case .refused(let b) = out[key(daily)] else { Issue.record("daily summary not refused"); return }
    #expect(b.contains("Time Grouping to Hours"))
    guard case .refused(let c) = out[key(stray)] else { Issue.record("stray file not refused"); return }
    #expect(c == "This isn't a Health Auto Export file, so it was left alone.")
    // The right kind: imported.
    guard case .imported = out[key(inWorkouts)] else { Issue.record("workouts not imported"); return }

    // Every file is still where it was, untouched, and a refusal is listed with its reason.
    for u in [inRecords, daily, stray, inWorkouts] { #expect(FileManager.default.fileExists(atPath: u.path)) }
    let refused = try database.pool.read { try ImportRecord.fetchAll($0, sql: "SELECT * FROM imports WHERE status = 'refused'") }
    #expect(refused.count == 3 && refused.allSatisfy { $0.reason != nil && $0.feed != nil })
    // Refused once: not refused again on every look, until the file changes.
    #expect(try FeedFolders.scan(database).isEmpty)
}

/// The developer's own files from the four automations, when SESHAT_FEED_SAMPLES names the folder
/// that holds records/, totals/, workouts/ and mind/. Never part of the repository.
@Test func realFeedFilesAreEachRecognised() throws {
    guard let root = ProcessInfo.processInfo.environment["SESHAT_FEED_SAMPLES"] else { return }
    for k in FeedKind.allCases {
        let dir = URL(fileURLWithPath: root).appendingPathComponent(k.rawValue)
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name.hasSuffix(".json") {
            let t = Date()
            let found = try FeedFileKind.of(dir.appendingPathComponent(name))
            print("KIND \(k.rawValue)/\(name): \(found) in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
            #expect(found == .kind(k))
        }
    }
}

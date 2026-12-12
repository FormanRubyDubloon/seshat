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

/// Step 1 of the third brief against the developer's real files and a copy of the real database:
/// SESHAT_REAL_FEED names the database copy, SESHAT_FEED_SAMPLES the folder holding records/,
/// totals/, workouts/ and mind/, and SESHAT_FEED_WORK an empty folder to watch.
@Test func realFeedFolders() throws {
    let env = ProcessInfo.processInfo.environment
    guard let dbPath = env["SESHAT_REAL_FEED"], let samples = env["SESHAT_FEED_SAMPLES"], let work = env["SESHAT_FEED_WORK"] else { return }
    let database = try AppDatabase(url: URL(fileURLWithPath: dbPath))
    let fm = FileManager.default
    var folder: [FeedKind: URL] = [:]
    for k in FeedKind.allCases {
        folder[k] = URL(fileURLWithPath: work).appendingPathComponent(k.rawValue)
        try fm.createDirectory(at: folder[k]!, withIntermediateDirectories: true)
        try FeedFolders.setFolder(k, folder[k], in: database)
    }
    func sample(_ k: FeedKind, _ week: Int) -> URL { URL(fileURLWithPath: samples).appendingPathComponent("\(k.rawValue)/HealthAutoExport-2026-\(week).json") }
    func put(_ data: Data, _ to: URL, ago: TimeInterval = 60) throws {
        try data.write(to: to)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-ago)], ofItemAtPath: to.path)
    }
    func report(_ label: String) throws {
        let t = Date()
        let out = try FeedFolders.scan(database)
        print("SCAN \(label): \(out.count) file(s) in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
        for (c, o) in out {
            var line = "  \(c.feed.rawValue)/\(c.url.lastPathComponent): "
            switch o {
            case .imported(let id):
                let r = try database.pool.read { try ImportRecord.fetchOne($0, key: id)! }
                line += "imported, read \(r.records_read) added \(r.records_added) held \(r.records_held)"
            case .refused(let why): line += "refused: \(why)"
            case .waiting: line += "right kind, waiting for its importer"
            case .failed(let e): line += "failed: \(e)"
            }
            print(line)
        }
    }
    let week50 = folder[.records]!.appendingPathComponent("HealthAutoExport-2026-50.json")
    // An earlier copy of this week's file: the real one with its last metric taken out.
    var json = try JSONSerialization.jsonObject(with: Data(contentsOf: sample(.records, 50))) as! [String: Any]
    var body = json["data"] as! [String: Any]
    var metrics = body["metrics"] as! [[String: Any]]
    let dropped = metrics.removeLast()["name"] as! String
    body["metrics"] = metrics; json["data"] = body
    try put(try JSONSerialization.data(withJSONObject: json), week50, ago: 120)
    try put(try Data(contentsOf: sample(.records, 49)), folder[.records]!.appendingPathComponent("HealthAutoExport-2026-49.json"), ago: 180)
    for k in [FeedKind.totals, .workouts, .mind] {
        for w in [49, 50] { try put(try Data(contentsOf: sample(k, w)), folder[k]!.appendingPathComponent("HealthAutoExport-2026-\(w).json")) }
    }
    try report("first look (week 50 without \(dropped))")
    try report("nothing changed")
    try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-30)], ofItemAtPath: week50.path)
    try report("week 50 touched, contents the same")
    try put(try Data(contentsOf: sample(.records, 50)), week50, ago: 20)
    try report("week 50 rewritten with \(dropped)")
    try put(try Data(contentsOf: sample(.totals, 50)), folder[.records]!.appendingPathComponent("HealthAutoExport-2026-51.json"), ago: 20)
    try report("a totals file in the records folder")
    try put(try Data(contentsOf: sample(.records, 50)), week50, ago: 1)
    try report("a file changed a second ago")
}

/// Step 2 of the third brief against the developer's real totals files and a copy of the real
/// database (SESHAT_REAL_FEED, SESHAT_FEED_SAMPLES, SESHAT_FEED_WORK as for `realFeedFolders`).
/// Prints counts and day sums only to the console.
@Test func realTotalsFiles() throws {
    let env = ProcessInfo.processInfo.environment
    guard let dbPath = env["SESHAT_REAL_FEED"], let samples = env["SESHAT_FEED_SAMPLES"], let work = env["SESHAT_FEED_WORK"] else { return }
    let database = try AppDatabase(url: URL(fileURLWithPath: dbPath))
    let fm = FileManager.default
    let folder = URL(fileURLWithPath: work).appendingPathComponent("totals")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for k in FeedKind.allCases { try FeedFolders.setFolder(k, k == .totals ? folder : nil, in: database) }
    func put(_ data: Data, _ name: String, ago: TimeInterval) throws {
        let to = folder.appendingPathComponent(name)
        try data.write(to: to)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-ago)], ofItemAtPath: to.path)
    }
    func look(_ label: String) throws {
        let t = Date()
        let out = try FeedFolders.scan(database)
        print("SCAN \(label): \(out.count) file(s) in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
        for (c, o) in out {
            guard case .imported(let id) = o else { print("  \(c.url.lastPathComponent): \(o)"); continue }
            let r = try database.pool.read { try ImportRecord.fetchOne($0, key: id)! }
            print("  \(c.url.lastPathComponent): \(r.status) read \(r.records_read) stored \(r.records_added) unchanged \(r.records_held) \(r.error ?? "")")
            for s in r.skippedItems { print("    note: \(s.what) \(s.count ?? 0)") }
        }
        let rows = try database.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT replace(m.identifier, 'HKQuantityTypeIdentifier', '') AS id, m.unit, count(*) AS n,
                  datetime(min(t.hour), 'unixepoch') AS first, datetime(max(t.hour), 'unixepoch') AS last
                FROM feed_totals t JOIN measures m ON m.id = t.measure_id GROUP BY 1 ORDER BY 1
                """)
        }
        for r in rows { print("  held \(r["id"] as String) [\(r["unit"] as String? ?? "")]: \(r["n"] as Int) hours, \(r["first"] as String) … \(r["last"] as String)") }
    }
    func src(_ w: Int) -> URL { URL(fileURLWithPath: samples).appendingPathComponent("totals/HealthAutoExport-2026-\(w).json") }
    // Week 50 as it stood a day earlier: the real file without its last day's hours.
    let full = try Data(contentsOf: src(50))
    var json = try JSONSerialization.jsonObject(with: full) as! [String: Any]
    var body = json["data"] as! [String: Any]
    let metrics = body["metrics"] as! [[String: Any]]
    let lastDay = metrics.flatMap { ($0["data"] as? [[String: Any]] ?? []).compactMap { $0["date"] as? String } }.max()!.prefix(10)
    body["metrics"] = metrics.map { m -> [String: Any] in
        var m = m
        m["data"] = (m["data"] as? [[String: Any]] ?? []).filter { !(($0["date"] as? String) ?? "").hasPrefix(lastDay) }
        return m
    }
    json["data"] = body
    try put(try Data(contentsOf: src(49)), "HealthAutoExport-2026-49.json", ago: 300)
    try put(try JSONSerialization.data(withJSONObject: json), "HealthAutoExport-2026-50.json", ago: 200)
    try look("week 49, and week 50 without \(lastDay)")
    try look("nothing changed")
    try put(full, "HealthAutoExport-2026-50.json", ago: 100)
    try look("week 50 rewritten with \(lastDay)")
    // The same contents again, as a retry would read them: nothing changes.
    let before = try database.pool.read { try Row.fetchAll($0, sql: "SELECT measure_id, hour, value FROM feed_totals ORDER BY 1, 2") }
    let r = try TotalsImporter.importFile(folder.appendingPathComponent("HealthAutoExport-2026-50.json"), into: database)
    let after = try database.pool.read { try Row.fetchAll($0, sql: "SELECT measure_id, hour, value FROM feed_totals ORDER BY 1, 2") }
    print("SAME FILE AGAIN: stored \(r.records_added) unchanged \(r.records_held); table the same: \(before == after)")
    #expect(r.records_added == 0 && before == after)
}

/// Step 3 of the third brief on a copy of the real database: the eight running totals' days from
/// the app's own merge against the Totals feed's hours, the hours the feed leaves out, and steps
/// for each day with the join where it is and moved back to SESHAT_JOIN_AT ("2026-12-04 15:19:07").
@Test func realTotalsJoin() throws {
    let env = ProcessInfo.processInfo.environment
    guard let dbPath = env["SESHAT_REAL_FEED"], let samples = env["SESHAT_FEED_SAMPLES"] else { return }
    let database = try AppDatabase(url: URL(fileURLWithPath: dbPath))
    let days = (1...11).map { String(format: "2026-12-%02d", $0) }
    let realJoin = try database.pool.read { try FeedJoin.joinPoint($0)! }
    // Before the feed: each metric's own merge by day, and by hour for the gap check.
    var own: [String: [String: Double]] = [:]
    var ownHours: [String: [Int64: Double]] = [:]
    try database.pool.read { db in
        for id in TotalsImporter.identifiers.sorted() {
            let short = id.replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
            for d in days { own[short, default: [:]][d] = try MergeCheck.value(identifier: id, dayStart: Merger.dayStart(key: d)!, db) }
            guard let mid = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [id]) else { continue }
            for r in try Row.fetchAll(db, sql: "SELECT bucket, sum FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'hour' AND bucket >= ? AND bucket < ?",
                                      arguments: [mid, Merger.dayStart(key: "2026-11-30")!, realJoin]) {
                ownHours[short, default: [:]][r["bucket"]] = r["sum"]
            }
        }
    }
    for w in [49, 50] {
        try TotalsImporter.importFile(URL(fileURLWithPath: samples).appendingPathComponent("totals/HealthAutoExport-2026-\(w).json"), into: database)
    }
    func report(_ label: String) throws {
        let join = try database.pool.read { try FeedJoin.joinHour($0) }
        print("JOIN \(label): join hour \(join.map { Date(timeIntervalSince1970: TimeInterval($0)) }?.description ?? "none")")
        try database.pool.read { db in
            for d in days {
                let v = try MergeCheck.value(identifier: "HKQuantityTypeIdentifierStepCount", dayStart: Merger.dayStart(key: d)!, db)
                print("  steps \(d): \(v.map { String(Int($0.rounded())) } ?? "-")")
            }
            // Step 7: first days of a week's file marked "may be incomplete", for all eight.
            for id in TotalsImporter.identifiers.sorted() {
                guard let mid = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [id]) else { continue }
                let marked = try FirstDayCheck.incompleteDays(measureID: mid, db).map { $0.formatted(.iso8601.year().month().day()) }
                print("  may be incomplete, \(id.replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")): \(marked)")
            }
        }
    }
    try report("at the real join")
    // Feed days against the app's own merge, for every metric, with the hours each side has alone.
    try database.pool.read { db in
        for id in TotalsImporter.identifiers.sorted() {
            let short = id.replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
            guard let mid = try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [id]) else { continue }
            var feedHours: [Int64: Double] = [:]
            for r in try Row.fetchAll(db, sql: "SELECT hour, value FROM feed_totals WHERE measure_id = ? AND hour < ?", arguments: [mid, realJoin - 3600]) {
                feedHours[r["hour"]] = r["value"]
            }
            var line = "FEEDvOWN \(short):"
            for d in days.prefix(9) {
                let a = Merger.dayStart(key: d)!, b = Merger.dayEnd(a)
                let f = feedHours.filter { $0.key >= a && $0.key < b }.values.reduce(0, +)
                let o = own[short]?[d] ?? 0
                line += " \(d.suffix(2)): \(String(format: "%.0f", f))/\(String(format: "%.0f", o))"
            }
            print(line)
            let mine = ownHours[short] ?? [:]
            let onlyOwn = mine.filter { $0.key < realJoin - 3600 && feedHours[$0.key] == nil && $0.value > 0 }
            let onlyFeed = feedHours.filter { mine[$0.key] == nil }
            print("  hours only in own merge: \(onlyOwn.count), summing \(String(format: "%.1f", onlyOwn.values.reduce(0, +))); largest \(String(format: "%.1f", onlyOwn.values.max() ?? 0)); hours only in feed: \(onlyFeed.count), summing \(String(format: "%.1f", onlyFeed.values.reduce(0, +)))")
        }
    }
    if let moved = env["SESHAT_JOIN_AT"], let t = ExportDate.parse(moved + " +0000") {
        try database.pool.write { db in
            try db.execute(sql: "UPDATE imports SET export_date = ? WHERE id = (SELECT max(id) FROM imports WHERE kind = 'export')", arguments: [t.seconds])
            try FeedJoin.refresh(db)
        }
        try report("moved to \(moved)")
        let detail = try MergeCheck.records(identifier: "HKQuantityTypeIdentifierStepCount", day: "2026-12-04", in: database)
        let counted = Dictionary(grouping: detail, by: \.source).mapValues { $0.reduce(0) { $0 + $1.counted } }
        print("  4 Dec detail, counted by source: \(counted.mapValues { Int($0.rounded()) })")
    }
}

/// Step 5 of the third brief: the developer's real Workouts and State of Mind files against a copy
/// of the real database (SESHAT_REAL_FEED, SESHAT_FEED_SAMPLES). Prints counts only.
@Test func realWorkoutsAndMind() throws {
    let env = ProcessInfo.processInfo.environment
    guard let dbPath = env["SESHAT_REAL_FEED"], let samples = env["SESHAT_FEED_SAMPLES"] else { return }
    let database = try AppDatabase(url: URL(fileURLWithPath: dbPath))
    let before = try database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM workouts")! }
    for round in 1...2 {
        for w in [49, 50] {
            let r = try WorkoutsImporter.importFile(URL(fileURLWithPath: samples).appendingPathComponent("workouts/HealthAutoExport-2026-\(w).json"), into: database)
            print("WORKOUTS round \(round) week \(w): \(r.status) read \(r.records_read) added \(r.workouts_added) held \(r.records_held) routes \(r.routes_added) \(r.error ?? "")")
            for s in r.skippedItems { print("  note: \(s.what) \(s.count ?? 0)") }
        }
    }
    try database.pool.read { db in
        let after = try Int.fetchOne(db, sql: "SELECT count(*) FROM workouts")!
        print("WORKOUTS held before \(before), after \(after)")
        for r in try Row.fetchAll(db, sql: """
            SELECT replace(w.activity_type, 'HKWorkoutActivityType', '') AS t, trim(d.name) AS d, datetime(w.start, 'unixepoch') AS s, w.origin,
                   w.hae_id IS NOT NULL AS has_id, w.route_file IS NOT NULL AS route
            FROM workouts w JOIN devices d ON d.id = w.device_id WHERE w.start >= strftime('%s', '2026-11-30') ORDER BY w.start, d.name
            """) {
            print("  \(r["s"] as String) \(r["t"] as String) [\(r["d"] as String)] \(r["origin"] as String) id:\(r["has_id"] as Bool) route:\(r["route"] as Bool)")
        }
    }
    for round in 1...2 {
        for w in [49, 50] {
            let r = try MindImporter.importFile(URL(fileURLWithPath: samples).appendingPathComponent("mind/HealthAutoExport-2026-\(w).json"), into: database)
            print("MIND round \(round) week \(w): \(r.status) read \(r.records_read) added \(r.records_added) held \(r.records_held) \(r.error ?? "")")
        }
    }
    let mood = try MeasureListItem.all(in: database).first { $0.identifier == MindImporter.identifier }
    print("MOOD listed: \(mood.map { "\($0.name) in \($0.group)" } ?? "no")")
}

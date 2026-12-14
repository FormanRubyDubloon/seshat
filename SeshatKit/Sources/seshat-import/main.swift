import Foundation
import GRDB
import SeshatCore

// Command-line import, for timing the import on real data without the app.
//
//   swift run -c release seshat-import <export.zip or folder> [--db path] [--fresh] [--resume] [--cancel-after seconds]

var args = Array(CommandLine.arguments.dropFirst())
guard let input = args.first else {
    print("usage: seshat-import <export.zip|folder> [--db path] [--fresh] [--resume] [--cancel-after seconds]")
    exit(2)
}
var dbURL = try AppDatabase.defaultURL()
if let i = args.firstIndex(of: "--db"), i + 1 < args.count { dbURL = URL(fileURLWithPath: args[i + 1]) }
if args.contains("--fresh") {
    for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dbURL.path + suffix) }
}

let database = try AppDatabase(url: dbURL)

// `seshat-import merge [--db path]`: re-merge and print the days worth checking.
if input == "merge" {
    let devices = try Devices.all(in: database)
    print("The one order:")
    for p in try SourceOrder.order(in: database) {
        print("  \(p.position + 1). \(p.name) [\(p.kind)] \(p.deviceCount) device\(p.deviceCount == 1 ? "" : "s"), \(p.recordCount) records\(p.used ? "" : " (not used)")")
        if !p.isApp {
            for d in devices where d.sourceID == p.sourceID {
                print("       \(d.position + 1). \(d.name.trimmingCharacters(in: .whitespaces)) \(d.recordCount) records\(d.used ? "" : " (not used)")")
            }
        }
    }
    var t = Date()
    try database.pool.write { db in try Merger.mergeAll(db) }
    print("Merged every metric in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
    if args.contains("--summaries") {
        t = Date()
        try database.pool.write { db in try Summaries.buildAll(db) }
        print("Rebuilt every chart summary in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
    }
    for m in MergedMeasure.allCases {
        print(m.title)
        for d in try MergeCheck.suggestedDays(identifier: m.rawValue, in: database) {
            print("  \(d.day): \(String(format: "%.1f", d.value)) from \(d.sources) sources")
        }
        for c in try MergeCheck.days(m, in: database) {
            var line = "  check \(c.day): Apple \(c.appleValue), here \(c.appValue.map { String(format: "%.2f", $0) } ?? "-") \(c.isMatch(m) ? "match" : "NO MATCH")"
            if m.kind == .readings, Merger.readingsRule != .keepAll, let start = Merger.dayStart(key: c.day),
               let all = try database.pool.read({ try MergeCheck.averageKeepingEveryReading(m, dayStart: start, $0) }) {
                let alt = CheckDay(day: c.day, appValue: all, appleValue: c.appleValue)
                line += String(format: "; keeping every reading %.2f %@", all, alt.isMatch(m) ? "match" : "NO MATCH")
            }
            print(line)
        }
    }
    exit(0)
}
// `seshat-import use <source name> <merged|separate|leftOut> <metric identifier>... [--db path]`:
// sets how a source takes part in each metric, as Settings › Separate Sources does, then re-merges them.
if input == "use" {
    let rest = args.dropFirst().filter { !$0.hasPrefix("--") && $0 != dbURL.path }
    guard rest.count >= 3, let use = KeptApart.Use(rawValue: rest[rest.startIndex + 1]) else {
        print("usage: seshat-import use <source name> <merged|separate|leftOut> <metric identifier>... [--db path]"); exit(2)
    }
    let sourceName = rest[rest.startIndex]
    guard let source = try SourceOrder.order(in: database).first(where: { $0.name == sourceName }) else { print("No source \(sourceName)"); exit(1) }
    var touched: Set<Int64> = []
    for identifier in rest.dropFirst(2) {
        guard let id = try database.pool.read({ try Int64.fetchOne($0, sql: "SELECT id FROM measures WHERE identifier = ? AND parent_id IS NULL", arguments: [identifier]) }) else {
            print("No metric \(identifier)"); exit(1)
        }
        touched.formUnion(try KeptApart.setUse(use, measureID: id, sourceID: source.sourceID, in: database))
        print("\(sourceName) \(use.rawValue) in \(identifier)")
    }
    let t = Date()
    try Remerger.run(database, only: touched)
    print("Re-merged \(touched.count) metrics in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
    exit(0)
}
// `seshat-import review [--db path] [--pending] [--apply]`: the sources check's suggestions,
// timed. --pending shows only those not yet confirmed; --apply accepts them as the sheet would
// with nothing changed (the main source kept, names as suggested) and re-merges.
if input == "review" {
    let t = Date()
    let pendingOnly = args.contains("--pending") || args.contains("--apply")
    let rows = pendingOnly ? try SourceReview.pending(in: database) : try SourceReview.all(in: database)
    print("Checked in \(String(format: "%.2f", Date().timeIntervalSince(t))) s; \(rows.count) rows")
    for r in rows {
        let name = r.suggestedName.map { " as \"\($0)\"" } ?? ""
        let rival = r.rival.map { " (or keep it instead of \($0))" } ?? ""
        print("\(r.metric) · \(r.source): \(r.current.rawValue) -> \(r.suggested.rawValue)\(name)\(rival)\(r.needsChoice ? " [choose]" : "")")
        print("    \(r.reason)")
    }
    if args.contains("--apply") {
        let touched = try SourceReview.apply(rows.map { ($0, $0.suggested, $0.suggestedName) }, in: database)
        let t2 = Date()
        try Remerger.run(database, only: touched)
        print("Applied; re-merged \(touched.count) metrics in \(String(format: "%.1f", Date().timeIntervalSince(t2))) s")
    }
    exit(0)
}
// `seshat-import use <source name> <merged|separate|leftOut> <metric identifier>... [--db path]`:
// sets how a source takes part in each metric, as Settings › Separate Sources does, then re-merges them.
if input == "use" {
    let rest = args.dropFirst().filter { !$0.hasPrefix("--") && $0 != dbURL.path }
    guard rest.count >= 3, let use = KeptApart.Use(rawValue: rest[rest.startIndex + 1]) else {
        print("usage: seshat-import use <source name> <merged|separate|leftOut> <metric identifier>... [--db path]"); exit(2)
    }
    let sourceName = rest[rest.startIndex]
    guard let source = try SourceOrder.order(in: database).first(where: { $0.name == sourceName }) else { print("No source \(sourceName)"); exit(1) }
    var touched: Set<Int64> = []
    for identifier in rest.dropFirst(2) {
        guard let id = try database.pool.read({ try Int64.fetchOne($0, sql: "SELECT id FROM measures WHERE identifier = ? AND parent_id IS NULL", arguments: [identifier]) }) else {
            print("No metric \(identifier)"); exit(1)
        }
        touched.formUnion(try KeptApart.setUse(use, measureID: id, sourceID: source.sourceID, in: database))
        print("\(sourceName) \(use.rawValue) in \(identifier)")
    }
    let t = Date()
    try Remerger.run(database, only: touched)
    print("Re-merged \(touched.count) metrics in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
    exit(0)
}
// `seshat-import review [--db path]`: the sources check's suggestions for every metric, timed.
if input == "review" {
    let t = Date()
    let rows = try SourceReview.all(in: database)
    print("Checked in \(String(format: "%.2f", Date().timeIntervalSince(t))) s; \(try SourceReview.pending(in: database).count) pending")
    for r in rows {
        let name = r.suggestedName.map { " as \"\($0)\"" } ?? ""
        let rival = r.rival.map { " (or keep it instead of \($0))" } ?? ""
        print("\(r.metric) · \(r.source): \(r.current.rawValue) -> \(r.suggested.rawValue)\(name)\(rival)\(r.needsChoice ? " [choose]" : "")")
        print("    \(r.reason)")
    }
    exit(0)
}
// `seshat-import sources [--db path]`: each source's kind, what is kept apart or left out, and what
// each source gives per metric, timed.
if input == "sources" {
    for p in try SourceOrder.order(in: database) { print("  \(p.position + 1). \(p.name) [\(p.kind)]") }
    let t = Date()
    let profiles = try SourceProfiles.all(in: database)
    print("Profiled every metric in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
    let list = try MeasureListItem.all(in: database)
    for m in try KeptApart.overview(in: database) {
        let item = list.first { $0.id == m.metricID }
        print("\(m.name) [\(m.mergeKind.rawValue)] kinds: \(m.kinds.map(\.rawValue).joined(separator: ", "))")
        for s in m.sources {
            let p = profiles[m.metricID]?[s.sourceID]
            let provides = p.map { SourceProfiles.provides($0, mergeKind: m.mergeKind, isSleep: item?.isSleep ?? false, isCategory: item?.kind == .category) } ?? "-"
            print("  \(s.sourceName) [\(s.kind)] \(s.use.rawValue): \(provides)")
            if let p, m.mergeKind == .total, let w = SourceProfiles.longRecordWarning(p, source: s.sourceName, metric: m.name) { print("    ! \(w)") }
            if let p, let e = SourceProfiles.extrasText(p) { print("    extras: \(e)") }
        }
    }
    exit(0)
}
// `seshat-import remerge [--db path]`: the app's background re-merge, metric by metric, timed.
if input == "remerge" {
    // `--device <id>`: only the metrics that device records, as the Sources tab does.
    var only: Set<Int64>?
    if let i = args.firstIndex(of: "--device"), i + 1 < args.count, let d = Int64(args[i + 1]) {
        only = try SourceEditing.setUsed(device: d, true, in: database)
    }
    let t = Date()
    var last = Date()
    var slowest: [(Double, Int64)] = []
    try Remerger.run(database, only: only, onMerged: { id, p in
        slowest.append((Date().timeIntervalSince(last), id)); last = Date()
        if p.done == p.total { print("Re-merged \(p.total) metrics") }
    })
    print("Whole re-merge in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
    let names = try database.pool.read { db in
        Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, name FROM measures").map { ($0[0] as Int64, $0[1] as String) })
    }
    print("Longest single writes:")
    for (s, id) in slowest.sorted(by: { $0.0 > $1.0 }).prefix(5) { print("  \(names[id] ?? "?"): \(String(format: "%.2f", s)) s") }
    let first = try database.pool.read { try Remerger.queue($0) }.prefix(8).map { names[$0] ?? "?" }
    print("First in the queue: \(first.joined(separator: ", "))")
    exit(0)
}
// `seshat-import checks [--db path]`: the checks against Apple Health, as merged now, without merging.
if input == "checks" {
    for m in MergedMeasure.allCases {
        for c in try MergeCheck.days(m, in: database) {
            print("\(m.title) \(c.day): Apple \(c.appleValue), here \(c.appValue.map { String(format: "%.2f", $0) } ?? "-") \(c.isMatch(m) ? "match" : "NO MATCH")")
        }
    }
    exit(0)
}
// `seshat-import devices [--db path]`: every device, its kind and the evidence for it.
if input == "devices" {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    for d in try Devices.all(in: database) {
        print("\(d.id)\t\(d.name.trimmingCharacters(in: .whitespaces))\t\(d.kind.title)\t\(d.recordCount)\t\(d.first.map(f.string) ?? "-")\t\(d.last.map(f.string) ?? "-")\t\(d.reason)")
    }
    exit(0)
}
// `seshat-import summarize [--db path]`: rebuild chart summaries and time a few chart reads.
if input == "summarize" {
    var t = Date()
    try database.pool.write { db in try Summaries.buildAll(db) }
    print("Summaries built in \(String(format: "%.2f", Date().timeIntervalSince(t))) s")
    let rows = try database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM summaries") ?? 0 }
    print("  \(rows) summary rows")
    if let hr = try MeasureListItem.find(identifier: "HKQuantityTypeIdentifierHeartRate", in: database) {
        try database.pool.read { db in
            guard let (a, b) = try ChartData.extent(measureID: hr.id, in: db) else { return }
            for res in [ChartResolution.summary(.month), .summary(.week), .summary(.day), .summary(.hour), .raw] {
                let span: TimeInterval = switch res { case .raw: 86400; case .summary(.hour): 30 * 86400; case .summary(.day): 365 * 86400; default: b.timeIntervalSince(a) }
                t = Date()
                let pts = try ChartData.points(hr, sourceID: 0, resolution: res, from: b.addingTimeInterval(-span), to: b, in: db)
                print("  heart rate \(res) over \(Int(span / 86400)) days: \(pts.count) points in \(String(format: "%.1f", Date().timeIntervalSince(t) * 1000)) ms")
            }
            t = Date()
            let s = try MeasureStats.load(hr, from: b.addingTimeInterval(-90 * 86400), to: b, in: db)
            print("  stats in \(String(format: "%.1f", Date().timeIntervalSince(t) * 1000)) ms: avg \(s.average ?? 0), usual \(s.usualLow ?? 0)-\(s.usualHigh ?? 0), trend \(s.trendPerMonth ?? 0)/month, latest \(s.latest.map { "\($0.value)" } ?? "-")")
        }
    }
    exit(0)
}
let importer = HealthImporter(database: database)
// `--background-merge`: as the app does it, the import ends without merging, then `Remerger` runs.
let backgroundMerge = args.contains("--background-merge")
importer.mergesAtEnd = !backgroundMerge
let started = Date()

let ticker = DispatchSource.makeTimerSource(queue: .global())
ticker.schedule(deadline: .now() + 2, repeating: 2)
ticker.setEventHandler {
    let s = importer.progress.snapshot
    let stages = ImportStage.allCases.map { "\($0)=\(s.stages[$0]!.rawValue)" }.joined(separator: " ")
    print(String(format: "%5.0fs %5.1f%%  read %d  added %d  held %d  measures %d  sources %d  routes %d/%d  year %@  [%@]",
                 Date().timeIntervalSince(started), s.fraction * 100, s.recordsRead, s.recordsAdded, s.recordsHeld,
                 s.measuresFound, s.sourcesFound, s.routesDone, s.routesTotal, s.currentYear.map(String.init) ?? "-", stages))
}
ticker.resume()
if let i = args.firstIndex(of: "--cancel-after"), i + 1 < args.count, let secs = Double(args[i + 1]) {
    DispatchQueue.global().asyncAfter(deadline: .now() + secs) {
        print("Cancelling")
        importer.progress.cancel()
    }
}

do {
    var resumeID: Int64?
    if args.contains("--resume"), let row = try HealthImporter.interruptedImport(in: database) {
        print("Carrying on import \(row.id) from record \(row.checkpoint)")
        resumeID = row.id
    }
    let result = try importer.run(url: URL(fileURLWithPath: input), resuming: resumeID)
    ticker.cancel()
    print("""
    Finished in \(String(format: "%.1f", Date().timeIntervalSince(started))) s
      records read \(result.records_read), added \(result.records_added), already held \(result.records_held)
      workouts added \(result.workouts_added), routes added \(result.routes_added), ECGs added \(result.ecgs_added)
      skipped: \(result.skippedItems.map { $0.what + ($0.count.map { " (\($0))" } ?? "") })
      database \(dbURL.path)
    """)
    if backgroundMerge {
        let t = Date()
        try Remerger.run(database)
        print("Then the background re-merge in \(String(format: "%.1f", Date().timeIntervalSince(t))) s")
    }
} catch is CancellationError {
    ticker.cancel()
    print("Cancelled; removed this import in \(String(format: "%.1f", Date().timeIntervalSince(started))) s total")
} catch {
    ticker.cancel()
    print("Import failed: \(error.localizedDescription)")
    exit(1)
}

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
        // Devices.refresh sorts devices by their hardware, which these records lack; keep the test's kinds
        // and build the sources from them.
        for r in rows { try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [r.kind, r.source]) }
        try SourceOrder.build(db)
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
    let order = try SourceOrder.order(in: database)
    #expect(order.map(\.name) == ["Apple Watch", "iPhone"])
    try SourceOrder.setOrder(order.reversed(), in: database)
    let reversed = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(abs((reversed ?? 0) - 1150) < 1e-6)

    // Leave the phone out altogether.
    var unused = try SourceOrder.order(in: database)
    unused[0].used = false
    try SourceOrder.setOrder(unused, in: database)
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

@Test func devicesOfOneTypeBecomeOneSourceNewestFirst() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Old phone", "phone", day - 400 * 86400, day - 400 * 86400 + 900, 10),
        ("New phone", "phone", day + 3600, day + 4500, 200),
        ("Watch", "watch", day + 7200, day + 8100, 100),
        ("Band", "app", day + 3600, day + 4500, 999),
        ("Diary", "app", day + 3600, day + 3600, 1),
    ])
    let order = try SourceOrder.order(in: database)
    // Watches, then phones, apps from other wearables (none by name here), then other apps; most recent first.
    #expect(order.map(\.name) == ["Apple Watch", "iPhone", "Band", "Diary"])
    #expect(order[1].deviceCount == 2 && !order[1].isApp)
    let flat = try database.pool.read { db in try SourceOrder.flatOrder(db) }
    let names = try database.pool.read { db in try flat.map { try String.fetchOne(db, sql: "SELECT name FROM devices WHERE id = ?", arguments: [$0])! } }
    #expect(names == ["Watch", "New phone", "Old phone", "Band", "Diary"])
    // The phone outranks the band in the quarter hour they share.
    let total = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(total == 300)
}

@Test func mergeTakesTheOrderAsAList() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch", "watch", day + 3600, day + 4500, 100),
        ("Band", "app", day + 3600, day + 4500, 999),
    ])
    let band = try database.pool.read { try Int64.fetchOne($0, sql: "SELECT id FROM devices WHERE name = 'Band'")! }
    try database.pool.write { db in try Merger.merge(.steps, order: [band], db) }
    #expect(try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) } == 999)
}

@Test func aNewDeviceJoinsItsTypeAtTheTop() throws {
    let database = try db()
    try seed(database, .steps, [("Watch", "watch", day + 3600, day + 4500, 100), ("Band", "app", day, day + 900, 5)])
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO devices (name, kind) VALUES ('Second watch', 'watch'), ('Scale', 'app')")
        try SourceOrder.ensureSources(db)
    }
    let order = try SourceOrder.order(in: database)
    #expect(order.map(\.name) == ["Apple Watch", "Band", "Scale"])
    let watches = try Devices.all(in: database).filter { $0.sourceID == order[0].sourceID }.sorted { $0.position < $1.position }
    #expect(watches.map(\.name) == ["Second watch", "Watch"])
    #expect(try database.pool.read { try Bool.fetchOne($0, sql: "SELECT is_new FROM devices WHERE name = 'Second watch'") } == true)
}

@Test func thePrototypesStepsOrderIsTheStartingOrder() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch", "watch", day + 3600, day + 4500, 100),
        ("Phone", "phone", day + 3600, day + 4500, 200),
        ("WHOOP", "app", day + 3600, day + 4500, 300),
        ("Diary", "app", day + 3600, day + 3600, 1),
    ])
    try database.pool.write { db in
        // As the prototype held it: one order for steps, by device, the band below the phone and unticked.
        try db.execute(sql: "CREATE TABLE priorities (measure_id INTEGER, source_id INTEGER, position INTEGER, used INTEGER)")
        let ids = Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT name, id FROM devices").map { ($0[0] as String, $0[1] as Int64) })
        for (i, (name, used)) in [("Watch", 1), ("Phone", 1), ("WHOOP", 0)].enumerated() {
            try db.execute(sql: "INSERT INTO priorities VALUES ((SELECT id FROM measures), ?, ?, ?)", arguments: [ids[name]!, i, used])
        }
        try db.execute(sql: "INSERT INTO boards (id, name, position, source_id) VALUES (1, 'Overview', 0, ?)", arguments: [ids["Phone"]!])
        try SourceOrder.moveFromPrototype(db)
    }
    let order = try SourceOrder.order(in: database)
    // The steps order is kept; the diary, not in it, comes after.
    #expect(order.map(\.name) == ["Apple Watch", "iPhone", "WHOOP", "Diary"])
    let whoop = try Devices.all(in: database).first { $0.name == "WHOOP" }!
    #expect(whoop.used == false)
    let board = try database.pool.read { try Int64.fetchOne($0, sql: "SELECT source_id FROM boards WHERE id = 1") }
    #expect(board == order[1].sourceID)
}

/// Records with any value (text for categories), for metrics other than steps.
private func seedValues(_ database: AppDatabase, _ measure: MergedMeasure, kind: String,
                        _ rows: [(source: String, kind: String, start: Int64, end: Int64, value: DatabaseValueConvertible)]) throws {
    try database.pool.write { db in
        try db.execute(sql: "INSERT OR IGNORE INTO measures (identifier, name, group_name, kind) VALUES (?, 'x', 'x', ?)", arguments: [measure.rawValue, kind])
        try db.execute(sql: "INSERT OR IGNORE INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        for r in rows {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, ?)", arguments: [r.source, r.kind])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [measure.rawValue, r.source, r.start, r.end, r.value])
        }
        try Devices.refresh(db)
        for r in rows { try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [r.kind, r.source]) }
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
}

@Test func everyMetricHasAKind() {
    #expect(MergeKind.of("HKQuantityTypeIdentifierStepCount") == .total)
    #expect(MergeKind.of("HKQuantityTypeIdentifierActiveEnergyBurned") == .total)
    #expect(MergeKind.of("HKQuantityTypeIdentifierTimeInDaylight") == .total)
    #expect(MergeKind.of("HKCategoryTypeIdentifierSleepAnalysis") == .stretch)
    #expect(MergeKind.of("HKCategoryTypeIdentifierMindfulSession") == .stretch)
    #expect(MergeKind.of("HKQuantityTypeIdentifierRestingHeartRate") == .daily)
    #expect(MergeKind.of("HKQuantityTypeIdentifierHeartRate") == .readings)
    #expect(MergeKind.of("HKQuantityTypeIdentifierSomethingNew") == .readings)
}

@Test func readingsKeepEveryReadingFromEveryUsedSource() throws {
    let database = try db()
    try seedValues(database, .heartRate, kind: "reading", [
        ("Watch", "watch", day + 3600, day + 3600, 60),
        ("Band", "app", day + 3630, day + 3630, 90),      // same minute as the watch: kept too, as in Apple Health
        ("Band", "app", day + 7200, day + 7200, 80),
    ])
    #expect(try database.pool.read { try MergeCheck.value(.heartRate, dayStart: day, $0) } == 230.0 / 3)
    #expect(try database.pool.read { try MergeCheck.averageKeepingEveryReading(.heartRate, dayStart: day, $0) } == 230.0 / 3)
}

@Test func sleepTimeGoesToTheHighestSourceWithItsStages() throws {
    let database = try db()
    let night = day - 2 * 3600   // 22:00 the evening before
    try seedValues(database, .sleep, kind: "category", [
        // The watch: 23:00-03:00, deep, awake, then core.
        ("Watch", "watch", night + 3600, night + 3 * 3600, "HKCategoryValueSleepAnalysisAsleepDeep"),
        ("Watch", "watch", night + 3 * 3600, night + 4 * 3600, "HKCategoryValueSleepAnalysisAwake"),
        ("Watch", "watch", night + 4 * 3600, night + 5 * 3600, "HKCategoryValueSleepAnalysisAsleepCore"),
        // The band says asleep 22:00-06:00, no stages: it fills only what the watch leaves.
        ("Band", "app", night, night + 8 * 3600, "HKCategoryValueSleepAnalysisAsleepUnspecified"),
        // In bed is merged apart, so the phone's time in bed takes nothing from either.
        ("Phone", "phone", night, night + 9 * 3600, "HKCategoryValueSleepAnalysisInBed"),
    ])
    // Asleep: watch 2 h deep + 1 h core; the band fills 1 h before, the watch's awake hour (awake is
    // merged apart from asleep, as Apple Health does), and 3 h after: 8 h.
    #expect(try database.pool.read { try MergeCheck.value(.sleep, dayStart: day, $0) } == 8 * 60)
    let stages = try database.pool.read { db in
        try Row.fetchAll(db, sql: "SELECT category, sum(value) FROM merged GROUP BY category").reduce(into: [String: Double]()) { $0[$1[0]] = $1[1] }
    }
    #expect(stages["HKCategoryValueSleepAnalysisAsleepDeep"] == 120)
    #expect(stages["HKCategoryValueSleepAnalysisAwake"] == 60)
    #expect(stages["HKCategoryValueSleepAnalysisAsleepUnspecified"] == 300)
    #expect(stages["HKCategoryValueSleepAnalysisInBed"] == 540)
}

@Test func stretchesSubtractAndJoin() {
    #expect(Merger.subtract((0, 100), []).map { [$0.0, $0.1] } == [[0, 100]])
    #expect(Merger.subtract((0, 100), [(10, 20), (50, 60)]).map { [$0.0, $0.1] } == [[0, 10], [20, 50], [60, 100]])
    #expect(Merger.subtract((15, 55), [(10, 20), (50, 60)]).map { [$0.0, $0.1] } == [[20, 50]])
    var list: [(Int64, Int64)] = [(0, 10), (20, 30)]
    Merger.add((5, 25), to: &list)
    #expect(list.map { [$0.0, $0.1] } == [[0, 30]])
}

@Test func theBackgroundRemergePutsDashboardMetricsFirstAndMatchesMergingAll() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch", "watch", day + 3600, day + 7200, 1000),
        ("Phone", "phone", day + 5400, day + 9000, 600),
    ])
    try seedValues(database, .heartRate, kind: "reading", [("Watch", "watch", day + 3600, day + 3600, 60)])
    let (steps, heart) = try database.pool.read { db in
        (try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = 'HKQuantityTypeIdentifierStepCount'")!,
         try Int64.fetchOne(db, sql: "SELECT id FROM measures WHERE identifier = 'HKQuantityTypeIdentifierHeartRate'")!)
    }
    // Heart rate has no tile, steps has one: steps goes first.
    try database.pool.write { db in
        let board = try Boards.addBoard(named: "B", db)
        try Boards.append(measureID: steps, to: board, db)
    }
    #expect(try database.pool.read { try Remerger.queue($0) } == [steps, heart])

    // Change the order without merging, then merge in the background's way.
    try SourceOrder.setOrder(try SourceOrder.order(in: database).reversed(), remerge: false, in: database)
    let before = try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) }
    #expect(abs((before ?? 0) - 1300) < 1e-6)  // the old figure, until the re-merge
    var seen: [Int64] = []
    try Remerger.run(database, onMerged: { id, _ in seen.append(id) })
    #expect(seen == [steps, heart])
    #expect(abs((try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) } ?? 0) - 1100) < 1e-6)
    let summaries = try database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM summaries WHERE measure_id = ? AND source_id = 0", arguments: [steps]) ?? 0 }
    #expect(summaries > 0)
}

@Test func theSourcesTabSplitsCombinesMovesAndLeavesOut() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch A", "watch", day + 3600, day + 7200, 1000),          // 01:00-02:00
        ("Watch B", "watch", day + 5400, day + 9000, 600),           // 01:30-02:30
        ("Band", "app", day + 36000, day + 36600, 50),               // 10:00
    ])
    func steps() throws -> Double { try database.pool.read { try MergeCheck.value(.steps, dayStart: day, $0) } ?? 0 }
    func names() throws -> [String] { try SourceOrder.order(in: database).map(\.name) }
    #expect(try names() == ["Apple Watch", "Band"])
    // The newest device first: B over A, so A adds only its first half hour.
    #expect(abs(try steps() - 1150) < 1e-6)
    let watches = try SourceOrder.order(in: database)[0].sourceID
    let devices = try Devices.all(in: database)
    let a = devices.first { $0.name == "Watch A" }!.id, b = devices.first { $0.name == "Watch B" }!.id

    // Leave watch A out: only its metrics are re-merged, and the total changes.
    let touched = try SourceEditing.setUsed(device: a, false, in: database)
    #expect(touched.count == 1)
    try Remerger.run(database, only: touched)
    #expect(abs(try steps() - 650) < 1e-6)
    _ = try SourceEditing.setUsed(device: a, true, in: database)

    // Split up: two sources where the combined one was, in its inner order, then the band.
    let split = try SourceEditing.splitUp(source: watches, in: database)
    try Remerger.run(database, only: split)
    #expect(try names() == ["Watch B", "Watch A", "Band"])
    #expect(abs(try steps() - 1150) < 1e-6)

    // Combine them again, under a new name, in the highest one's place.
    let ids = try SourceOrder.order(in: database).prefix(2).map(\.sourceID)
    _ = try SourceEditing.combine(sources: ids, name: "Watches", in: database)
    #expect(try names() == ["Watches", "Band"])

    // Put A above B inside the source: A's whole hour counts, B only its last half.
    _ = try SourceEditing.move(device: a, to: ids[0], at: 0, in: database)
    try Remerger.run(database)
    #expect(try Devices.all(in: database).filter { $0.sourceID == ids[0] }.sorted { $0.position < $1.position }.map(\.name) == ["Watch A", "Watch B"])
    #expect(abs(try steps() - 1350) < 1e-6)

    // Drag B onto the band: the watch source keeps A, the band's source now holds two devices.
    let band = try SourceOrder.order(in: database)[1].sourceID
    _ = try SourceEditing.move(device: b, to: band, at: 1, in: database)
    #expect(try SourceOrder.order(in: database).map(\.deviceCount) == [1, 2])

    // Rename touches no metric and no device.
    try SourceEditing.rename(source: band, to: "Band and B", in: database)
    #expect(try names() == ["Watches", "Band and B"])
    #expect(try Devices.all(in: database).contains { $0.name == "Watch B" })
}

@Test func eachDeviceOfACombinedSourceHasALineAndAnyMetricCanBeChecked() throws {
    let database = try db()
    try seed(database, .steps, [
        ("Watch A", "watch", day + 3600, day + 7200, 1000),
        ("Watch B", "watch", day + 5400, day + 9000, 600),
        ("Band", "app", day + 36000, day + 36600, 50),
    ])
    let watches = try SourceOrder.order(in: database)[0].sourceID
    let id = try database.pool.read { try Int64.fetchOne($0, sql: "SELECT id FROM measures WHERE identifier = ?", arguments: [MergedMeasure.steps.rawValue]) }!
    // Only the combined source opens to its devices.
    let combined = try SourceOrder.combinedDevices(measureID: id, in: database)
    #expect(Array(combined.keys) == [watches])
    #expect(combined[watches]!.map(\.name) == ["Watch B", "Watch A"])
    try database.pool.write { try Summaries.build(measureID: id, $0) }
    // Each device's own line holds only its own records; the source's line holds both.
    func dayTotal(_ line: Int64) throws -> Double {
        try database.pool.read { try Double.fetchOne($0, sql: "SELECT sum FROM summaries WHERE measure_id = ? AND source_id = ? AND size = 'day'", arguments: [id, line]) } ?? 0
    }
    #expect(abs(try dayTotal(watches) - 1600) < 1e-6)
    #expect(abs(try dayTotal(-combined[watches]![1].id) - 1000) < 1e-6)
    #expect(abs(try dayTotal(-combined[watches]![0].id) - 600) < 1e-6)

    // The check works by identifier, for any merged metric, with the match rule of its kind.
    #expect(try CheckMetric.all(in: database).map(\.identifier) == [MergedMeasure.steps.rawValue])
    try MergeCheck.setDay(identifier: MergedMeasure.steps.rawValue, day: Merger.dayKey(day), appleValue: 1155, in: database)
    let checked = try MergeCheck.days(identifier: MergedMeasure.steps.rawValue, in: database)
    #expect(checked.count == 1 && checked[0].isMatch(.total))
    #expect(!CheckDay(day: "x", appValue: 60, appleValue: 58).isMatch(.daily))
    #expect(CheckDay(day: "x", appValue: 59, appleValue: 58).isMatch(.daily))
    let records = try MergeCheck.records(identifier: MergedMeasure.steps.rawValue, day: Merger.dayKey(day), in: database)
    #expect(Set(records.map(\.device)) == ["Watch A", "Watch B", "Band"])
}

@Test func aDailyValueIsTheHighestDevicesLatestRevision() throws {
    let database = try db()
    try seedValues(database, .restingHeartRate, kind: "reading", [
        ("Band", "app", day + 8 * 3600, day + 8 * 3600, 59),
        // The watch revises its estimate: both start together, the later one ends later.
        ("Watch", "watch", day + 9 * 3600, day + 14 * 3600, 67),
        ("Watch", "watch", day + 9 * 3600, day + 18 * 3600, 66),
    ])
    #expect(try database.pool.read { try MergeCheck.value(.restingHeartRate, dayStart: day, $0) } == 66)
    let records = try MergeCheck.records(.restingHeartRate, day: Merger.dayKey(day), in: database)
    #expect(records.filter { $0.counted > 0 }.map(\.value) == [66])
}

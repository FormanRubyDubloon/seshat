import Foundation
import GRDB
import Testing
@testable import SeshatCore

/// A fitness band (WHOOP here) is kept apart from resting heart rate from the start: it leaves the merge and becomes a
/// metric of its own, and putting it back merges it in again.
@Test func aSourceKeptApartBecomesAMetricOfItsOwn() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-apart-\(UUID().uuidString).sqlite"))
    let id = "HKQuantityTypeIdentifierRestingHeartRate"
    let day = Merger.dayStart(key: "2026-12-05")!
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES (?, 'Resting heart rate', 'Heart', 'reading', 'count/min')", arguments: [id])
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        for (device, kind, start, value) in [("Watch", "watch", day + 3600, 60.0), ("WHOOP", "app", day + 3600, 53.0), ("WHOOP", "app", day + 90000, 50.0)] {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, ?)", arguments: [device, kind])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [id, device, start, start, value])
        }
        try Devices.refresh(db)
        for (device, kind) in [("Watch", "watch"), ("WHOOP", "band")] {
            try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [kind, device])
        }
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
        try Summaries.buildAll(db)
    }
    func merged(_ identifier: String) throws -> [Double] {
        try database.pool.read { db in
            try Double.fetchAll(db, sql: "SELECT value FROM merged WHERE measure_id = (SELECT id FROM measures WHERE identifier = ?) ORDER BY start", arguments: [identifier])
        }
    }
    let list = try MeasureListItem.all(in: database)
    let parent = try #require(list.first { $0.identifier == id })
    let whoop = try #require(list.first { $0.isKeptApart })
    #expect(whoop.name == "Resting heart rate (WHOOP)")
    #expect(whoop.group == "Heart" && whoop.type == id && whoop.parentID == parent.id)
    #expect(whoop.recordCount == 2 && whoop.merged == nil && parent.merged == .restingHeartRate)
    // The watch alone in the merge; WHOOP's two days in its own.
    #expect(try merged(id) == [60])
    #expect(try merged(whoop.identifier) == [53, 50])
    // Its chart summaries are its own.
    let days = try database.pool.read { db in
        try Int.fetchOne(db, sql: "SELECT count(*) FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day'", arguments: [whoop.id])
    }
    #expect(days == 2)
    // The device's own count isn't doubled by the new metric.
    let count = try database.pool.read { db in try Int.fetchOne(db, sql: "SELECT record_count FROM devices WHERE name = 'WHOOP'") }
    #expect(count == 2)

    // Put back: the metric goes, and WHOOP fills the day the watch has nothing.
    let touched = try KeptApart.set(measureID: parent.id, sourceID: try #require(whoop.apartSource), apart: false, in: database)
    #expect(touched == [parent.id])
    try Remerger.run(database, only: touched)
    #expect(try MeasureListItem.all(in: database).filter(\.isKeptApart).isEmpty)
    #expect(try merged(id).count == 2)
    // And the defaults aren't applied again.
    try database.pool.write { db in try Merger.mergeAll(db) }
    #expect(try MeasureListItem.all(in: database).filter(\.isKeptApart).isEmpty)

    // Kept apart again by hand.
    let again = try KeptApart.set(measureID: parent.id, sourceID: whoop.apartSource!, apart: true, in: database)
    #expect(again.count == 2)
    try Remerger.run(database, only: again)
    #expect(try merged(id) == [60])
}

/// A tile whose metric has nothing in its range names the kept-apart metric that does, so a
/// dashboard doesn't look empty when the only recent data comes from a source split off from it.
@Test func anEmptyTileNamesTheKeptApartMetricWithData() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-apart-tile-\(UUID().uuidString).sqlite"))
    let id = "HKQuantityTypeIdentifierRestingHeartRate"
    let day = Merger.dayStart(key: "2026-12-05")!
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES (?, 'Resting heart rate', 'Heart', 'reading', 'count/min')", arguments: [id])
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        // The watch stops ten days before the range; WHOOP carries on into it.
        for (device, start, value) in [("Watch", day - 10 * 86400 + 3600, 60.0), ("WHOOP", day + 3600, 53.0), ("WHOOP", day + 90000, 50.0)] {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, 'app')", arguments: [device])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [id, device, start, start, value])
        }
        try Devices.refresh(db)
        for (device, kind) in [("Watch", "watch"), ("WHOOP", "band")] {
            try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [kind, device])
        }
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
        try Summaries.buildAll(db)
    }
    let list = try MeasureListItem.all(in: database)
    let parent = try #require(list.first { $0.identifier == id })
    let from = Date(timeIntervalSince1970: TimeInterval(day - 86400))
    let to = Date(timeIntervalSince1970: TimeInterval(day + 6 * 86400))
    let f = try database.pool.read { db in
        try TileFigures.load(parent, paired: nil, from: from, to: to, sourceID: 0, bars: false, in: db)
    }
    #expect(f.average == nil)
    #expect(f.lastData != nil)
    #expect(f.apartWithData == ["Resting heart rate (WHOOP)"])

    // With data of its own in the range, nothing is named.
    let all = try database.pool.read { db in
        try TileFigures.load(parent, paired: nil, from: from.addingTimeInterval(-20 * 86400), to: to, sourceID: 0, bars: false, in: db)
    }
    #expect(all.average != nil && all.apartWithData.isEmpty)
}

/// The Settings list shows each metric with several sources, and a kept-apart metric can be
/// renamed, and named back to "Metric (Source)" with an empty name.
@Test func aKeptApartMetricCanBeRenamed() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-apart-name-\(UUID().uuidString).sqlite"))
    let id = "HKQuantityTypeIdentifierRestingHeartRate"
    let day = Merger.dayStart(key: "2026-12-05")!
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES (?, 'Resting heart rate', 'Heart', 'reading', 'count/min')", arguments: [id])
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        for (device, start, value) in [("Watch", day + 3600, 60.0), ("WHOOP", day + 3600, 53.0)] {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, 'app')", arguments: [device])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [id, device, start, start, value])
        }
        try Devices.refresh(db)
        for (device, kind) in [("Watch", "watch"), ("WHOOP", "band")] {
            try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [kind, device])
        }
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
    let rows = try KeptApart.overview(in: database)
    #expect(rows.count == 1)
    let row = try #require(rows.first)
    #expect(row.name == "Resting heart rate" && row.group == "Heart" && row.sources.count == 2)
    let whoop = try #require(row.sources.first { $0.isApart })
    #expect(whoop.ownName == "Resting heart rate (WHOOP)")
    #expect(row.sources.filter(\.isApart).count == 1)

    func name() throws -> String? {
        try MeasureListItem.all(in: database).first(where: \.isKeptApart)?.name
    }
    try KeptApart.rename(measureID: row.metricID, sourceID: whoop.sourceID, to: "  WHOOP resting HR ", in: database)
    #expect(try name() == "WHOOP resting HR")
    // A later sync, as after an import, keeps the chosen name.
    try database.pool.write { db in try KeptApart.sync(db) }
    #expect(try name() == "WHOOP resting HR")
    #expect(try KeptApart.overview(in: database).first?.sources.first { $0.isApart }?.ownName == "WHOOP resting HR")
    // Empty: back to the default.
    try KeptApart.rename(measureID: row.metricID, sourceID: whoop.sourceID, to: "", in: database)
    #expect(try name() == "Resting heart rate (WHOOP)")
}

/// The check against Apple Health counts a kept-apart source, as Apple Health does, without changing
/// the merge; the day's records mark that source's records as kept separate, not used.
@Test func theCheckCountsKeptApartSources() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-apart-check-\(UUID().uuidString).sqlite"))
    let id = "HKQuantityTypeIdentifierStepCount"
    let day = Merger.dayStart(key: "2026-12-05")!
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO measures (identifier, name, group_name, kind, unit) VALUES (?, 'Steps', 'Activity', 'total', 'count')", arguments: [id])
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        // The watch in the morning; WHOOP in the afternoon, when the watch was off.
        for (device, start, value) in [("Watch", day + 9 * 3600, 1000.0), ("WHOOP", day + 15 * 3600, 400.0)] {
            try db.execute(sql: "INSERT OR IGNORE INTO devices (name, kind) VALUES (?, 'app')", arguments: [device])
            try db.execute(sql: """
                INSERT INTO records (measure_id, device_id, start, end, value, import_id)
                VALUES ((SELECT id FROM measures WHERE identifier = ?), (SELECT id FROM devices WHERE name = ?), ?, ?, ?, 1)
                """, arguments: [id, device, start, start + 600, value])
        }
        try Devices.refresh(db)
        for (device, kind) in [("Watch", "watch"), ("WHOOP", "band")] {
            try db.execute(sql: "UPDATE devices SET kind = ? WHERE name = ?", arguments: [kind, device])
        }
        try SourceOrder.build(db)
        try Merger.mergeAll(db)
    }
    func mergedRows() throws -> Int {
        try database.pool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM merged") ?? 0 }
    }
    let before = try mergedRows()
    // The merge itself leaves WHOOP out.
    #expect(try database.pool.read { db in try MergeCheck.value(identifier: id, dayStart: day, db) } == 1000)

    try MergeCheck.setDay(identifier: id, day: "2026-12-05", appleValue: 1400, in: database)
    let days = try MergeCheck.days(identifier: id, in: database)
    #expect(days.count == 1)
    #expect(days.first?.appValue == 1400)
    #expect(days.first?.isMatch(.total) == true)
    #expect(try MergeCheck.separateSourceNames(identifier: id, in: database) == ["WHOOP"])
    // Nothing kept from the check's merge.
    #expect(try mergedRows() == before)
    #expect(try database.pool.read { db in try MergeCheck.value(identifier: id, dayStart: day, db) } == 1000)

    // By source: the watch used, WHOOP kept separate and not counted.
    let records = try MergeCheck.records(identifier: id, day: "2026-12-05", in: database)
    let watch = try #require(records.first { $0.device == "Watch" })
    let whoop = try #require(records.first { $0.device == "WHOOP" })
    #expect(!watch.isSeparate && watch.counted == 1000)
    #expect(whoop.isSeparate && whoop.counted == 0)
    // The kept-apart metric isn't offered for checking.
    #expect(try CheckMetric.all(in: database).map(\.identifier) == [id])
}

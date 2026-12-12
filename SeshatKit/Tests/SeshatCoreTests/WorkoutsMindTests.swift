import Foundation
import GRDB
import Testing
@testable import SeshatCore

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-wm-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func workout(_ id: String, _ name: String, source: String, start: String, end: String, kJ: Double = 418.4, route: Bool = false) -> [String: Any] {
    var w: [String: Any] = ["id": id, "name": name, "start": start, "end": end, "duration": 1200,
                            "source": ["name": source, "identifier": "com.example"],
                            "activeEnergyBurned": ["qty": kJ, "units": "kJ"], "distance": ["qty": 1.5, "units": "km"],
                            "heartRateData": [["date": start, "Avg": 110, "Min": 90, "Max": 130]],
                            "metadata": ["WHOOP Strain": 4.8]]
    if route {
        w["route"] = [["latitude": 51.5, "longitude": -0.07, "timestamp": start, "altitude": 10, "speed": 1.6, "course": 70, "horizontalAccuracy": 3]]
    }
    return w
}

@Test func aWorkoutAlreadyHeldIsNotAddedTwice() throws {
    let dir = try tempDir()
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    // The full import's walk from the watch (no ID).
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        try db.execute(sql: "INSERT INTO devices (name, kind) VALUES ('Isaac’s Apple Watch', 'watch')")
        try db.execute(sql: """
            INSERT INTO workouts (activity_type, device_id, start, end, duration, detail, import_id)
            VALUES ('HKWorkoutActivityTypeWalking', 1, ?, ?, 1440, '{}', 1)
            """, arguments: [ExportDate.parse("2026-12-05 08:41:35 +0000")!.seconds, ExportDate.parse("2026-12-05 09:05:35 +0000")!.seconds])
    }
    let file = dir.appendingPathComponent("HealthAutoExport-2026-49.json")
    func write(_ list: [[String: Any]]) throws -> ImportRecord {
        try JSONSerialization.data(withJSONObject: ["data": ["workouts": list]]).write(to: file)
        return try WorkoutsImporter.importFile(file, into: database)
    }
    let week: [[String: Any]] = [
        // The same walk, as the feed sends it: a non-breaking space in the watch's name.
        workout("A", "Outdoor Walk", source: "Isaac’s Apple\u{00A0}Watch", start: "2026-12-05 08:41:35 +0000", end: "2026-12-05 09:05:35 +0000", route: true),
        // The band's copy of the same session: kept as well.
        workout("B", "Walk", source: "WHOOP", start: "2026-12-05 08:41:35 +0000", end: "2026-12-05 09:05:35 +0000"),
        workout("C", "Traditional Strength Training", source: "WHOOP", start: "2026-12-05 10:45:31 +0000", end: "2026-12-05 11:41:49 +0000"),
    ]
    let first = try write(week)
    #expect(first.status == "finished" && first.workouts_added == 2 && first.records_held == 1)
    var rows = try database.pool.read { try Row.fetchAll($0, sql: "SELECT activity_type, hae_id, origin, energy_kcal, distance_km, route_file FROM workouts ORDER BY id") }
    #expect(rows.count == 3)
    #expect(rows[0]["hae_id"] as String? == "A" && rows[0]["origin"] as String == "import")
    #expect(rows[1]["activity_type"] as String == "HKWorkoutActivityTypeWalking" && rows[1]["hae_id"] as String? == "B")
    #expect(abs((rows[1]["energy_kcal"] as Double) - 100) < 1e-9 && rows[1]["distance_km"] as Double == 1.5)
    #expect(rows[2]["activity_type"] as String == "HKWorkoutActivityTypeTraditionalStrengthTraining")

    // The week's file rewritten with one more workout: only that one is added.
    let second = try write(week + [workout("D", "Outdoor Run", source: "Isaac’s Apple\u{00A0}Watch",
                                           start: "2026-12-06 17:33:15 +0000", end: "2026-12-06 17:47:45 +0000", route: true)])
    #expect(second.workouts_added == 1 && second.records_held == 3)
    rows = try database.pool.read { try Row.fetchAll($0, sql: "SELECT activity_type, device_id, route_file FROM workouts WHERE hae_id = 'D'") }
    #expect(rows.count == 1 && rows[0]["device_id"] as Int64 == 1 && rows[0]["activity_type"] as String == "HKWorkoutActivityTypeRunning")
    let points = try database.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM route_points p JOIN routes r ON r.id = p.route_id WHERE r.file = 'feed-D'") }
    #expect(points == 1)
    // They show in the events lane.
    let events = try database.pool.read {
        try ChartEvent.workouts(from: Date(timeIntervalSince1970: TimeInterval(ExportDate.parse("2026-12-05 00:00:00 +0000")!.seconds)),
                                to: Date(timeIntervalSince1970: TimeInterval(ExportDate.parse("2026-12-07 00:00:00 +0000")!.seconds)), in: $0)
    }
    #expect(events.map(\.label) == ["Walking", "Walking", "Traditional strength training", "Running"])
}

@Test func moodShowsAsAMetric() throws {
    let dir = try tempDir()
    let database = try AppDatabase(url: dir.appendingPathComponent("db.sqlite"))
    let file = dir.appendingPathComponent("HealthAutoExport-2026-50.json")
    func write(_ entries: [(String, String, Double)]) throws -> ImportRecord {
        try JSONSerialization.data(withJSONObject: ["data": ["stateOfMind": entries.map {
            ["id": $0.0, "kind": "daily_mood", "start": $0.1, "end": $0.1, "valence": $0.2,
             "valenceClassification": "slightly_pleasant", "labels": ["amazed"], "associations": ["dating"]]
        }]]).write(to: file)
        return try MindImporter.importFile(file, into: database)
    }
    let first = try write([("M1", "2026-12-10T21:43:11Z", 0.4), ("M2", "2026-12-11T08:00:00Z", -0.2)])
    #expect(first.status == "finished" && first.records_added == 2)
    let again = try write([("M1", "2026-12-10T21:43:11Z", 0.4), ("M2", "2026-12-11T08:00:00Z", -0.2)])
    #expect(again.records_added == 0 && again.records_held == 2)
    // Edited on the phone: the newer rating replaces the old.
    let edited = try write([("M1", "2026-12-10T21:43:11Z", 0.4), ("M2", "2026-12-11T08:00:00Z", 0.1)])
    #expect(edited.records_added == 1)
    try database.pool.read { db in
        let m = try Row.fetchOne(db, sql: "SELECT id, name, kind, merge_kind FROM measures WHERE identifier = ?", arguments: [MindImporter.identifier])!
        #expect(m["name"] as String == "Mood" && m["kind"] as String == "reading" && m["merge_kind"] as String == "readings")
        let values = try Double.fetchAll(db, sql: "SELECT value FROM records WHERE measure_id = ? ORDER BY start", arguments: [m["id"] as Int64])
        #expect(values == [0.4, 0.1])
        // Charted like any other: summaries for the main line.
        let days = try Double.fetchAll(db, sql: "SELECT sum / count FROM summaries WHERE measure_id = ? AND source_id = 0 AND size = 'day' ORDER BY bucket",
                                       arguments: [m["id"] as Int64])
        #expect(days == [0.4, 0.1])
        let entries = try Row.fetchAll(db, sql: "SELECT kind, labels, associations FROM mind_entries ORDER BY id")
        #expect(entries.count == 2 && entries[0]["labels"] as String == #"["amazed"]"#)
    }
    // It is listed among the metrics the Explorer shows.
    let listed = try MeasureListItem.all(in: database)
    #expect(listed.contains { $0.identifier == MindImporter.identifier && $0.name == "Mood" })
}

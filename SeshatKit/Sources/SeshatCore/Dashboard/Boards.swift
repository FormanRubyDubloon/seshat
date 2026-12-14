import Foundation
import GRDB

/// The database connection type, for the app, which doesn't import GRDB itself.
public typealias DatabaseConnection = Database

/// A dashboard board: a named set of tiles with its own range and source choice.
public struct Board: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var name: String
    public var position: Int
    /// "7D", "30D", "90D", "1Y" or "All".
    public var range: String
    /// nil shows each measure's main line (merged where there is a merge); otherwise one source alone.
    public var sourceID: Int64?
}

/// One tile on a board. `measureID` 0 is the workouts tile, which reads the workouts table.
public struct Tile: Sendable, Identifiable, Hashable {
    public var id: Int64
    public var boardID: Int64
    public var measureID: Int64
    public var position: Int
    public var width: Int
    public var height: Int
    /// A range fixed for this tile, whatever the board is set to.
    public var pinnedRange: String?

    public static let workoutsID: Int64 = 0
    /// The sizes Resize steps through, in order: columns × rows.
    public static let sizes: [(Int, Int)] = [(1, 1), (2, 1), (1, 2), (2, 2)]
    /// The largest a tile can be dragged to: the board's four columns, and three rows.
    public static let maxWidth = 4
    public static let maxHeight = 3

    public var nextSize: (Int, Int) {
        let i = Self.sizes.firstIndex { $0 == (width, height) } ?? -1
        return Self.sizes[(i + 1) % Self.sizes.count]
    }
}

/// Reading and changing boards and tiles. Every change is written straight away.
public enum Boards {
    public static let startingNames = ["Overview", "Sleep", "Heart", "Training"]

    /// The tiles each starting board is meant to hold, from the designs: identifier, columns, rows.
    /// "workouts" is the workouts tile. Measures the import doesn't hold are left off, as are the
    /// designs' logged measures (mood, caffeine), a band's recovery and strain, and bedtime.
    static let starting: [String: [(String, Int, Int)]] = [
        "Overview": [("HKCategoryTypeIdentifierSleepAnalysis", 2, 2), ("HKQuantityTypeIdentifierRestingHeartRate", 1, 1),
                     ("HKQuantityTypeIdentifierHeartRateVariabilitySDNN", 1, 1), ("HKQuantityTypeIdentifierStepCount", 2, 1),
                     ("HKQuantityTypeIdentifierBodyMass", 1, 1), ("HKQuantityTypeIdentifierBloodPressureSystolic", 1, 1)],
        "Sleep": [("HKCategoryTypeIdentifierSleepAnalysis", 2, 2), ("HKQuantityTypeIdentifierHeartRateVariabilitySDNN", 2, 1),
                  ("HKQuantityTypeIdentifierTimeInDaylight", 1, 1)],
        "Heart": [("HKQuantityTypeIdentifierRestingHeartRate", 2, 2), ("HKQuantityTypeIdentifierHeartRateVariabilitySDNN", 2, 1),
                  ("HKQuantityTypeIdentifierBloodPressureSystolic", 1, 1), ("HKQuantityTypeIdentifierVO2Max", 1, 1)],
        "Training": [("workouts", 2, 1), ("HKQuantityTypeIdentifierStepCount", 2, 1)],
    ]

    /// Makes the starting boards the first time there's data. Does nothing once any board exists.
    public static func createStartingBoards(_ db: Database) throws {
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM boards") == 0 else { return }
        var ids: [String: Int64] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT m.identifier, m.id FROM measures m
            WHERE m.id IN (SELECT measure_id FROM measure_devices)
            """) { ids[r[0]] = r[1] }
        if try Int.fetchOne(db, sql: "SELECT count(*) FROM workouts") ?? 0 > 0 { ids["workouts"] = Tile.workoutsID }
        guard !ids.isEmpty else { return }
        for (i, name) in startingNames.enumerated() {
            try db.execute(sql: "INSERT INTO boards (name, position) VALUES (?, ?)", arguments: [name, i])
            let board = db.lastInsertedRowID
            for (identifier, w, h) in starting[name] ?? [] {
                guard let measure = ids[identifier] else { continue }
                try append(measureID: measure, to: board, width: w, height: h, db)
            }
        }
    }

    public static func all(_ db: Database) throws -> [Board] {
        try Row.fetchAll(db, sql: "SELECT id, name, position, range, source_id FROM boards ORDER BY position, id").map {
            Board(id: $0["id"], name: $0["name"], position: $0["position"], range: $0["range"], sourceID: $0["source_id"])
        }
    }

    public static func tiles(board: Int64, _ db: Database) throws -> [Tile] {
        try Row.fetchAll(db, sql: """
            SELECT id, board_id, measure_id, position, width, height, pinned_range FROM tiles WHERE board_id = ? ORDER BY position, id
            """, arguments: [board]).map {
            Tile(id: $0["id"], boardID: $0["board_id"], measureID: $0["measure_id"], position: $0["position"],
                 width: $0["width"], height: $0["height"], pinnedRange: $0["pinned_range"])
        }
    }

    /// Every source with records, most records first, for a board's Sources menu.
    public static func sources(_ db: Database) throws -> [(id: Int64, name: String)] {
        try Row.fetchAll(db, sql: """
            SELECT s.id, s.name FROM sources s JOIN devices d ON d.source_id = s.id JOIN measure_devices ms ON ms.device_id = d.id
            GROUP BY s.id ORDER BY sum(ms.record_count) DESC
            """).map { (id: $0["id"] as Int64, name: $0["name"] as String) }
    }

    // MARK: Boards

    @discardableResult
    public static func addBoard(named name: String, _ db: Database) throws -> Int64 {
        let next = try Int.fetchOne(db, sql: "SELECT coalesce(max(position) + 1, 0) FROM boards") ?? 0
        try db.execute(sql: "INSERT INTO boards (name, position) VALUES (?, ?)", arguments: [name, next])
        return db.lastInsertedRowID
    }

    public static func rename(board: Int64, to name: String, _ db: Database) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try db.execute(sql: "UPDATE boards SET name = ? WHERE id = ?", arguments: [trimmed, board])
    }

    /// Removes a board and its tiles. The last board stays.
    public static func remove(board: Int64, _ db: Database) throws {
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM boards") ?? 0 > 1 else { return }
        try db.execute(sql: "DELETE FROM tiles WHERE board_id = ?", arguments: [board])
        try db.execute(sql: "DELETE FROM boards WHERE id = ?", arguments: [board])
        try renumberBoards(db)
    }

    /// Moves a board to a new place in the row of tabs.
    public static func move(board: Int64, to index: Int, _ db: Database) throws {
        var ids = try all(db).map(\.id)
        guard let from = ids.firstIndex(of: board) else { return }
        ids.remove(at: from)
        ids.insert(board, at: max(0, min(index, ids.count)))
        for (i, id) in ids.enumerated() { try db.execute(sql: "UPDATE boards SET position = ? WHERE id = ?", arguments: [i, id]) }
    }

    public static func setRange(board: Int64, _ range: String, _ db: Database) throws {
        try db.execute(sql: "UPDATE boards SET range = ? WHERE id = ?", arguments: [range, board])
    }

    public static func setSource(board: Int64, _ source: Int64?, _ db: Database) throws {
        try db.execute(sql: "UPDATE boards SET source_id = ? WHERE id = ?", arguments: [source, board])
    }

    private static func renumberBoards(_ db: Database) throws {
        for (i, b) in try all(db).enumerated() { try db.execute(sql: "UPDATE boards SET position = ? WHERE id = ?", arguments: [i, b.id]) }
    }

    // MARK: Tiles

    /// Adds a tile at the end of a board.
    @discardableResult
    public static func append(measureID: Int64, to board: Int64, width: Int = 1, height: Int = 1, _ db: Database) throws -> Int64 {
        let next = try Int.fetchOne(db, sql: "SELECT coalesce(max(position) + 1, 0) FROM tiles WHERE board_id = ?", arguments: [board]) ?? 0
        try db.execute(sql: "INSERT INTO tiles (board_id, measure_id, position, width, height) VALUES (?, ?, ?, ?, ?)",
                       arguments: [board, measureID, next, width, height])
        return db.lastInsertedRowID
    }

    public static func remove(tile: Int64, _ db: Database) throws {
        guard let board = try Int64.fetchOne(db, sql: "SELECT board_id FROM tiles WHERE id = ?", arguments: [tile]) else { return }
        try db.execute(sql: "DELETE FROM tiles WHERE id = ?", arguments: [tile])
        try setOrder(try tiles(board: board, db).map(\.id), db)
    }

    /// Saves a board's tiles in this order.
    public static func setOrder(_ ids: [Int64], _ db: Database) throws {
        for (i, id) in ids.enumerated() { try db.execute(sql: "UPDATE tiles SET position = ? WHERE id = ?", arguments: [i, id]) }
    }

    public static func resize(tile: Int64, width: Int, height: Int, _ db: Database) throws {
        try db.execute(sql: "UPDATE tiles SET width = ?, height = ? WHERE id = ?",
                       arguments: [max(1, min(Tile.maxWidth, width)), max(1, min(Tile.maxHeight, height)), tile])
    }

    /// Pins a tile to its own range, or unpins it with nil.
    public static func pin(tile: Int64, range: String?, _ db: Database) throws {
        try db.execute(sql: "UPDATE tiles SET pinned_range = ? WHERE id = ?", arguments: [range, tile])
    }
}

/// Where each tile sits on the four-column grid. Tiles are placed in order, each at the first free
/// spot at or after the one before it, as a CSS grid does, so moving one tile shifts the rest.
public enum GridPlacement {
    public struct Spot: Equatable, Sendable { public var column: Int; public var row: Int }

    public static func place(_ sizes: [(width: Int, height: Int)], columns: Int = 4) -> [Spot] {
        var taken = Set<[Int]>()
        var spots: [Spot] = []
        var cursor = 0  // row * columns + column
        for size in sizes {
            let w = min(size.width, columns), h = size.height
            var i = cursor
            while true {
                let r = i / columns, c = i % columns
                if c + w <= columns, !(0..<h).contains(where: { dy in (0..<w).contains { dx in taken.contains([r + dy, c + dx]) } }) {
                    for dy in 0..<h { for dx in 0..<w { taken.insert([r + dy, c + dx]) } }
                    spots.append(Spot(column: c, row: r))
                    cursor = i + w
                    break
                }
                i += 1
            }
        }
        return spots
    }
}

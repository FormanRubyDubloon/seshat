import Foundation
import GRDB
import Testing
@testable import SeshatCore

@Test func gridPlacesTilesLikeTheDesign() {
    // Overview: sleep 2×2, resting HR, HRV, steps 2×1, weight, blood pressure, mood.
    let spots = GridPlacement.place([(2, 2), (1, 1), (1, 1), (2, 1), (1, 1), (1, 1), (1, 1)])
    let expected: [(Int, Int)] = [(0, 0), (2, 0), (3, 0), (2, 1), (0, 2), (1, 2), (2, 2)]
    #expect(spots == expected.map { GridPlacement.Spot(column: $0.0, row: $0.1) })
    // A wide tile that doesn't fit at the end of a row goes to the next one.
    #expect(GridPlacement.place([(1, 1), (1, 1), (1, 1), (2, 1)])[3] == GridPlacement.Spot(column: 0, row: 1))
}

@Test func resizeStepsThroughTheFourSizes() {
    var t = Tile(id: 1, boardID: 1, measureID: 1, position: 0, width: 1, height: 1)
    var seen: [String] = []
    for _ in 0..<4 { (t.width, t.height) = t.nextSize; seen.append("\(t.width)x\(t.height)") }
    #expect(seen == ["2x1", "1x2", "2x2", "1x1"])
}

@Test func boardsAndLayoutSurviveReopening() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("seshat-boards-\(UUID().uuidString).sqlite")
    var tileIDs: [Int64] = []
    var board: Int64 = 0
    do {
        let database = try AppDatabase(url: url)
        try database.pool.write { db in
            board = try Boards.addBoard(named: "Mine", db)
            let other = try Boards.addBoard(named: "Other", db)
            for m in [5, 6, 7] as [Int64] { tileIDs.append(try Boards.append(measureID: m, to: board, db)) }
            try Boards.setOrder([tileIDs[2], tileIDs[0], tileIDs[1]], db)
            try Boards.resize(tile: tileIDs[0], width: 2, height: 2, db)
            try Boards.pin(tile: tileIDs[1], range: "1Y", db)
            try Boards.setRange(board: board, "90D", db)
            try Boards.rename(board: board, to: "  Morning  ", db)
            try Boards.move(board: other, to: 0, db)
        }
    }
    // A fresh connection, as after a relaunch.
    let reopened = try AppDatabase(url: url)
    try reopened.pool.read { db in
        let boards = try Boards.all(db)
        #expect(boards.map(\.name) == ["Other", "Morning"])
        #expect(boards[1].range == "90D")
        let tiles = try Boards.tiles(board: board, db)
        #expect(tiles.map(\.measureID) == [7, 5, 6])
        #expect(tiles[1].width == 2 && tiles[1].height == 2)
        #expect(tiles[2].pinnedRange == "1Y")
    }
}

@Test func theLastBoardCantBeRemoved() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-boards-\(UUID().uuidString).sqlite"))
    try database.pool.write { db in
        let a = try Boards.addBoard(named: "A", db)
        let b = try Boards.addBoard(named: "B", db)
        try Boards.append(measureID: 1, to: a, db)
        try Boards.remove(board: a, db)
        try Boards.remove(board: b, db)
        #expect(try Boards.all(db).map(\.name) == ["B"])
        #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM tiles") == 0)
    }
}

@Test func overlappingWorkoutsCountOnce() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-boards-\(UUID().uuidString).sqlite"))
    let day = Merger.dayStart(key: "2026-12-07")!
    try database.pool.write { db in
        try db.execute(sql: "INSERT INTO imports (id, kind, file_path, file_size, started_at, status) VALUES (1, 'export', '', 0, 0, 'finished')")
        try db.execute(sql: "INSERT INTO devices (id, name, kind) VALUES (1, 'Watch', 'watch'), (2, 'Band', 'app')")
        for (src, s, e) in [(1, 3600, 7200), (2, 3700, 7000), (1, 36000, 39600)] as [(Int, Int64, Int64)] {
            try db.execute(sql: "INSERT INTO workouts (activity_type, device_id, start, end, detail, import_id) VALUES ('run', ?, ?, ?, '{}', 1)",
                           arguments: [src, day + s, day + e])
        }
        let f = try TileFigures.workouts(from: Date(timeIntervalSince1970: TimeInterval(day)),
                                         to: Date(timeIntervalSince1970: TimeInterval(day + 7 * 86400)), sourceID: 0, in: db)
        #expect(f.average == 2)
    }
}

@Test func resizeKeepsWithinTheGrid() throws {
    let database = try AppDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("seshat-boards-\(UUID().uuidString).sqlite"))
    try database.pool.write { db in
        let board = try Boards.addBoard(named: "A", db)
        let a = try Boards.append(measureID: 1, to: board, db)
        let b = try Boards.append(measureID: 2, to: board, db)
        try Boards.resize(tile: a, width: 4, height: 3, db)
        try Boards.resize(tile: b, width: 9, height: 0, db)
        let tiles = try Boards.tiles(board: board, db)
        #expect(tiles.map { "\($0.width)x\($0.height)" } == ["4x3", "4x1"])
    }
}

@Test func fullWidthAndTallTilesMakeRoom() {
    // A full-width tile takes a row of its own; a three-row tile pushes the next past it.
    let spots = GridPlacement.place([(1, 1), (4, 1), (1, 3), (3, 1)])
    let expected: [(Int, Int)] = [(0, 0), (0, 1), (0, 2), (1, 2)]
    #expect(spots == expected.map { GridPlacement.Spot(column: $0.0, row: $0.1) })
}

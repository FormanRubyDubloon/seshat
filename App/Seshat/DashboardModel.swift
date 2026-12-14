import Foundation
import Observation
import SwiftUI
import SeshatCore

/// The dashboard's boards and the tiles of the board on show. Every change is written to the
/// database as it's made, so the layout is there after a relaunch.
@MainActor
@Observable
final class DashboardModel {
    private(set) var boards: [Board] = []
    private(set) var tiles: [Tile] = []
    var editing = false
    /// The tile being dragged while editing.
    var dragging: Int64?
    /// Bumped when tiles should read their figures again.
    private(set) var version = 0

    var currentID: Int64? {
        didSet {
            UserDefaults.standard.set(currentID.map { Int($0) }, forKey: "dashboardBoard")
            loadTiles()
        }
    }

    var current: Board? { boards.first { $0.id == currentID } }

    @ObservationIgnored private let database: AppDatabase
    /// Every source, most records first, for the board's Sources menu.
    private(set) var sources: [(id: Int64, name: String)] = []

    init(database: AppDatabase) {
        self.database = database
        reload()
    }

    /// Reads boards again, making the starting boards if there are none yet.
    func reload() {
        if ((try? database.pool.read { try Boards.all($0) }) ?? []).isEmpty {
            try? database.pool.write { try Boards.createStartingBoards($0) }
        }
        boards = (try? database.pool.read { try Boards.all($0) }) ?? []
        sources = (try? database.pool.read { try Boards.sources($0) }) ?? []
        let saved = (UserDefaults.standard.object(forKey: "dashboardBoard") as? Int).map(Int64.init)
        let pick = boards.first { $0.id == (currentID ?? saved) }?.id ?? boards.first?.id
        if pick != currentID { currentID = pick } else { loadTiles() }
        version += 1
    }

    private func loadTiles() {
        guard let id = currentID else { tiles = []; return }
        tiles = (try? database.pool.read { try Boards.tiles(board: id, $0) }) ?? []
    }

    @ObservationIgnored private let writer = DispatchQueue(label: "Seshat dashboard writes")

    /// Writes a change off the main thread, in order, then runs `then` on the main thread. A
    /// background re-merge holds the database's one writer for a few seconds at a time, so a
    /// write made here on the main thread could hold up the screen until then. Changes show at
    /// once from memory where they can.
    private func write(_ change: @escaping @Sendable (DatabaseConnection) throws -> Void, then: @escaping @MainActor () -> Void = {}) {
        let database = self.database
        writer.async {
            do { try database.pool.write(change) } catch { NSLog("Seshat dashboard: \(error)") }
            DispatchQueue.main.async { MainActor.assumeIsolated { then() } }
        }
    }

    private func readBoards() {
        boards = (try? database.pool.read { try Boards.all($0) }) ?? boards
    }

    private func changeBoard(_ id: Int64, _ change: (inout Board) -> Void) {
        if let i = boards.firstIndex(where: { $0.id == id }) { change(&boards[i]) }
    }

    private func changeTile(_ id: Int64, _ change: (inout Tile) -> Void) {
        if let i = tiles.firstIndex(where: { $0.id == id }) { change(&tiles[i]) }
    }

    // MARK: Boards

    /// Adds a board and shows it. Returns its id so the caller can offer a rename.
    @discardableResult
    func addBoard() -> Int64? {
        var id: Int64?
        let taken = Set(boards.map(\.name))
        var name = "New Board", n = 2
        while taken.contains(name) { name = "New Board \(n)"; n += 1 }
        // Written here, as the new board's id is needed straight away. Adding a board is rare.
        do { id = try database.pool.write { try Boards.addBoard(named: name, $0) } } catch { NSLog("Seshat dashboard: \(error)") }
        readBoards()
        currentID = id
        return id
    }

    func rename(_ board: Int64, to name: String) {
        changeBoard(board) { $0.name = name }
        write({ try Boards.rename(board: board, to: name, $0) }, then: readBoards)
    }

    func remove(_ board: Int64) {
        guard boards.count > 1 else { return }
        let index = boards.firstIndex { $0.id == board } ?? 0
        boards.removeAll { $0.id == board }
        if currentID == board { currentID = boards[max(0, min(index, boards.count - 1))].id }
        write({ try Boards.remove(board: board, $0) }, then: readBoards)
    }

    func move(_ board: Int64, by offset: Int) {
        guard let i = boards.firstIndex(where: { $0.id == board }) else { return }
        let to = i + offset
        if boards.indices.contains(to) { boards.swapAt(i, to) }
        write({ try Boards.move(board: board, to: to, $0) }, then: readBoards)
    }

    var range: ChartRange {
        get { current.flatMap { ChartRange(rawValue: $0.range) } ?? .month }
        set {
            guard let id = currentID else { return }
            changeBoard(id) { $0.range = newValue.rawValue }
            write({ try Boards.setRange(board: id, newValue.rawValue, $0) }, then: readBoards)
        }
    }

    var sourceID: Int64? {
        get { current?.sourceID }
        set {
            guard let id = currentID else { return }
            changeBoard(id) { $0.sourceID = newValue }
            write({ try Boards.setSource(board: id, newValue, $0) }, then: readBoards)
        }
    }

    var sourceLabel: String {
        guard let id = sourceID else { return "Sources: Merged" }
        return "Sources: " + (sources.first { $0.id == id }?.name ?? "One Source")
    }

    // MARK: Tiles

    func add(measureID: Int64, to board: Int64? = nil) {
        guard let target = board ?? currentID else { return }
        write({ try Boards.append(measureID: measureID, to: target, $0) }) { [self] in
            if target == currentID { loadTiles() }
        }
    }

    func remove(tile: Int64) {
        tiles.removeAll { $0.id == tile }
        write({ try Boards.remove(tile: tile, $0) }, then: loadTiles)
    }

    func resize(_ tile: Tile) {
        let (w, h) = tile.nextSize
        changeTile(tile.id) { $0.width = w; $0.height = h }
        write({ try Boards.resize(tile: tile.id, width: w, height: h, $0) }, then: loadTiles)
    }

    /// Dragging a tile's resize handle: shows the new size at once, and writes it when `save`
    /// is set, at the end of the drag.
    func setSize(_ id: Int64, width: Int, height: Int, save: Bool) {
        let w = min(max(1, width), Tile.maxWidth), h = min(max(1, height), Tile.maxHeight)
        changeTile(id) { if $0.width != w || $0.height != h { $0.width = w; $0.height = h } }
        if save { write({ try Boards.resize(tile: id, width: w, height: h, $0) }, then: loadTiles) }
    }

    func pin(_ tile: Tile, _ range: ChartRange?) {
        changeTile(tile.id) { $0.pinnedRange = range?.rawValue }
        write({ try Boards.pin(tile: tile.id, range: range?.rawValue, $0) }, then: loadTiles)
    }

    /// While dragging: puts the dragged tile where `target` is, and the others make room.
    func moveDragged(onto target: Int64) {
        guard let d = dragging, d != target,
              let from = tiles.firstIndex(where: { $0.id == d }),
              let to = tiles.firstIndex(where: { $0.id == target }) else { return }
        var t = tiles
        let item = t.remove(at: from)
        t.insert(item, at: to)
        tiles = t
        let ids = t.map(\.id)
        write { try Boards.setOrder(ids, $0) }
    }

    /// The range a tile shows: its pinned range, or the board's.
    func range(for tile: Tile) -> ChartRange {
        tile.pinnedRange.flatMap(ChartRange.init(rawValue:)) ?? range
    }
}

extension ChartRange {
    /// For the pinned label: "1 Year", "30 Days".
    var longName: String {
        switch self {
        case .week: "7 Days"
        case .month: "30 Days"
        case .quarter: "90 Days"
        case .year: "1 Year"
        case .all: "All Time"
        }
    }
}

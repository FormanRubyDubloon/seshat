import Foundation
import GRDB

/// Re-merges every metric in the background, after an import or a change to the sources' order.
///
/// Each metric is merged and its chart summaries rebuilt in one short write of its own, so a chart
/// keeps showing the old figures until that metric's new ones are written, then changes all at
/// once; and the app's own writes only ever wait for one metric. Metrics on the dashboard go first.
/// A request while a run is going starts it again from the top, once the metric in hand is done.
public final class Remerger: @unchecked Sendable {
    public struct Progress: Sendable, Equatable {
        public var done: Int
        public var total: Int
        public init(done: Int, total: Int) { self.done = done; self.total = total }
    }

    private let database: AppDatabase
    private let lock = NSLock()
    private var running = false
    private var again = false
    /// Called on the merging thread after each metric is written.
    public var onMerged: (@Sendable (_ measureID: Int64, Progress) -> Void)?
    /// Called on the merging thread when every metric is done and no new request is waiting.
    public var onFinished: (@Sendable (_ seconds: Double, _ error: Error?) -> Void)?

    public init(database: AppDatabase) {
        self.database = database
    }

    /// Starts a re-merge, or restarts the one going.
    public func request() {
        lock.lock()
        if running { again = true; lock.unlock(); return }
        running = true
        lock.unlock()
        let thread = Thread { [self] in loop() }
        thread.name = "Seshat re-merge"
        thread.qualityOfService = .utility
        thread.start()
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func loop() {
        let started = Date()
        var failure: Error?
        while true {
            lock.lock(); again = false; lock.unlock()
            do { try Self.run(database, onMerged: onMerged, shouldRestart: { [self] in lock.lock(); defer { lock.unlock() }; return again }) }
            catch { failure = error }
            lock.lock()
            if again { lock.unlock(); continue }
            running = false
            lock.unlock()
            break
        }
        onFinished?(Date().timeIntervalSince(started), failure)
    }

    /// Re-merges every metric on the calling thread, dashboard metrics first.
    public static func run(_ database: AppDatabase,
                           onMerged: ((Int64, Progress) -> Void)? = nil,
                           shouldRestart: () -> Bool = { false }) throws {
        let ids = try database.pool.write { db -> [Int64] in
            // Metrics that no longer have records keep nothing.
            try db.execute(sql: "DELETE FROM merged WHERE measure_id NOT IN (SELECT measure_id FROM measure_devices)")
            try db.execute(sql: "DELETE FROM summaries WHERE measure_id NOT IN (SELECT measure_id FROM measure_devices)")
            return try queue(db)
        }
        for (i, id) in ids.enumerated() {
            if shouldRestart() { return }
            try database.pool.write { db in
                try Merger.merge(measureID: id, db)
                try Summaries.build(measureID: id, db)
            }
            onMerged?(id, Progress(done: i + 1, total: ids.count))
        }
    }

    /// The metrics to merge, in order: those on the dashboard's boards (board by board, tile by
    /// tile), then the rest, most records first.
    public static func queue(_ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT m.id FROM measures m
            JOIN (SELECT measure_id, sum(record_count) AS n FROM measure_devices GROUP BY measure_id) c ON c.measure_id = m.id
            LEFT JOIN (SELECT t.measure_id, min(b.position * 100000 + t.position) AS place
                       FROM tiles t JOIN boards b ON b.id = t.board_id GROUP BY t.measure_id) d ON d.measure_id = m.id
            WHERE m.kind != 'correlation'
            ORDER BY d.place IS NULL, d.place, c.n DESC, m.id
            """)
    }
}

import Foundation
import GRDB

/// A bounded hand-off between reader threads and the database writer.
final class BlockingQueue<T> {
    private let condition = NSCondition()
    private var items: [T] = []
    private let capacity: Int
    private var closed = false

    init(capacity: Int) { self.capacity = capacity }

    /// Returns false if the queue was closed, so the producer should stop.
    @discardableResult
    func put(_ item: T) -> Bool {
        condition.lock(); defer { condition.unlock() }
        while items.count >= capacity && !closed { condition.wait() }
        if closed { return false }
        items.append(item)
        condition.broadcast()
        return true
    }

    func take() -> T? {
        condition.lock(); defer { condition.unlock() }
        while items.isEmpty && !closed { condition.wait() }
        if items.isEmpty { return nil }
        let item = items.removeFirst()
        condition.broadcast()
        return item
    }

    func close() {
        condition.lock(); closed = true; condition.broadcast(); condition.unlock()
    }
}

/// Something left out of an import, shown on the finished screen.
public struct SkippedItem: Codable, Sendable, Hashable {
    public var what: String
    public var count: Int?
}

/// Imports Apple's full Health export into the database.
///
/// export.xml is decompressed and parsed as a stream on one thread, routes and ECGs are read on a
/// second, and a third writes everything to SQLite in batches. Each batch is committed with a
/// checkpoint, so an import that is interrupted can carry on. Records already held are skipped by
/// the database's duplicate rule, so running the same export twice adds nothing.
public final class HealthImporter: @unchecked Sendable {
    public let database: AppDatabase
    public let progress: ImportProgress

    public init(database: AppDatabase, progress: ImportProgress = ImportProgress()) {
        self.database = database
        self.progress = progress
    }

    /// Checks a file before anything is written, so the drop area can say what's wrong.
    public static func validate(_ url: URL) throws {
        _ = try ExportSource(url: url)
    }

    /// An import that was still running when the app last quit.
    public static func interruptedImport(in database: AppDatabase) throws -> ImportRecord? {
        try database.pool.read { db in
            try ImportRecord.fetchOne(db, sql: "SELECT * FROM imports WHERE status = 'running' AND kind = 'export' ORDER BY id DESC LIMIT 1")
        }
    }

    /// Removes an import and everything it added.
    public static func discard(importID: Int64, in database: AppDatabase) throws {
        try database.pool.write { db in
            // One statement at a time: GRDB binds arguments to a single statement.
            for sql in [
                "DELETE FROM route_points WHERE route_id IN (SELECT id FROM routes WHERE import_id = ?)",
                "DELETE FROM routes WHERE import_id = ?",
                "DELETE FROM records WHERE import_id = ?",
                "DELETE FROM workouts WHERE import_id = ?",
                "DELETE FROM correlations WHERE import_id = ?",
                "DELETE FROM activity_summaries WHERE import_id = ?",
                "DELETE FROM ecgs WHERE import_id = ?",
                "DELETE FROM imports WHERE id = ?",
            ] {
                try db.execute(sql: sql, arguments: [importID])
            }
            try Self.refreshMeasureSources(db)
            try Merger.mergeAll(db)
            try Summaries.buildAll(db)
            try Boards.createStartingBoards(db)
        }
    }

    /// Runs a whole import on the calling thread. Throws `CancellationError` if cancelled, after
    /// removing what this import added.
    @discardableResult
    public func run(url: URL, resuming resumeID: Int64? = nil) throws -> ImportRecord {
        let started = Date()
        progress.update { $0.startedAt = started }
        progress.setStage(.unpacking, .working)

        // 1. Open and check the export.
        let source = try ExportSource(url: url)
        try checkDiskSpace(for: source)
        let fileSize = Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.int64Value ?? 0)

        var resumeRow: Row?
        let importID: Int64 = try database.pool.write { db in
            if let resumeID, let row = try Row.fetchOne(db, sql: "SELECT * FROM imports WHERE id = ?", arguments: [resumeID]) {
                resumeRow = row
                return resumeID
            }
            try db.execute(sql: """
                INSERT INTO imports (kind, file_path, file_size, started_at, status) VALUES ('export', ?, ?, ?, 'running')
                """, arguments: [url.path, fileSize, started.timeIntervalSince1970])
            return db.lastInsertedRowID
        }
        let skipThrough: Int = resumeRow?["checkpoint"] ?? 0
        let alreadyRead: Int = resumeRow?["records_read"] ?? 0
        progress.update {
            $0.importID = importID
            $0.bytesTotal = source.exportXMLSize
            $0.routesTotal = source.routeFiles.count
        }
        progress.setStage(.unpacking, .done)

        do {
            let result = try runPipeline(source: source, importID: importID, skipThrough: skipThrough, resumeRow: resumeRow)
            try finish(importID: importID, source: source, reader: result, started: started, previousRead: alreadyRead)
        } catch {
            if error is CancellationError || progress.isCancelled {
                try? Self.discard(importID: importID, in: database)
                throw CancellationError()
            }
            try? Self.discard(importID: importID, in: database)
            throw error
        }
        return try database.pool.read { db in try ImportRecord.fetchOne(db, key: importID)! }
    }

    private func checkDiskSpace(for source: ExportSource) throws {
        let dir = database.url.deletingLastPathComponent()
        let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return }
        // The database comes to about 40% of the size of export.xml (800 MB for a 2 GB file), plus room for the write-ahead log.
        let needed = Int64(Double(source.exportXMLSize) * 0.5) + 512 * 1024 * 1024
        if available < needed { throw ImportError.notEnoughSpace(needed: needed, available: available) }
    }

    private struct PipelineResult {
        var recordsRead: Int
        var invalidRecords: Int
        var xmlErrors: Int
        var firstXMLError: String?
        var otherElements: [String: Int]
        var routesFailed: Int
        var ecgsFailed: Int
    }

    private func runPipeline(source: ExportSource, importID: Int64, skipThrough: Int, resumeRow: Row?) throws -> PipelineResult {
        let queue = BlockingQueue<ParseBatch>(capacity: 6)
        let progress = self.progress
        var writerError: Error?
        let writerDone = DispatchSemaphore(value: 0)

        // Writer thread
        let database = self.database
        let writerThread = Thread {
            defer { writerDone.signal() }
            do {
                try database.pool.writeWithoutTransaction { db in
                    let writer = try RecordWriter(db: db, importID: importID, progress: progress, resumeFrom: resumeRow)
                    while let batch = queue.take() {
                        try writer.write(batch)
                    }
                }
            } catch {
                writerError = error
                queue.close()
            }
        }
        writerThread.name = "Seshat import writer"
        writerThread.qualityOfService = .userInitiated
        writerThread.start()

        // Routes and ECGs thread
        var routesFailed = 0, ecgsFailed = 0
        var sideError: Error?
        let sideDone = DispatchSemaphore(value: 0)
        let known = try database.pool.read { db in Set(try String.fetchAll(db, sql: "SELECT file FROM routes")) }
        let sideThread = Thread {
            defer { sideDone.signal() }
            do {
                progress.setStage(.workoutsAndRoutes, .working)
                let readFile = try source.makeFileReader()
                var batch = ParseBatch()
                var done = 0
                for path in source.routeFiles {
                    if progress.isCancelled { return }
                    let name = ExportSource.fileName(path)
                    if !known.contains(name) {
                        do {
                            let route = GPXReader.read(try readFile(path), file: name)
                            if route.points.isEmpty { routesFailed += 1 } else { batch.routes.append(route) }
                        } catch { routesFailed += 1 }
                    }
                    done += 1
                    let d = done
                    progress.update { $0.routesDone = d }
                    if batch.routes.count >= 25 {
                        guard queue.put(batch) else { return }
                        batch = ParseBatch()
                    }
                }
                for path in source.ecgFiles {
                    if progress.isCancelled { return }
                    if let data = try? readFile(path), let ecg = ECGReader.read(data, file: ExportSource.fileName(path)) {
                        batch.ecgs.append(ecg)
                    } else {
                        ecgsFailed += 1
                    }
                }
                if !batch.isEmpty { queue.put(batch) }
            } catch {
                sideError = error
            }
        }
        sideThread.name = "Seshat import routes"
        sideThread.qualityOfService = .userInitiated

        // export.xml on this thread
        progress.setStage(.records, .working)
        sideThread.start()
        var stopped = false
        let reader = HealthXMLReader(skipThrough: skipThrough) { batch in
            if !queue.put(batch) { stopped = true }
        }
        let parser = SAXPushParser(handler: reader)
        var bytes: Int64 = 0
        var xmlError: Error?
        do {
            try source.streamExportXML { chunk in
                if progress.isCancelled || stopped { throw CancellationError() }
                parser.feed(chunk)
                bytes += Int64(chunk.count)
                let b = bytes, read = reader.ordinal
                progress.update { $0.bytesRead = b; $0.recordsRead = read }
            }
            parser.finish()
            reader.flush()
        } catch {
            xmlError = error
        }
        progress.setStage(.records, .done)

        sideDone.wait()
        queue.close()
        writerDone.wait()

        if progress.isCancelled { throw CancellationError() }
        if let writerError { throw writerError }
        if let xmlError { throw xmlError }
        if let sideError { throw sideError }
        progress.setStage(.workoutsAndRoutes, .done)

        return PipelineResult(recordsRead: reader.ordinal, invalidRecords: reader.invalidRecords,
                              xmlErrors: parser.errorCount, firstXMLError: parser.firstError,
                              otherElements: reader.otherElements, routesFailed: routesFailed, ecgsFailed: ecgsFailed)
    }

    private func finish(importID: Int64, source: ExportSource, reader r: PipelineResult, started: Date, previousRead: Int) throws {
        progress.setStage(.merging, .working)
        try database.pool.write { db in
            try FeedImporter.handOver(toExport: importID, db)
            try Self.refreshMeasureSources(db)
            try Merger.mergeAll(db)
        }
        progress.setStage(.merging, .done)

        progress.setStage(.summaries, .working)
        try database.pool.write { db in try Summaries.buildAll(db) }
        var skipped: [SkippedItem] = []
        if source.hasClinicalCopy {
            skipped.append(SkippedItem(what: "The clinical copy of the export (export_cda.xml), which repeats the same data."))
        }
        if r.otherElements["Me"] != nil {
            skipped.append(SkippedItem(what: "Personal details from the Health profile, such as date of birth."))
        }
        for (name, count) in r.otherElements.sorted(by: { $0.key < $1.key }) where name != "Me" {
            skipped.append(SkippedItem(what: "\(name) entries, which have no place in the app yet.", count: count))
        }
        if r.invalidRecords > 0 {
            skipped.append(SkippedItem(what: "Records missing a type, source or date.", count: r.invalidRecords))
        }
        if r.xmlErrors > 0 {
            skipped.append(SkippedItem(what: "Damaged spots in export.xml were stepped over. First: \(r.firstXMLError ?? "unknown")", count: r.xmlErrors))
        }
        if r.routesFailed > 0 {
            skipped.append(SkippedItem(what: "Workout routes that couldn't be read or held no points.", count: r.routesFailed))
        }
        if r.ecgsFailed > 0 {
            skipped.append(SkippedItem(what: "Heart recordings (ECGs) that couldn't be read.", count: r.ecgsFailed))
        }
        let skippedJSON = String(decoding: try JSONEncoder().encode(skipped), as: UTF8.self)

        let finishedAt = Date()
        try database.pool.write { db in
            try db.execute(sql: """
                UPDATE imports SET status = 'finished', finished_at = ?, seconds = ?, records_read = ?, skipped = ?
                WHERE id = ?
                """, arguments: [finishedAt.timeIntervalSince1970, finishedAt.timeIntervalSince(started),
                                 max(r.recordsRead, previousRead), skippedJSON, importID])
        }
        try database.pool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA optimize") }
        progress.setStage(.summaries, .done)
    }

    /// Record counts and dates per measure and source, and each source's kind.
    static func refreshMeasureSources(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM measure_sources;
            INSERT INTO measure_sources (measure_id, source_id, record_count, first, last)
              SELECT measure_id, source_id, count(*), min(start), max(end) FROM records GROUP BY measure_id, source_id;
            """)
        // A source is a watch or a phone when most of its records name such a device; otherwise an app.
        let rows = try Row.fetchAll(db, sql: """
            SELECT r.source_id AS source, d.model AS model, count(*) AS n
            FROM records r JOIN devices d ON d.id = r.device_id
            GROUP BY r.source_id, d.model
            """)
        var best: [Int64: (String, Int)] = [:]
        for row in rows {
            let source: Int64 = row["source"]
            let model: String = row["model"] ?? ""
            let n: Int = row["n"]
            let kind = model.contains("Watch") ? "watch" : model.contains("iPhone") ? "phone" : "app"
            if kind == "app" { continue }
            if (best[source]?.1 ?? 0) < n { best[source] = (kind, n) }
        }
        let totals = try Row.fetchAll(db, sql: "SELECT source_id, sum(record_count) AS n FROM measure_sources GROUP BY source_id")
        for row in totals {
            let source: Int64 = row["source_id"]
            let total: Int = row["n"]
            let kind = best[source].flatMap { $0.1 * 2 >= total ? $0.0 : nil } ?? "app"
            try db.execute(sql: "UPDATE sources SET kind = ? WHERE id = ?", arguments: [kind, source])
        }
    }
}

/// One row of the imports log.
public struct ImportRecord: Codable, FetchableRecord, TableRecord, Sendable, Identifiable {
    public static let databaseTableName = "imports"
    public var id: Int64
    public var kind: String
    public var file_path: String
    public var file_size: Int64
    public var export_date: Int64?
    public var started_at: Double
    public var finished_at: Double?
    public var status: String
    public var checkpoint: Int
    public var records_read: Int
    public var records_added: Int
    public var records_held: Int
    public var workouts_added: Int
    public var routes_added: Int
    public var ecgs_added: Int
    public var skipped: String?
    public var error: String?
    public var seconds: Double?
    public var file_modified: Double?

    public var skippedItems: [SkippedItem] {
        guard let skipped else { return [] }
        return (try? JSONDecoder().decode([SkippedItem].self, from: Data(skipped.utf8))) ?? []
    }
}

import CryptoKit
import Foundation
import GRDB

/// One feed's folder and where its data runs to.
public struct FeedRow: Sendable, Identifiable, Hashable {
    public var id: FeedKind { kind }
    public var kind: FeedKind
    public var folder: URL?
    public var dataUpTo: Date?
}

/// A file in a feed's folder that is new, or whose contents changed since it was last looked at.
public struct FeedCandidate: Sendable, Hashable {
    public var feed: FeedKind
    public var url: URL
    public var size: Int64
    public var modified: Double
    public var digest: String
}

/// Watching the feeds' folders (third brief, section 6, "Watching the folders" and "Checking a
/// file is the right kind").
///
/// Health Auto Export keeps one file a week and rewrites it each day, so a file is imported again
/// whenever its contents change, and not when only its date does. What each file held when last
/// looked at is kept in `feed_files` as a SHA-256 of its bytes.
public enum FeedFolders {
    // MARK: Folders

    public static func all(in database: AppDatabase) throws -> [FeedRow] {
        try database.pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT kind, folder, data_up_to FROM feeds")
            let byKind = Dictionary(uniqueKeysWithValues: rows.compactMap { r -> (FeedKind, Row)? in
                FeedKind(rawValue: r["kind"]).map { ($0, r) }
            })
            return FeedKind.allCases.map { k in
                let r = byKind[k]
                return FeedRow(kind: k, folder: (r?["folder"] as String?).map { URL(fileURLWithPath: $0) },
                               dataUpTo: (r?["data_up_to"] as Int64?).map { Date(timeIntervalSince1970: TimeInterval($0)) })
            }
        }
    }

    public static func setFolder(_ kind: FeedKind, _ url: URL?, in database: AppDatabase) throws {
        try database.pool.write { db in
            try db.execute(sql: "INSERT INTO feeds (kind, folder) VALUES (?, ?) ON CONFLICT(kind) DO UPDATE SET folder = excluded.folder",
                           arguments: [kind.rawValue, url?.path])
        }
    }

    // MARK: Finding new and changed files

    /// How long a file must go unchanged before it is read: Health Auto Export writes a file in
    /// more than one go, and iCloud Drive can show a file before it has all arrived.
    public static var settleTime: TimeInterval = 5

    /// JSON files in the feed's folder that are new or whose contents changed, oldest first. A file
    /// that failed is tried again only when asked, or once it changes. Files still arriving are
    /// left for a later look.
    public static func pending(_ feed: FeedKind, in folder: URL, database: AppDatabase, retryFailed: Bool,
                               now: Date = Date()) throws -> [FeedCandidate] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isUbiquitousItemKey,
                                      .ubiquitousItemDownloadingStatusKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])
        // iCloud Drive may hold a file only as a placeholder until it's asked for.
        for u in urls where u.lastPathComponent.hasPrefix(".") && u.pathExtension == "icloud" {
            var name = u.deletingPathExtension().lastPathComponent
            name.removeFirst()
            try? FileManager.default.startDownloadingUbiquitousItem(at: folder.appendingPathComponent(name))
        }
        let seen: [String: Row] = try database.pool.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT path, size, modified, digest, result FROM feed_files WHERE feed = ?",
                                        arguments: [feed.rawValue]).map { ($0["path"] as String, $0) },
                       uniquingKeysWith: { a, _ in a })
        }
        var out: [FeedCandidate] = []
        for u in urls where u.pathExtension.lowercased() == "json" && !u.lastPathComponent.hasPrefix(".") {
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isUbiquitousItem == true, v.ubiquitousItemDownloadingStatus != .current {
                try? FileManager.default.startDownloadingUbiquitousItem(at: u)
                continue
            }
            let size = Int64(v.fileSize ?? 0)
            let modified = (v.contentModificationDate ?? .distantPast).timeIntervalSince1970
            if size == 0 || now.timeIntervalSince1970 - modified < settleTime { continue }
            let before = seen[u.path]
            let retry = retryFailed && before?["result"] as String? == "failed"
            let waiting = before?["result"] as String? == "waiting" && feed.isRead
            if let before, !retry, !waiting, before["size"] as Int64 == size, abs((before["modified"] as Double) - modified) < 1 {
                continue    // untouched since it was last looked at
            }
            let digest = try digest(of: u)
            if let before, !retry, !waiting, before["digest"] as String == digest {
                // Only its date changed: note the new date, and leave it.
                try database.pool.write { db in
                    try db.execute(sql: "UPDATE feed_files SET size = ?, modified = ? WHERE path = ?", arguments: [size, modified, u.path])
                }
                continue
            }
            out.append(FeedCandidate(feed: feed, url: u, size: size, modified: modified, digest: digest))
        }
        return out.sorted { $0.modified < $1.modified }
    }

    /// SHA-256 of a file's bytes, read in pieces.
    public static func digest(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Handling one file

    public enum Outcome: Equatable, Sendable {
        /// Imported: the import's row in `imports`.
        case imported(Int64)
        /// Not imported, and left where it is: the reason, in plain words.
        case refused(String)
        /// The right kind, for a feed whose files aren't read yet.
        case waiting
        case failed(String)
    }

    /// Checks a file is the right kind for its folder, and imports it if so. A file of the wrong
    /// kind is not imported and is left where it is; the import list says what it is.
    @discardableResult
    public static func handle(_ c: FeedCandidate, in database: AppDatabase) throws -> Outcome {
        let contents: FileContents
        do {
            contents = try FeedFileKind.of(c.url)
        } catch {
            try remember(c, contents: nil, result: "failed", importID: nil, database)
            return .failed(error.localizedDescription)
        }
        if contents != .kind(c.feed) {
            let reason = refusal(contents, for: c.feed)
            let id = try database.pool.write { db -> Int64 in
                try db.execute(sql: """
                    INSERT INTO imports (kind, feed, file_path, file_size, file_modified, started_at, finished_at, status, reason)
                    VALUES ('feed', ?, ?, ?, ?, ?, ?, 'refused', ?)
                    """, arguments: [c.feed.rawValue, c.url.path, c.size, c.modified, Date().timeIntervalSince1970,
                                     Date().timeIntervalSince1970, reason])
                return db.lastInsertedRowID
            }
            try remember(c, contents: contents, result: "refused", importID: id, database)
            return .refused(reason)
        }
        guard c.feed.isRead else {
            try remember(c, contents: contents, result: "waiting", importID: nil, database)
            return .waiting
        }
        let r: ImportRecord
        switch c.feed {
        case .records: r = try FeedImporter.importFile(c.url, feed: .records, into: database)
        case .totals: r = try TotalsImporter.importFile(c.url, into: database)
        case .workouts: r = try WorkoutsImporter.importFile(c.url, into: database)
        case .mind: r = try MindImporter.importFile(c.url, into: database)
        }
        try remember(c, contents: contents, result: r.status == "failed" ? "failed" : "imported", importID: r.id, database)
        return r.status == "failed" ? .failed(r.error ?? "") : .imported(r.id)
    }

    /// Why a file is not imported, in plain words.
    public static func refusal(_ contents: FileContents, for feed: FeedKind) -> String {
        switch contents {
        case .dailySummary:
            return "This Health Metrics file is summarised by day. In Health Auto Export, set Time Grouping to Hours for the Totals automation."
        case .unknown:
            return "This isn't a Health Auto Export file, so it was left alone."
        case .kind:
            return "This is \(contents.title), not \(FileContents.kind(feed).title). It was left where it is: check which folder each automation saves to."
        }
    }

    static func remember(_ c: FeedCandidate, contents: FileContents?, result: String, importID: Int64?, _ database: AppDatabase) throws {
        let what: String? = contents.map {
            switch $0 {
            case .kind(let k): k.rawValue
            case .dailySummary: "daily"
            case .unknown: "unknown"
            }
        }
        try database.pool.write { db in
            try db.execute(sql: """
                INSERT INTO feed_files (feed, path, size, modified, digest, contents, result, import_id, seen_at)
                VALUES (?,?,?,?,?,?,?,?,?)
                ON CONFLICT(path) DO UPDATE SET feed = excluded.feed, size = excluded.size, modified = excluded.modified,
                  digest = excluded.digest, contents = excluded.contents, result = excluded.result,
                  import_id = excluded.import_id, seen_at = excluded.seen_at
                """, arguments: [c.feed.rawValue, c.url.path, c.size, c.modified, c.digest, what, result, importID,
                                 Date().timeIntervalSince1970])
        }
    }

    /// Looks in every feed's folder and handles what's new or changed: what "Import Now" and the
    /// folder watcher do. Returns the outcome for each file handled.
    public static func scan(_ database: AppDatabase, retryFailed: Bool = false, now: Date = Date()) throws -> [(FeedCandidate, Outcome)] {
        var out: [(FeedCandidate, Outcome)] = []
        for row in try all(in: database) {
            guard let folder = row.folder else { continue }
            for c in try pending(row.kind, in: folder, database: database, retryFailed: retryFailed, now: now) {
                out.append((c, try handle(c, in: database)))
            }
        }
        return out
    }
}

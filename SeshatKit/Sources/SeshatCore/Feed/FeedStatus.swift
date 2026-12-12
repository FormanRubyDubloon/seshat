import Foundation
import GRDB

/// Where each feed stands, as the Ongoing feeds screen shows it (third brief, CONN-06A).
public enum FeedStatus: Equatable, Sendable {
    case upToDate
    /// No file has changed in the folder for this many whole days.
    case quiet(days: Int)
    case paused
    /// No folder chosen, or one chosen that no file has arrived in yet.
    case notSetUp
    case folderNotFound

    public var title: String {
        switch self {
        case .upToDate: "Up to date"
        case .quiet(let d): "Quiet for \(d) day\(d == 1 ? "" : "s")"
        case .paused: "Paused"
        case .notSetUp: "Not set up"
        case .folderNotFound: "Folder not found"
        }
    }

    /// The feed isn't bringing new data in.
    public var isBehind: Bool {
        switch self {
        case .quiet, .folderNotFound: true
        default: false
        }
    }
}

/// One feed, with its folder, how far its data runs and its status.
public struct FeedState: Sendable, Identifiable, Hashable {
    public var id: FeedKind { kind }
    public var kind: FeedKind
    public var folder: URL?
    public var dataUpTo: Date?
    /// When a file in the folder last changed, by its date on disk.
    public var lastFile: Date?
    public var status: FeedStatus

    public static func == (a: FeedState, b: FeedState) -> Bool {
        a.kind == b.kind && a.folder == b.folder && a.dataUpTo == b.dataUpTo && a.lastFile == b.lastFile && a.status == b.status
    }
    public func hash(into h: inout Hasher) { h.combine(kind) }
}

/// One row of the recent imports table.
public struct FeedImportRow: Sendable, Identifiable {
    public var id: Int64 { record.id }
    public var record: ImportRecord
    /// The first time this file was looked at; otherwise it changed since.
    public var isNew: Bool
    /// A later look at the same file went better, so trying again is no longer offered.
    public var superseded: Bool

    public var feed: FeedKind { record.feed.flatMap(FeedKind.init(rawValue:)) ?? .records }

    /// "Week 50" for Health Auto Export's weekly files; otherwise the file's name.
    public var fileTitle: String {
        let name = URL(fileURLWithPath: record.file_path).deletingPathExtension().lastPathComponent
        let parts = name.split(separator: "-")
        if parts.count == 3, parts[0] == "HealthAutoExport", parts[1].count == 4, let w = Int(parts[2]) { return "Week \(w)" }
        return URL(fileURLWithPath: record.file_path).lastPathComponent
    }

    /// What the file added, in the feed's own terms.
    public var added: String {
        guard record.status == "finished" else { return "None" }
        let n = feed == .totals ? record.records_added - replaced : feed == .workouts ? record.workouts_added : record.records_added
        return n == 0 ? "None" : Self.count(n, feed.unit)
    }

    /// What it already had, and what it replaced.
    public var heldOrReplaced: String {
        guard record.status == "finished" else { return "None" }
        var parts: [String] = []
        if record.records_held > 0 { parts.append("\(Self.count(record.records_held, feed.unit)) already had") }
        if replaced > 0 { parts.append("\(Self.count(replaced, feed.unit)) replaced") }
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    var replaced: Int {
        record.skippedItems.first { $0.what.hasPrefix("Hours already held") || $0.what.hasPrefix("Entries changed") }?.count ?? 0
    }

    static func count(_ n: Int, _ unit: (String, String)) -> String { "\(n.formatted()) \(n == 1 ? unit.0 : unit.1)" }
}

extension FeedKind {
    /// What one of its rows is called.
    var unit: (String, String) {
        switch self {
        case .records: ("record", "records")
        case .totals: ("hour", "hours")
        case .workouts: ("workout", "workouts")
        case .mind: ("entry", "entries")
        }
    }

    /// What stops when this feed falls behind.
    public var stopsThere: String {
        switch self {
        case .records: "heart rate, sleep and the other readings stop there"
        case .totals: "steps, energy and distance stop there"
        case .workouts: "workouts stop there"
        case .mind: "mood entries stop there"
        }
    }
}

extension FeedFolders {
    /// A feed is quiet once no file has changed in its folder for this long: each automation runs once a day.
    public static let quietAfter: TimeInterval = 2 * 86400

    public static func states(in database: AppDatabase, paused: Bool, now: Date = Date()) throws -> [FeedState] {
        let rows = try all(in: database)
        let lastFiles: [String: Double] = try database.pool.read { db in
            Dictionary(try Row.fetchAll(db, sql: "SELECT feed, max(modified) AS m FROM feed_files GROUP BY feed")
                .map { ($0["feed"] as String, $0["m"] as Double) }, uniquingKeysWith: max)
        }
        return rows.map { r in
            let last = lastFiles[r.kind.rawValue].map { Date(timeIntervalSince1970: $0) }
            var isDir: ObjCBool = false
            let status: FeedStatus
            if let folder = r.folder {
                if !FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) || !isDir.boolValue {
                    status = .folderNotFound
                } else if paused {
                    status = .paused
                } else if let last {
                    let gone = now.timeIntervalSince(last)
                    status = gone >= quietAfter ? .quiet(days: Int(gone / 86400)) : .upToDate
                } else {
                    status = .notSetUp
                }
            } else {
                status = .notSetUp
            }
            return FeedState(kind: r.kind, folder: r.folder, dataUpTo: r.dataUpTo, lastFile: last, status: status)
        }
    }

    /// The recent imports table: every feed's files, newest first.
    public static func recentImports(in database: AppDatabase, limit: Int = 20) throws -> [FeedImportRow] {
        try database.pool.read { db in
            let records = try ImportRecord.fetchAll(db, sql: "SELECT * FROM imports WHERE kind = 'feed' ORDER BY id DESC LIMIT ?", arguments: [limit])
            return try records.map { r in
                let earlier = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM imports WHERE kind = 'feed' AND file_path = ? AND id < ?)",
                                                arguments: [r.file_path, r.id]) ?? false
                let later = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS (SELECT 1 FROM imports WHERE kind = 'feed' AND file_path = ? AND id > ? AND status != 'failed')
                    """, arguments: [r.file_path, r.id]) ?? false
                return FeedImportRow(record: r, isNew: !earlier, superseded: later)
            }
        }
    }

    /// Forgets what a file held, so the next look reads it again: "Try again".
    public static func forget(_ path: String, in database: AppDatabase) throws {
        try database.pool.write { db in try db.execute(sql: "DELETE FROM feed_files WHERE path = ?", arguments: [path]) }
    }
}

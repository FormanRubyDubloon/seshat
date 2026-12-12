import SwiftUI
import AppKit
import SeshatCore

/// The ongoing feed: watches the folder of each of Health Auto Export's four automations and
/// handles each new or rewritten file by itself (third brief, step 1).
@MainActor @Observable
final class FeedModel {
    private(set) var feeds: [FeedRow] = []
    private(set) var paused = UserDefaults.standard.bool(forKey: "feedPaused")
    private(set) var recent: [ImportRecord] = []
    private(set) var joinedAt: Date?
    private(set) var busy = false
    private(set) var folderError: String?

    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private let changed: () -> Void
    @ObservationIgnored private var watchers: [DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var again = false

    /// `changed` runs on the main thread when a file added or removed records.
    init(database: AppDatabase, changed: @escaping () -> Void) {
        self.database = database
        self.changed = changed
        // The one folder of the first feed is now the Records feed's.
        if let old = UserDefaults.standard.string(forKey: "feedFolder") {
            if (try? FeedFolders.all(in: database).first { $0.kind == .records }?.folder) == nil {
                try? FeedFolders.setFolder(.records, URL(fileURLWithPath: old), in: database)
            }
            UserDefaults.standard.removeObject(forKey: "feedFolder")
        }
        reload()
        watch()
    }

    var anyFolder: Bool { feeds.contains { $0.folder != nil } }
    var isOn: Bool { anyFolder && !paused }

    func folder(_ kind: FeedKind) -> URL? { feeds.first { $0.kind == kind }?.folder }

    func reload() {
        feeds = (try? FeedFolders.all(in: database)) ?? []
        recent = (try? FeedImporter.recent(in: database)) ?? []
        joinedAt = try? FeedImporter.joinedAt(in: database)
    }

    func choose(_ kind: FeedKind, _ url: URL?) {
        try? FeedFolders.setFolder(kind, url, in: database)
        reload()
        watch()
    }

    func setPaused(_ on: Bool) {
        paused = on
        UserDefaults.standard.set(on, forKey: "feedPaused")
        watch()
    }

    /// Looks at every folder now, paused or not, and tries failed files again.
    func importNow() { scan(retryFailed: true) }

    /// Watches the folders for changes, and looks every minute as well: iCloud Drive doesn't always
    /// report a file it brings down, and a file still arriving is left for the next look.
    private func watch() {
        for w in watchers { w.cancel() }
        watchers = []
        timer?.invalidate(); timer = nil
        guard isOn else { return }
        for folder in Set(feeds.compactMap(\.folder)) {
            let fd = open(folder.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend], queue: .main)
            // Health Auto Export writes a file in more than one go, so wait for it to settle.
            source.setEventHandler { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + FeedFolders.settleTime + 1) { self?.scan(retryFailed: false) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watchers.append(source)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan(retryFailed: false) }
        }
        scan(retryFailed: false)
    }

    private func scan(retryFailed: Bool) {
        guard anyFolder else { return }
        if !retryFailed && paused { return }
        if busy { again = true; return }
        busy = true
        let database = database
        Task.detached(priority: .utility) {
            var changedAny = false
            var problem: String?
            for row in (try? FeedFolders.all(in: database)) ?? [] {
                guard let folder = row.folder else { continue }
                do {
                    for c in try FeedFolders.pending(row.kind, in: folder, database: database, retryFailed: retryFailed) {
                        if case .imported(let id) = try FeedFolders.handle(c, in: database),
                           let r = try? await database.pool.read({ try ImportRecord.fetchOne($0, key: id) }),
                           r.records_added > 0 || r.skippedItems.contains(where: { $0.what.hasPrefix("Records an earlier") }) {
                            changedAny = true
                        }
                        await MainActor.run { self.reload() }
                    }
                } catch {
                    problem = "Seshat can't read the \(row.kind.title) folder: \(error.localizedDescription)"
                }
            }
            await MainActor.run {
                self.folderError = problem
                self.busy = false
                self.reload()
                if changedAny { self.changed() }
                if self.again { self.again = false; self.scan(retryFailed: false) }
            }
        }
    }
}

/// CONN-06: the ongoing feed.
struct FeedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let feed = model.feed {
            FeedScreen(feed: feed)
        } else {
            ContentUnavailableView("Ongoing feed", systemImage: "arrow.triangle.2.circlepath",
                                   description: Text("The feed joins on to an Apple Health import. Import an export first."))
        }
    }
}

struct FeedScreen: View {
    let feed: FeedModel
    /// Set by the picture-taking mode: pictures of a window come out blank where a scroll view is.
    static var withoutScrolling = false

    var body: some View {
        if Self.withoutScrolling { page.frame(maxHeight: .infinity, alignment: .top) } else { ScrollView { page } }
    }

    private var page: some View {
            VStack(alignment: .leading, spacing: Theme.tileGap) {
                HStack {
                    Text("Ongoing feed").font(Theme.sectionTitle)
                    Spacer()
                    Button("Import Now") { feed.importNow() }.disabled(!feed.anyFolder || feed.busy)
                    Button(feed.paused ? "Resume" : "Pause") { feed.setPaused(!feed.paused) }.disabled(!feed.anyFolder)
                }
                Text("New data arrives from the phone through Health Auto Export. Each of its automations saves to a folder of its own; the app watches them and handles each new or rewritten file by itself.")
                    .font(Theme.body)
                folders
                if let e = feed.folderError {
                    Text(e).font(Theme.caption).foregroundStyle(Theme.error)
                }
                HStack(alignment: .top, spacing: Theme.tileGap) {
                    tile("Records feed", recordsStatus, recordsDetail)
                    tile("Joined to the full import at", feed.joinedAt.map(Self.when) ?? "No import yet",
                         "Older records in a feed file are matched and skipped")
                }
                recentTable
                Text("Each file is checked against its folder by what it holds, not its name. A file of the wrong kind is left where it is and listed here with the reason. Records, Totals, Workouts and State of Mind files are all imported. After the last full import, steps, energy and the other running totals come from the Totals feed, by the hour. A file that fails is kept, and Import Now tries it again.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            .padding(Theme.screenPadding)
    }

    private var folders: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(FeedKind.allCases) { kind in
                GridRow {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kind.title + (kind.isNeeded ? "" : " (optional)"))
                        Text(kind.carries).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .frame(width: 230, alignment: .leading)
                    Text(feed.folder(kind).map(Self.shortPath) ?? "None chosen")
                        .font(Theme.caption)
                        .foregroundStyle(feed.folder(kind) == nil ? Theme.textSecondary : Theme.text)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                        .help(feed.folder(kind)?.path ?? "")
                    Button("Choose…") { choose(kind) }
                }
            }
        }
    }

    private var recordsStatus: String {
        if feed.folder(.records) == nil { return "Not set up" }
        if feed.busy { return "Importing" }
        if feed.paused { return "Paused" }
        if feed.recent.first(where: { $0.feed == FeedKind.records.rawValue })?.status == "failed" { return "Last file failed" }
        return "Up to date"
    }

    private var recordsDetail: String {
        guard let last = feed.recent.first(where: { $0.feed == FeedKind.records.rawValue && $0.status != "refused" }) else {
            return feed.folder(.records) == nil ? "Choose the folder the Records automation saves to" : "No file yet"
        }
        return "Last file \(Self.when(Date(timeIntervalSince1970: last.started_at)))"
    }

    private func tile(_ label: String, _ value: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            Text(value).font(.system(size: 20, weight: .bold))
            Text(detail).font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.tilePadding)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
    }

    private var recentTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent imports").font(Theme.sectionTitle)
            if feed.recent.isEmpty {
                Text("No feed files imported yet.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("When"); Text("Feed"); Text("File"); Text("Records added"); Text("Already had"); Text("Result")
                    }
                    .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    Divider()
                    ForEach(feed.recent) { r in
                        GridRow {
                            Text(Self.when(Date(timeIntervalSince1970: r.started_at)))
                            Text(r.feed.flatMap(FeedKind.init(rawValue:))?.title ?? "Records")
                            Text(URL(fileURLWithPath: r.file_path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(r.records_added.formatted()).monospacedDigit()
                            Text(r.records_held.formatted()).monospacedDigit()
                            result(r)
                        }
                        .font(Theme.body)
                    }
                }
            }
        }
        .padding(Theme.tilePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
    }

    @ViewBuilder private func result(_ r: ImportRecord) -> some View {
        let notes = r.skippedItems.map { item in item.count.map { "\(item.what) (\($0.formatted()))" } ?? item.what }
        switch r.status {
        case "failed":
            Text("File could not be read").foregroundStyle(Theme.error).help(r.error ?? "")
        case "refused":
            Text("Not imported").foregroundStyle(Theme.error).help(r.reason ?? "")
        case "running":
            Text("Importing")
        default:
            Text(notes.isEmpty ? "Imported" : "Imported, \(notes.count) note\(notes.count == 1 ? "" : "s")")
                .help(notes.joined(separator: "\n"))
        }
    }

    private func choose(_ kind: FeedKind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Watch This Folder"
        panel.message = "Choose the folder Health Auto Export's \(kind.title) automation saves to."
        panel.directoryURL = feed.folder(kind) ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~com~ifunography~HealthExport/Documents")
        if panel.runModal() == .OK, let url = panel.url { feed.choose(kind, url) }
    }

    static func when(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(d) { return "Today, \(time)" }
        if Calendar.current.isDateInYesterday(d) { return "Yesterday, \(time)" }
        return "\(d.formatted(.dateTime.day().month(.abbreviated))), \(time)"
    }

    static func shortPath(_ url: URL) -> String {
        let p = url.path
        let icloud = FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Mobile Documents/"
        if p.hasPrefix(icloud) {
            let rest = p.dropFirst(icloud.count).split(separator: "/").dropFirst().filter { $0 != "Documents" }
            return "iCloud Drive › " + rest.joined(separator: " › ")
        }
        return (p as NSString).abbreviatingWithTildeInPath
    }
}

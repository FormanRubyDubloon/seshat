import SwiftUI
import AppKit
import SeshatCore

/// The ongoing feed: watches a folder Health Auto Export writes to and imports each new file by itself.
@MainActor @Observable
final class FeedModel {
    private(set) var folder: URL? = UserDefaults.standard.string(forKey: "feedFolder").map { URL(fileURLWithPath: $0) }
    private(set) var paused = UserDefaults.standard.bool(forKey: "feedPaused")
    private(set) var recent: [ImportRecord] = []
    private(set) var joinedAt: Date?
    private(set) var busy = false
    private(set) var folderError: String?

    @ObservationIgnored private let database: AppDatabase
    @ObservationIgnored private let changed: () -> Void
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var again = false

    /// `changed` runs on the main thread when a file added or removed records.
    init(database: AppDatabase, changed: @escaping () -> Void) {
        self.database = database
        self.changed = changed
        reload()
        watch()
    }

    var isOn: Bool { folder != nil && !paused }

    func reload() {
        recent = (try? FeedImporter.recent(in: database)) ?? []
        joinedAt = try? FeedImporter.joinedAt(in: database)
    }

    func choose(_ url: URL) {
        folder = url
        UserDefaults.standard.set(url.path, forKey: "feedFolder")
        watch()
    }

    func setPaused(_ on: Bool) {
        paused = on
        UserDefaults.standard.set(on, forKey: "feedPaused")
        watch()
    }

    /// Imports every new file now, paused or not, and tries failed files again.
    func importNow() { scan(retryFailed: true) }

    /// Watches the folder for changes, and looks every minute as well: iCloud Drive doesn't always
    /// report a file it brings down.
    private func watch() {
        watcher?.cancel(); watcher = nil
        timer?.invalidate(); timer = nil
        guard isOn, let folder else { return }
        let fd = open(folder.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .extend], queue: .main)
            // Health Auto Export writes a file in more than one go, so wait for it to settle.
            source.setEventHandler { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.scan(retryFailed: false) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watcher = source
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan(retryFailed: false) }
        }
        scan(retryFailed: false)
    }

    private func scan(retryFailed: Bool) {
        guard let folder else { return }
        if !retryFailed && paused { return }
        if busy { again = true; return }
        busy = true
        let database = database
        Task.detached(priority: .utility) {
            var changedAny = false
            var problem: String?
            do {
                for url in try FeedImporter.pending(in: folder, database: database, retryFailed: retryFailed) {
                    let r = try FeedImporter.importFile(url, into: database)
                    if r.records_added > 0 || r.skippedItems.contains(where: { $0.what.hasPrefix("Records an earlier") }) { changedAny = true }
                    await MainActor.run { self.reload() }
                }
            } catch {
                problem = "Seshat can't read this folder: \(error.localizedDescription)"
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
                    Button("Import Now") { feed.importNow() }.disabled(feed.folder == nil || feed.busy)
                    Button(feed.paused ? "Resume" : "Pause") { feed.setPaused(!feed.paused) }.disabled(feed.folder == nil)
                }
                Text("New data arrives from the phone through Health Auto Export. The app watches a folder and imports each new file by itself.")
                    .font(Theme.body)
                HStack {
                    Text("Folder to watch").frame(width: 130, alignment: .leading)
                    Text(feed.folder.map(Self.shortPath) ?? "None chosen")
                        .font(Theme.caption)
                        .foregroundStyle(feed.folder == nil ? Theme.textSecondary : Theme.text)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line))
                        .help(feed.folder?.path ?? "")
                    Button("Choose…") { choose() }
                }
                if let e = feed.folderError {
                    Text(e).font(Theme.caption).foregroundStyle(Theme.error)
                }
                HStack(alignment: .top, spacing: Theme.tileGap) {
                    tile("Records feed", recordsStatus, recordsDetail)
                    tile("Totals feed", "Not set up", "Steps, energy and distance still come from the last full import")
                    tile("Joined to the full import at", feed.joinedAt.map(Self.when) ?? "No import yet",
                         "Older records in a feed file are matched and skipped")
                }
                recentTable
                Text("Records feed only: Health Auto Export's JSON format, with Summarize Data off. Each file overlaps the one before, so \"Already had\" tests the join: an overlapping day must add nothing twice. A file that fails is kept, and Import Now tries it again.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
            .padding(Theme.screenPadding)
    }

    private var recordsStatus: String {
        if feed.folder == nil { return "Not set up" }
        if feed.busy { return "Importing" }
        if feed.paused { return "Paused" }
        if feed.recent.first?.status == "failed" { return "Last file failed" }
        return "Up to date"
    }

    private var recordsDetail: String {
        guard let last = feed.recent.first else { return feed.folder == nil ? "Choose the folder Health Auto Export writes to" : "No file yet" }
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
                        Text("When"); Text("File"); Text("Records added"); Text("Already had"); Text("Result")
                    }
                    .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    Divider()
                    ForEach(feed.recent) { r in
                        GridRow {
                            Text(Self.when(Date(timeIntervalSince1970: r.started_at)))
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
        case "running":
            Text("Importing")
        default:
            Text(notes.isEmpty ? "Imported" : "Imported, \(notes.count) note\(notes.count == 1 ? "" : "s")")
                .help(notes.joined(separator: "\n"))
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Watch This Folder"
        panel.message = "Choose the folder Health Auto Export writes its JSON files to."
        panel.directoryURL = feed.folder ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/iCloud~com~ifunography~HealthExport/Documents")
        if panel.runModal() == .OK, let url = panel.url { feed.choose(url) }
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

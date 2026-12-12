import SwiftUI
import AppKit
import SeshatCore

/// The ongoing feed: watches the folder of each of Health Auto Export's four automations and
/// handles each new or rewritten file by itself (third brief, step 1).
@MainActor @Observable
final class FeedModel {
    private(set) var feeds: [FeedRow] = []
    private(set) var paused = UserDefaults.standard.bool(forKey: "feedPaused")
    private(set) var states: [FeedState] = []
    private(set) var rows: [FeedImportRow] = []
    /// CONN-07 in place of CONN-06A.
    var showingGuide = false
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

    var freshness: Freshness { Freshness(states) }

    var anyFolder: Bool { feeds.contains { $0.folder != nil } }
    var isOn: Bool { anyFolder && !paused }

    func folder(_ kind: FeedKind) -> URL? { feeds.first { $0.kind == kind }?.folder }

    func reload() {
        feeds = (try? FeedFolders.all(in: database)) ?? []
        states = (try? FeedFolders.states(in: database, paused: paused)) ?? []
        rows = (try? FeedFolders.recentImports(in: database)) ?? []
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
        reload()
        watch()
    }

    /// Looks at every folder now, paused or not, and tries failed files again.
    func importNow() { scan(retryFailed: true) }

    /// Reads one file again, whatever was made of it before.
    func tryAgain(_ path: String) {
        try? FeedFolders.forget(path, in: database)
        scan(retryFailed: true)
    }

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
                } catch where FileManager.default.fileExists(atPath: folder.path) {
                    // A folder that has gone is shown as "Folder not found" in the feeds table.
                    problem = "Seshat can't read the \(row.kind.title) folder: \(error.localizedDescription)"
                } catch {}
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

/// CONN-06A: the ongoing feeds, or CONN-07, the setup guide.
struct FeedView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let feed = model.feed {
            if feed.showingGuide { FeedSetupGuide(feed: feed) } else { FeedScreen(feed: feed) }
        } else {
            ContentUnavailableView("Feeds", systemImage: "arrow.triangle.2.circlepath",
                                   description: Text("The feeds join on to an Apple Health import. Import an export first."))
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
                Text("Feeds").font(Theme.sectionTitle)
                Spacer()
                Button("Setup Guide") { feed.showingGuide = true }
                Button("Import Now") { feed.importNow() }.disabled(!feed.anyFolder || feed.busy)
                Button(feed.paused ? "Resume" : "Pause") { feed.setPaused(!feed.paused) }.disabled(!feed.anyFolder)
            }
            Text("New data arrives from the phone through Health Auto Export, as four feeds. Each saves to its own folder. The app watches the folders and imports a file when it is new or has changed.")
                .font(Theme.body)
            freshness
            if let e = feed.folderError {
                Text(e).font(Theme.caption).foregroundStyle(Theme.error)
            }
            feedsTable
            recentTable
        }
        .padding(Theme.screenPadding)
    }

    // MARK: Freshness

    private var freshness: some View {
        let f = feed.freshness
        let asOf = f.asOf
        var lines: [String] = []
        if let behind = f.behind.first {
            lines.append("The \(behind.kind.title) feed is behind, so \(behind.kind.stopsThere).")
        }
        for s in f.notSetUp {
            lines.append("The \(s.kind.title) feed is not set up, so \(s.kind.stopsThere.replacingOccurrences(of: " stop there", with: "")) end at the full import.")
        }
        if feed.paused { lines.append("Importing is paused.") }
        if let j = feed.joinedAt { lines.append("Joined to the full import at \(Self.when(j)).") }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(asOf.map { "Up to date as of \(Self.when($0))" } ?? "No feed data yet").font(Theme.body.weight(.semibold))
            Text(lines.joined(separator: " ")).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.tilePadding)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).strokeBorder(Theme.line))
    }

    // MARK: Feeds

    private var feedsTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Feed"); Text("Carries"); Text("Folder"); Text("Data up to"); Text("Status")
                }
                .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(feed.states) { s in
                    Divider()
                    GridRow {
                        Text(s.kind.title).fontWeight(.semibold).frame(width: 100, alignment: .leading)
                        Text(s.kind.carries).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 260, alignment: .leading)
                        HStack(spacing: 6) {
                            Text(s.folder.map(Self.shortPath) ?? "Not chosen")
                                .foregroundStyle(s.folder == nil ? Theme.textSecondary : Theme.text)
                                .lineLimit(1).truncationMode(.middle)
                                .help(s.folder?.path ?? "")
                            Button("Choose…") { choose(s.kind) }.buttonStyle(TextLinkStyle())
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(s.dataUpTo.map(Self.when) ?? "None yet").monospacedDigit()
                        status(s).frame(width: 130, alignment: .leading)
                    }
                    .font(Theme.body)
                }
            }
            Text("Records and Totals are both needed. Workouts and State of Mind can be left out.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .padding(Theme.tilePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
    }

    @ViewBuilder private func status(_ s: FeedState) -> some View {
        switch s.status {
        case .notSetUp:
            Button("Not set up") { feed.showingGuide = true }.buttonStyle(TextLinkStyle())
                .help(s.folder == nil ? "Choose the folder this automation saves to." : "No file has arrived in this folder yet.")
        case .folderNotFound:
            Label("Folder not found", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.error)
                .help("\(s.folder?.path ?? "") is not there. It may have been moved or renamed: choose it again.")
        case .quiet:
            Label(s.status.title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                .help(s.lastFile.map { "No file has changed in this folder since \(Self.when($0))." } ?? "")
        case .paused:
            Text("Paused").foregroundStyle(Theme.textSecondary)
        case .upToDate:
            Text("Up to date")
        }
    }

    // MARK: Recent imports

    private var recentTable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent imports").font(Theme.sectionTitle)
            if feed.rows.isEmpty {
                Text("No feed files imported yet.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text("When"); Text("Feed"); Text("File"); Text("Added"); Text("Already had or replaced"); Text("Result")
                    }
                    .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    ForEach(feed.rows) { r in
                        Divider()
                        GridRow {
                            Text(Self.when(Date(timeIntervalSince1970: r.record.started_at)))
                            Text(r.feed.title)
                            Text("\(r.fileTitle), \(r.isNew ? "new" : "changed")").help(r.record.file_path)
                            Text(r.added).monospacedDigit()
                            Text(r.heldOrReplaced).monospacedDigit()
                            result(r).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(Theme.body)
                    }
                }
            }
            Text("Health Auto Export keeps one file per week and rewrites it each day, so the same file is imported many times. Records and workouts already held are skipped. Hours in a totals file replace the same hours from before.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .padding(Theme.tilePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
    }

    @ViewBuilder private func result(_ r: FeedImportRow) -> some View {
        let notes = r.record.skippedItems.map { item in item.count.map { "\(item.what) (\($0.formatted()))" } ?? item.what }
        switch r.record.status {
        case "failed":
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("File could not be read.").foregroundStyle(Theme.error).help(r.record.error ?? "")
                if !r.superseded { Button("Try Again") { feed.tryAgain(r.record.file_path) }.buttonStyle(TextLinkStyle()) }
            }
        case "refused":
            VStack(alignment: .leading, spacing: 2) {
                Text("Not imported. " + (r.record.reason ?? "")).fixedSize(horizontal: false, vertical: true)
                Button("Setup Guide") { feed.showingGuide = true }.buttonStyle(TextLinkStyle())
            }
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

/// CONN-07: how to set up Health Auto Export. Plain text: a placeholder until the phone app.
struct FeedSetupGuide: View {
    let feed: FeedModel

    private let rows: [(String, String, String, String, String)] = [
        ("Records", "Health Metrics", "Off", "Not used", "A folder named Records"),
        ("Totals", "Health Metrics", "On", "Hours", "A folder named Totals"),
        ("Workouts", "Workouts", "Not used", "Not used", "A folder named Workouts"),
        ("State of Mind", "State of Mind", "Not used", "Not used", "A folder named Mind"),
    ]

    var body: some View {
        if FeedScreen.withoutScrolling { page.frame(maxHeight: .infinity, alignment: .top) } else { ScrollView { page } }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: Theme.tileGap) {
            HStack(spacing: 4) {
                Button("Feeds") { feed.showingGuide = false }.buttonStyle(TextLinkStyle())
                Text("›  Setup guide").foregroundStyle(Theme.textSecondary)
            }
            .font(Theme.caption)
            Text("Setting up Health Auto Export").font(Theme.sectionTitle)
            Text("Create four automations on the phone with the settings below. Then choose each one's folder on the Feeds screen.")
                .font(Theme.body)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Automation"); Text("Data Type"); Text("Summarize Data"); Text("Time Grouping"); Text("Save to")
                }
                .font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(rows, id: \.0) { r in
                    Divider()
                    GridRow {
                        Text(r.0).fontWeight(.semibold); Text(r.1); Text(r.2); Text(r.3); Text(r.4)
                    }
                    .font(Theme.body)
                }
            }
            .padding(Theme.tilePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
            block("The same for all four",
                  "Export Format: JSON. Date Range: Week. Run once a day. Each automation saves to its own folder, in a place this Mac can see, such as iCloud Drive.")
            block("In the Records automation, untick these eight metrics",
                  "Step Count, Active Energy, Resting Energy, Walking + Running Distance, Flights Climbed, Apple Exercise Time, Apple Stand Time, Time in Daylight.",
                  note: "They come from the Totals automation. Left ticked here, they make the file about fifty times larger.")
        }
        .padding(Theme.screenPadding)
        .frame(maxWidth: 900, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func block(_ title: String, _ text: String, note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(Theme.body.weight(.semibold))
            Text(text).font(Theme.body).fixedSize(horizontal: false, vertical: true)
            if let note { Text(note).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
        }
        .padding(Theme.tilePadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.tileCorner).fill(Theme.card))
    }
}

/// A link-like button: blue text, dimmed while pressed. Drawn by SwiftUI itself, so it also shows
/// in pictures taken off screen.
struct TextLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.accentColor)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle())
    }
}

/// DASH-01A: how fresh the data is, beside the dashboard's range control. Opens the Feeds screen.
struct FreshnessLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let feed = model.feed, feed.anyFolder {
            let f = feed.freshness
            Button {
                feed.showingGuide = false
                model.connection = .feed
                model.sidebar = .connections
            } label: {
                HStack(spacing: 6) {
                    if let w = f.warning {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                        Text("\(w). Up to date as of \(FeedScreen.when(f.asOf ?? Date())).")
                    } else if let asOf = f.asOf {
                        Text("Up to date as of \(FeedScreen.when(asOf).replacingOccurrences(of: "Today", with: "today"))")
                    } else {
                        Text("No feed data yet")
                    }
                }
                .font(Theme.caption)
                .foregroundStyle(f.warning == nil ? Theme.textSecondary : Theme.text)
            }
            .buttonStyle(.plain)
            .help("Open Feeds")
            .task { feed.reload() }
        }
    }
}

import Foundation
import Observation
import SeshatCore

enum SidebarItem: String, Hashable, CaseIterable, Identifiable {
    case home, dashboard, explorer, experiments, logEntry, connections, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "Home"
        case .dashboard: "Dashboard"
        case .explorer: "Explorer"
        case .experiments: "Experiments"
        case .logEntry: "Log Entry"
        case .connections: "Connections"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .dashboard: "square.grid.2x2"
        case .explorer: "magnifyingglass"
        case .experiments: "flask"
        case .logEntry: "plus.circle"
        case .connections: "link"
        case .settings: "slider.horizontal.3"
        }
    }

    /// Out of the prototype's scope: shown, but disabled.
    var isEnabled: Bool { ![.home, .experiments, .logEntry].contains(self) }
}

enum ConnectionItem: String, Hashable, CaseIterable, Identifiable {
    case appleHealth, feed, devices, environment, dna, aiProvider
    var id: String { rawValue }
    var title: String {
        switch self {
        case .appleHealth: "Apple Health import"
        case .feed: "Feeds"
        case .devices: "Devices and services"
        case .environment: "Environment"
        case .dna: "DNA file"
        case .aiProvider: "AI provider"
        }
    }
    var isEnabled: Bool { self == .appleHealth || self == .feed }
}

/// The state of the Apple Health import, as the import screens show it.
enum ImportPhase: Equatable {
    case empty(message: String?)
    case running
    case finished
}

enum SettingsItem: String, Hashable, CaseIterable, Identifiable {
    case sources, priorities, metrics, workouts, check, places, privacy, backup
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sources: "Sources"
        case .priorities: "Priorities"
        case .metrics: "Separate Sources"
        case .workouts: "Workouts"
        case .check: "Check against Apple Health"
        case .places: "Places"
        case .privacy: "Privacy"
        case .backup: "iCloud backup"
        }
    }
    var isEnabled: Bool { [.sources, .priorities, .metrics, .check].contains(self) }
}

@MainActor
@Observable
final class AppModel {
    var sidebar: SidebarItem? = .connections
    var connection: ConnectionItem? = .appleHealth
    var settingsItem: SettingsItem? = .sources
    /// The measure chosen on both merge screens, so switching between them keeps it.
    /// The metric on the check screen, by identifier.
    var checkMetric: String = MergedMeasure.steps.rawValue
    /// Bumped whenever a merge finishes, so screens reload.
    var mergeVersion = 0 { didSet { loadMeasures() } }
    /// Bumped for one metric when the background re-merge has written its new figures, so its
    /// charts and tiles read them; until then they keep showing the old ones.
    private(set) var measureVersions: [Int64: Int] = [:]
    /// How far the background re-merge has got, while one is running.
    private(set) var remergeProgress: Remerger.Progress?
    /// Set while a background re-merge is waiting to start or running.
    private(set) var remerging = false
    @ObservationIgnored private var remerger: Remerger?

    func version(of measureID: Int64) -> Int { measureVersions[measureID] ?? 0 }

    /// Every measure with data, most records first.
    var measures: [MeasureListItem] = []
    /// The Explorer's navigation: the list, then any measure pushed on top.
    var explorerPath: [MeasureListItem] = []
    /// The dashboard's navigation: the boards, then any measure opened from a tile.
    var dashboardPath: [MeasureListItem] = []
    /// Boards and tiles, once there's data.
    var dashboard: DashboardModel?
    /// The ongoing feed, once there's an import for it to join on to.
    var feed: FeedModel?
    /// The measure screen on show, if any. The chart benchmark drives it.
    var currentChart: ChartModel?
    var chartStyle: ChartStyle = ChartStyle(rawValue: UserDefaults.standard.string(forKey: "chartStyle") ?? "") ?? .standard {
        didSet { UserDefaults.standard.set(chartStyle.rawValue, forKey: "chartStyle") }
    }

    /// The sources check waiting to be confirmed, shown as a sheet.
    var sourceReview: [SourceReview.Row]?
    @ObservationIgnored private var reviewTask: Task<Void, Never>?

    var phase: ImportPhase = .empty(message: nil)
    var snapshot = ImportSnapshot()
    var summary: ImportSummary?
    /// An import left running when the app last quit.
    var interrupted: ImportRecord?
    var startupError: String?

    private(set) var database: AppDatabase?
    @ObservationIgnored private var importer: HealthImporter?
    @ObservationIgnored private var timer: Timer?

    init() {
        _ = DashboardBench.launched
        do {
            let db = try AppDatabase(url: try AppDatabase.defaultURL())
            database = db
            let remerger = Remerger(database: db)
            remerger.onMerged = { [weak self] id, progress in
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    self?.measureVersions[id, default: 0] += 1
                    self?.remergeProgress = progress
                } }
            }
            remerger.onFinished = { [weak self] seconds, error in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.remergeFinished(seconds: seconds, error: error) } }
            }
            self.remerger = remerger
            interrupted = try HealthImporter.interruptedImport(in: db)
            summary = try ImportSummary.load(db)
            measures = (try? MeasureListItem.all(in: db)) ?? []
            if summary != nil {
                phase = .finished
                // Pictures of a window come out blank for scroll views once one has shown at launch,
                // so the picture mode starts on the Explorer.
                sidebar = ProcessInfo.processInfo.arguments.contains("--form-shots") ? .explorer : .dashboard
                dashboard = DashboardModel(database: db)
                DashboardBench.dash = dashboard
                startFeed(db)
                // Metrics with a source newly kept apart, after the upgrade that added it.
                if let pending = try KeptApart.takePendingRemerge(in: db) { remerge(measures: pending) }
                checkSources()
            }
        } catch {
            startupError = error.localizedDescription
        }
        DispatchQueue.main.async { DebugSnapshots.startIfAsked(); ChartBench.startIfAsked(self); ChartShots.startIfAsked(self); DashboardShots.startIfAsked(self); FeedShots.startIfAsked(self); FormShots.startIfAsked(self); ExplorerShots.startIfAsked(self); RemergeBench.startIfAsked(self); SourcesShots.startIfAsked(self); StepSixShots.startIfAsked(self) }
        // For testing: `Seshat --import <path>` starts an import straight away.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--import"), i + 1 < args.count, interrupted == nil {
            let url = URL(fileURLWithPath: args[i + 1])
            DispatchQueue.main.async { self.importFile(url) }
        }
    }

    private func startFeed(_ db: AppDatabase) {
        feed = FeedModel(database: db) { [weak self] in
            guard let self else { return }
            self.summary = try? ImportSummary.load(db)
            self.mergeVersion += 1
            self.dashboard?.reload()
            self.checkSources()   // a source seen for the first time in the feed
        }
    }

    var hasData: Bool { summary != nil && phase != .running }

    // MARK: Re-merging

    /// Re-merges every metric in the background, dashboard metrics first. Called after a change
    /// to the sources' order and after an import. A run already going starts again.
    /// With `measures`, only those metrics: the ones a change on the Sources tab touched.
    func remerge(measures: Set<Int64>? = nil) {
        guard let remerger else { return }
        if let measures, measures.isEmpty { return }
        remerging = true
        if !remerger.isRunning { remergeProgress = Remerger.Progress(done: 0, total: 0) }
        remerger.request(measures: measures)
    }

    private func remergeFinished(seconds: Double, error: Error?) {
        let remergeTotal = remergeProgress?.total ?? 0
        remerging = false
        remergeProgress = nil
        if let error { NSLog("Seshat re-merge: \(error)") }
        NSLog("Seshat re-merge: \(remergeTotal) metrics in \(String(format: "%.1f", seconds)) s")
        RemergeBench.finished(seconds: seconds)
        mergeVersion += 1
    }

    /// Runs the sources check in the background, for metrics and sources not yet confirmed: after
    /// the first import, and whenever a new source appears. Shows it when there is something to
    /// ask; with nothing to ask, counts them as confirmed.
    func checkSources() {
        guard let db = database, sourceReview == nil, reviewTask == nil else { return }
        reviewTask = Task { [weak self] in
            let rows = await Task.detached(priority: .utility) { () -> [SourceReview.Row]? in
                do {
                    let rows = try SourceReview.pending(in: db)
                    if rows.isEmpty { try SourceReview.markAllConfirmed(in: db) }
                    return rows
                } catch {
                    NSLog("Seshat sources check: \(error)")
                    return nil
                }
            }.value
            guard let self else { return }
            self.reviewTask = nil
            if let rows, !rows.isEmpty { self.sourceReview = rows }
        }
    }

    func loadMeasures() {
        measures = database.flatMap { try? MeasureListItem.all(in: $0) } ?? []
        explorerPath = explorerPath.compactMap { item in measures.first { $0.id == item.id } }
        dashboardPath = dashboardPath.compactMap { item in measures.first { $0.id == item.id } }
    }

    /// Opens a measure's screen, from anywhere.
    func open(_ measure: MeasureListItem) {
        sidebar = .explorer
        explorerPath = [measure]
    }

    // MARK: Import

    /// Checks a dropped or chosen file, then starts the import or shows what's wrong.
    func importFile(_ url: URL) {
        guard phase != .running else { return }
        do {
            try HealthImporter.validate(url)
        } catch {
            phase = .empty(message: error.localizedDescription)
            sidebar = .connections
            connection = .appleHealth
            return
        }
        start(url: url, resuming: nil)
    }

    func resumeInterrupted() {
        guard let row = interrupted else { return }
        interrupted = nil
        start(url: URL(fileURLWithPath: row.file_path), resuming: row.id)
    }

    func discardInterrupted() {
        guard let row = interrupted, let database else { return }
        interrupted = nil
        try? HealthImporter.discard(importID: row.id, in: database)
        summary = try? ImportSummary.load(database)
        phase = summary == nil ? .empty(message: nil) : .finished
    }

    func cancelImport() {
        importer?.progress.cancel()
    }

    private func start(url: URL, resuming: Int64?) {
        guard let database else { return }
        let importer = HealthImporter(database: database)
        importer.mergesAtEnd = false   // merged in the background once the import is done
        self.importer = importer
        snapshot = importer.progress.snapshot
        phase = .running
        sidebar = .connections
        connection = .appleHealth

        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let importer = self.importer else { return }
                self.snapshot = importer.progress.snapshot
            }
        }

        let thread = Thread { [weak self] in
            var failure: String?
            var cancelled = false
            do {
                try importer.run(url: url, resuming: resuming)
            } catch is CancellationError {
                cancelled = true
            } catch {
                failure = error.localizedDescription
            }
            let message = failure
            let wasCancelled = cancelled
            DispatchQueue.main.async {
                self?.importEnded(failure: message, cancelled: wasCancelled)
            }
        }
        thread.name = "Seshat import"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func importEnded(failure: String?, cancelled: Bool) {
        timer?.invalidate()
        timer = nil
        if let importer { snapshot = importer.progress.snapshot }
        importer = nil
        if failure == nil && !cancelled { remerge(); checkSources() }
        mergeVersion += 1
        summary = database.flatMap { try? ImportSummary.load($0) }
        if summary != nil, let database {
            if let dashboard { dashboard.reload() } else { dashboard = DashboardModel(database: database) }
            if let feed { feed.reload() } else { startFeed(database) }
        }
        if let failure {
            phase = .empty(message: failure)
        } else if cancelled || summary == nil {
            phase = summary == nil ? .empty(message: nil) : .finished
        } else {
            phase = .finished
        }
    }

    /// "Import a Newer Export": back to the drop area, keeping what's held.
    func chooseNewerExport() {
        phase = .empty(message: nil)
    }
}

import SwiftUI
import SeshatCore

/// Connections: a list on the left and the chosen connection on the right.
struct ConnectionsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            List(selection: $model.connection) {
                Section("Health data") {
                    item(.appleHealth, status: appleHealthStatus)
                    item(.feed, status: model.feed.map { $0.folder == nil ? "Off" : $0.paused ? "Paused" : "On" } ?? "Off")
                }
                Section("Later") {
                    ForEach([ConnectionItem.devices, .environment, .dna, .aiProvider]) { item($0, status: nil) }
                }
            }
            .frame(width: 250)
            Divider()
            Group {
                switch model.connection ?? .appleHealth {
                case .appleHealth: AppleHealthImportView()
                case .feed: FeedView()
                default: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Connections")
    }

    private var appleHealthStatus: String {
        switch model.phase {
        case .running: "Importing"
        case .finished: "Imported"
        case .empty: model.summary == nil ? "Not yet" : "Imported"
        }
    }

    private func item(_ c: ConnectionItem, status: String?) -> some View {
        HStack {
            Text(c.title)
            Spacer()
            if let status { Text(status).foregroundStyle(Theme.textSecondary) }
        }
        .tag(c)
        .selectionDisabled(!c.isEnabled)
        .foregroundStyle(c.isEnabled ? Theme.text : Theme.textSecondary)
    }
}

struct AppleHealthImportView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            Group {
                switch model.phase {
                case .empty(let message): ImportEmptyView(message: message)
                case .running: ImportRunView()
                case .finished: ImportDoneView()
                }
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - CONN-03 · Nothing yet

struct ImportEmptyView: View {
    @Environment(AppModel.self) private var model
    var message: String?
    @State private var targeted = false
    @State private var choosing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(model.summary == nil ? "Apple Health import" : "Import a newer export").font(Theme.screenTitle)
                Spacer()
                if model.summary != nil {
                    Button("Back to Last Import") { model.phase = .finished }
                }
            }
            Text(model.summary == nil
                 ? "Nothing has been imported yet. Every other screen fills in once an import has run."
                 : "Records already held are kept. Only what is new is added.")
                .font(Theme.body)
            VStack(alignment: .leading, spacing: 6) {
                step(1, "On the iPhone, open Health, tap your picture, then Export All Health Data.")
                step(2, "Send the export file to this Mac, for example with AirDrop.")
                step(3, "Drop it below, or choose it.")
            }
            dropArea
            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(Theme.body)
                    .foregroundStyle(Theme.text)
                    .symbolRenderingMode(.multicolor)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 20) {
                Label("Stays on this Mac", systemImage: "lock")
                Label("A long history takes a minute or two", systemImage: "clock")
                Label("Safe to run again with a newer export", systemImage: "arrow.clockwise")
            }
            .font(Theme.caption)
            .foregroundStyle(Theme.textSecondary)
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.zip, .folder]) { result in
            if case .success(let url) = result { model.importFile(url) }
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).").monospacedDigit().foregroundStyle(Theme.textSecondary)
            Text(text)
        }
        .font(Theme.body)
    }

    private var dropArea: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(targeted ? Theme.accent : Theme.textSecondary)
            Text(targeted ? "Drop to import" : "Drop the export file here").font(.system(size: 15))
            Button("Choose File…") { choosing = true }
                .controlSize(.large)
            Text("Accepts the zip as exported, or an unpacked folder")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260)
        .background(targeted ? Theme.accent.opacity(0.08) : Theme.fill, in: RoundedRectangle(cornerRadius: Theme.tileCorner))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.tileCorner)
                .strokeBorder(targeted ? Theme.accent : Theme.line, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
        )
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.importFile(url)
            return true
        } isTargeted: { targeted = $0 }
        .animation(.easeOut(duration: 0.15), value: targeted)
    }
}

// MARK: - CONN-04 · In progress

struct ImportRunView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmingCancel = false

    var body: some View {
        let s = model.snapshot
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Importing your Apple Health export").font(Theme.screenTitle)
                Spacer()
                Button("Cancel Import") { confirmingCancel = true }
            }
            ProgressView(value: s.fraction)
                .progressViewStyle(.linear)
            Grid(horizontalSpacing: Theme.tileGap) {
                GridRow {
                    FigureTile(label: "Records read", value: Format.millions(s.recordsRead),
                               unit: s.recordsRead >= 1_000_000 ? "million" : nil)
                    FigureTile(label: "Measures found", value: "\(s.measuresFound)")
                    FigureTile(label: "Sources found", value: "\(s.sourcesFound)")
                    FigureTile(label: "Time left", value: Format.timeLeft(s.secondsLeft).0, unit: Format.timeLeft(s.secondsLeft).1)
                }
            }
            VStack(spacing: 0) {
                ForEach(ImportStage.allCases, id: \.self) { stage in
                    StageRow(stage: stage, state: s.stages[stage] ?? .waiting, detail: detail(for: stage, s))
                    if stage != ImportStage.allCases.last { Divider() }
                }
            }
            .tile()
            Text("The rest of the app stays empty until the import finishes. Closing the window does not stop it.")
                .font(Theme.caption)
                .foregroundStyle(Theme.textSecondary)
        }
        .confirmationDialog("Cancel the import?", isPresented: $confirmingCancel) {
            Button("Cancel Import", role: .destructive) { model.cancelImport() }
            Button("Keep Importing", role: .cancel) {}
        } message: {
            Text("Everything this import has added so far will be removed. Anything from earlier imports is kept.")
        }
    }

    private func detail(for stage: ImportStage, _ s: ImportSnapshot) -> String? {
        switch stage {
        case .records where s.stages[.records] == .working:
            return s.currentYear.map { "Currently in \($0)" }
        case .workoutsAndRoutes where s.stages[.workoutsAndRoutes] != .waiting:
            return "\(s.workoutsRead.formatted()) workouts, \(s.routesDone.formatted()) of \(s.routesTotal.formatted()) routes"
        case .merging where s.stages[.merging] == .done:
            return "Every metric, by the order in Sources and priorities, goes on in the background, dashboard metrics first"
        default:
            return nil
        }
    }
}

struct StageRow: View {
    var stage: ImportStage
    var state: StageState
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.chartSecond)
                case .working: ProgressView().controlSize(.small)
                case .waiting: Image(systemName: "circle").foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(width: 18)
            Text(stateLabel).font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary).frame(width: 60, alignment: .leading)
            Text(stage.title).font(Theme.body)
            Spacer()
            if let detail { Text(detail).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
        }
        .padding(.vertical, 9)
    }

    private var stateLabel: String {
        switch state {
        case .done: "Done"
        case .working: "Working"
        case .waiting: "Waiting"
        }
    }
}

struct FigureTile: View {
    var label: String
    var value: String
    var unit: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(Theme.headlineNumber).monospacedDigit().contentTransition(.numericText())
                if let unit { Text(unit).font(Theme.body).foregroundStyle(Theme.textSecondary) }
            }
        }
        .tile()
    }
}

// MARK: - CONN-05 · Finished

struct ImportDoneView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let summary = model.summary {
            content(summary)
        }
    }

    private func content(_ summary: ImportSummary) -> some View {
        let last = summary.lastImport
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Import finished").font(Theme.screenTitle)
                Spacer()
                Button("Import a Newer Export") { model.chooseNewerExport() }
                Button("Open the Dashboard") { model.sidebar = .dashboard }
                    .buttonStyle(.borderedProminent)
            }
            Text(Format.ranLine(last)).font(Theme.body)
            Grid(horizontalSpacing: Theme.tileGap) {
                GridRow {
                    FigureTile(label: "Records", value: Format.millions(summary.records),
                               unit: summary.records >= 1_000_000 ? "million" : nil)
                    FigureTile(label: "Measures", value: "\(summary.measures)")
                    FigureTile(label: "Workouts", value: summary.workouts.formatted())
                    FigureTile(label: "Covers", value: "\(summary.yearsCovered)", unit: summary.yearsCovered == 1 ? "year" : "years")
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Sources found").font(Theme.sectionTitle)
                    Spacer()
                    Button("Review Sources and Priorities") { model.settingsItem = .priorities; model.sidebar = .settings }
                        .buttonStyle(.link)
                }
                SourcesTable(rows: summary.groupedSources, exportDate: summary.exportDate)
            }
            .tile()
            VStack(alignment: .leading, spacing: 6) {
                Text("Things to know").font(Theme.sectionTitle)
                ForEach(thingsToKnow(summary), id: \.self) { line in
                    Label(line, systemImage: "info.circle").font(Theme.body)
                }
            }
            .tile()
        }
    }

    private func thingsToKnow(_ s: ImportSummary) -> [String] {
        let last = s.lastImport
        var lines: [String] = []
        if last.records_added == 0 && last.records_held > 0 {
            lines.append("Every record in this export was already held, so nothing was added.")
        } else if last.records_held > 0 {
            lines.append("\(last.records_held.formatted()) records were already held or repeated in the export, and were stored once.")
        }
        for item in last.skippedItems {
            lines.append("Skipped: " + item.what + (item.count.map { " (\($0.formatted()))" } ?? ""))
        }
        if s.ecgs > 0 {
            lines.append("\(s.ecgs) heart recordings (ECGs) were found and kept, but have no screen yet.")
        }
        return lines
    }
}

struct SourcesTable: View {
    var rows: [ImportSummary.SourceRow]
    var exportDate: Date?

    var body: some View {
        Table(rows) {
            TableColumn("Source", value: \.name)
            TableColumn("Kind", value: \.kind).width(90)
            TableColumn("Records") { Text(Format.count($0.recordCount)).monospacedDigit() }.width(110)
            TableColumn("Dates") { Text(Format.years($0.first, $0.last, exportDate: exportDate)) }.width(140)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .frame(height: CGFloat(rows.count) * 26 + 32)
        .scrollDisabled(true)
    }
}

// MARK: - Formatting

enum Format {
    static func millions(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1f", Double(n) / 1_000_000) : n.formatted()
    }

    static func count(_ n: Int) -> String {
        n >= 100_000 ? "\(millions(n)) million" : n.formatted()
    }

    static func timeLeft(_ seconds: Double?) -> (String, String?) {
        guard let seconds else { return ("–", nil) }
        if seconds < 60 { return ("\(max(1, Int(seconds.rounded())))", "seconds") }
        let m = Int((seconds / 60).rounded())
        return ("\(m)", m == 1 ? "minute" : "minutes")
    }

    static func years(_ first: Date?, _ last: Date?, exportDate: Date?) -> String {
        guard let first, let last else { return "" }
        let cal = Calendar.current
        let a = cal.component(.year, from: first)
        let reference = exportDate ?? Date()
        let recent = reference.timeIntervalSince(last) < 45 * 86400
        let end = recent ? "now" : String(cal.component(.year, from: last))
        return end == String(a) ? end : "\(a) to \(end)"
    }

    static func ranLine(_ r: ImportRecord) -> String {
        let finished = Date(timeIntervalSince1970: r.finished_at ?? r.started_at)
        let time = finished.formatted(date: .omitted, time: .shortened)
        let took = Duration.seconds((r.seconds ?? 0).rounded()).formatted(.units(allowed: [.minutes, .seconds], width: .wide))
        let day = Calendar.current.isDateInToday(finished) ? "today" : finished.formatted(date: .abbreviated, time: .omitted)
        return "Imported \(day) at \(time). It took \(took)."
    }
}

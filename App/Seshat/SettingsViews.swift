import SwiftUI
import SeshatCore

/// Settings: a list on the left and the chosen item on the right.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            List(selection: $model.settingsItem) {
                Section("Sources") {
                    ForEach([SettingsItem.priorities, .check]) { Text($0.title).tag($0) }
                }
                Section("Later") {
                    ForEach([SettingsItem.deviceGroups, .places, .privacy, .backup]) {
                        Text($0.title).foregroundStyle(Theme.textSecondary).tag($0).selectionDisabled()
                    }
                }
            }
            .frame(width: 250)
            Divider()
            Group {
                if !model.hasData {
                    ContentUnavailableView("Nothing imported yet", systemImage: "tray",
                                           description: Text("Sources appear here once an Apple Health import has run."))
                } else {
                    switch model.settingsItem ?? .priorities {
                    case .check: MergeCheckView()
                    default: PrioritiesView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Settings")
    }
}

/// Steps / Resting Heart Rate switch shared by both merge screens.
struct MeasurePicker: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        Picker("Measure", selection: $model.mergeMeasure) {
            ForEach(MergedMeasure.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

// MARK: - SETT-03 · Sources and priorities

struct PrioritiesView: View {
    @Environment(AppModel.self) private var model
    @State private var rows: [PriorityRow] = []
    @State private var coverage: CoverageSnapshot?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Sources and priorities").font(Theme.screenTitle)
                    Spacer()
                    MeasurePicker()
                    Button("Use Apple Health's Order") { change { try SourceOrder.resetOrder(remerge: false, in: $0) } }
                        .help("Watches first, then phones, then apps from other wearables, then other apps")
                }
                Text(explanation).font(Theme.body).fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    PriorityList(rows: $rows) { change(rows: $0) }
                    Text("One order for every metric. Drag a row to change it. Untick \u{201C}Used\u{201D} to leave a source out of every metric.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                .tile()

                if model.mergeMeasure == .steps {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("How one afternoon is merged").font(Theme.sectionTitle)
                        if let coverage {
                            CoverageView(snapshot: coverage)
                        } else {
                            Text("No afternoon with two sources at once was found.").font(Theme.body).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .tile()
                }

                HStack {
                    if model.remerging {
                        RemergeStatus()
                    } else if let error {
                        Label(error, systemImage: "exclamationmark.triangle").font(Theme.body)
                    } else {
                        Text("Changing the order re-merges every metric in the background, dashboard metrics first. Each chart updates as soon as its metric is done.").font(Theme.body)
                    }
                    Spacer()
                    Button("Check Against Apple Health") { model.settingsItem = .check }
                }
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: "\(model.mergeMeasure.rawValue)-\(model.mergeVersion)") { await load() }
    }

    private var explanation: String {
        switch model.mergeMeasure {
        case .steps:
            "Several sources record steps. As in the Health app, each quarter hour takes its steps from the highest source in this list that recorded any then, and the others are left out, so nothing is counted twice."
        case .restingHeartRate:
            "Resting heart rate is one reading a day. Each day takes the reading from the highest source in this list that has one."
        case .activeEnergy:
            "Active energy is a running total, merged as steps are: each quarter hour takes its energy from the highest source in this list that recorded any then."
        case .sleep:
            "Each moment of the night belongs to the highest source in this list that recorded sleep then, and its stages come from that source. Awake and time in bed are merged on their own, so a short awake spell on one source doesn't hide another's sleep."
        case .heartRate:
            "Every heart rate reading from every source in use is kept, as in the Health app."
        }
    }

    private func load() async {
        guard let db = model.database else { return }
        let measure = model.mergeMeasure
        let result = await Task.detached { () -> ([PriorityRow], CoverageSnapshot?) in
            let rows = (try? SourceOrder.order(in: db)) ?? []
            let coverage = measure == .steps ? (try? CoverageSnapshot.load(measure, in: db)) ?? nil : nil
            return (rows, coverage)
        }.value
        rows = result.0
        coverage = result.1
    }

    private func change(rows newRows: [PriorityRow]) {
        rows = newRows
        change { try SourceOrder.setOrder(newRows, remerge: false, in: $0) }
    }

    /// Saves the change off the main thread, then re-merges every metric in the background.
    private func change(_ body: @escaping @Sendable (AppDatabase) throws -> Void) {
        guard let db = model.database else { return }
        error = nil
        Task {
            let failure = await Task.detached { () -> String? in
                do { try body(db); return nil } catch { return error.localizedDescription }
            }.value
            error = failure
            if failure == nil {
                model.remerge()
                await load()
            }
        }
    }
}

/// The priority table. A List, so rows can be dragged to reorder.
struct PriorityList: View {
    @Binding var rows: [PriorityRow]
    var onChange: ([PriorityRow]) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            List {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 0) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(Theme.textSecondary).frame(width: 24)
                        Text("\(index + 1)").monospacedDigit().frame(width: 44, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text((row.name.isEmpty ? "Unnamed source" : row.name) + (row.isApp ? "" : " (\(row.deviceCount) device\(row.deviceCount == 1 ? "" : "s"))"))
                            Text(kindLabel(row.kind)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(row.recordCount.formatted()).monospacedDigit().frame(width: 100, alignment: .trailing)
                        Text(Format.years(row.first, row.last, exportDate: nil)).frame(width: 130, alignment: .leading).padding(.leading, 20)
                        Toggle("Used", isOn: Binding(get: { row.used }, set: { v in
                            var r = rows; r[index].used = v; onChange(r)
                        }))
                        .labelsHidden()
                        .frame(width: 50)
                    }
                    .font(Theme.body)
                    .opacity(row.used ? 1 : 0.55)
                }
                .onMove { from, to in
                    var r = rows
                    r.move(fromOffsets: from, toOffset: to)
                    onChange(r)
                }
            }
            .listStyle(.plain)
            .scrollDisabled(true)
            .frame(height: CGFloat(max(rows.count, 1)) * 42 + 8)
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: 24)
            Text("Order").frame(width: 44, alignment: .leading)
            Text("Source").frame(maxWidth: .infinity, alignment: .leading)
            Text("Records").frame(width: 100, alignment: .trailing)
            Text("Dates").frame(width: 130, alignment: .leading).padding(.leading, 20)
            Text("Used").frame(width: 50)
        }
        .font(Theme.caption.weight(.semibold))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    private func kindLabel(_ kind: String) -> String {
        switch kind {
        case "watch": "Watch"
        case "phone": "Phone"
        case "unsorted": "Not sorted"
        default: "App"
        }
    }
}

/// Each source's records across one afternoon, and what the merge used.
struct CoverageView: View {
    var snapshot: CoverageSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(snapshot.lanes) { lane in
                laneRow(label: "\(lane.position + 1). \(lane.name)", bold: false) { w in
                    ForEach(Array(lane.spans.enumerated()), id: \.offset) { _, s in
                        bar(s, width: w, color: Theme.textSecondary.opacity(0.45))
                    }
                }
            }
            laneRow(label: "Used", bold: true) { w in
                ForEach(Array(snapshot.merged.enumerated()), id: \.offset) { _, m in
                    bar(m.span, width: w, color: m.position == snapshot.lanes.first?.position ? Theme.chartFirst : Theme.chartFirst.opacity(0.45))
                }
            }
            HStack {
                Text(snapshot.start.formatted(date: .abbreviated, time: .shortened))
                Spacer()
                Text(snapshot.end.formatted(date: .omitted, time: .shortened))
            }
            .font(Theme.axisLabel)
            .foregroundStyle(Theme.textSecondary)
            .padding(.leading, 170)
            Text("Dark stretches come from the first source. Lighter stretches fill the gaps from sources further down.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    private func laneRow<Content: View>(label: String, bold: Bool, @ViewBuilder bars: @escaping (CGFloat) -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).font(bold ? Theme.body.weight(.semibold) : Theme.body).lineLimit(1).frame(width: 160, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3).fill(Theme.fill)
                    bars(geo.size.width)
                }
            }
            .frame(height: 16)
        }
    }

    private func bar(_ span: ClosedRange<Double>, width: CGFloat, color: Color) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(color)
            .frame(width: max(1.5, CGFloat(span.upperBound - span.lowerBound) * width))
            .offset(x: CGFloat(span.lowerBound) * width)
    }
}

// MARK: - SETT-04 · Check against Apple Health

struct MergeCheckView: View {
    @Environment(AppModel.self) private var model
    @State private var days: [CheckDay] = []
    @State private var suggested: [(day: String, sources: Int, value: Double)] = []
    @State private var selected: String?
    @State private var records: [DayRecord] = []
    @State private var adding: String?          // day being added, "" for a free choice

    var body: some View {
        let measure = model.mergeMeasure
        let matching = days.filter { $0.isMatch(measure) }.count
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Check against Apple Health").font(Theme.screenTitle)
                    Spacer()
                    MeasurePicker()
                    Button("Add a Day") { adding = "" }
                }
                Text("Type in what the Health app shows for a few days. This app puts its own merged figure beside each one, so a wrong merge shows up straight away.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                Grid(horizontalSpacing: Theme.tileGap) {
                    GridRow {
                        FigureTile(label: "Days checked", value: "\(days.count)")
                        FigureTile(label: "Matching", value: "\(matching)", unit: measure.kind == .daily ? "within 1 \(measure.unit)" : "within 1%")
                        FigureTile(label: "Off", value: "\(days.count - matching)", unit: days.count - matching > 0 ? "to look into" : nil)
                    }
                }

                if days.isEmpty {
                    suggestions
                } else {
                    checksTable(measure)
                    if !suggested.filter({ s in !days.contains { $0.day == s.day } }).isEmpty { suggestions }
                }

                if let selected {
                    DayRecordsView(day: selected, measure: measure, records: records)
                }
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: "\(measure.rawValue)-\(model.mergeVersion)") { await load() }
        .task(id: "\(selected ?? "")-\(measure.rawValue)-\(model.mergeVersion)") { await loadRecords() }
        .sheet(item: Binding(get: { adding.map { AddingDay(day: $0) } }, set: { adding = $0?.day })) { a in
            AddDaySheet(measure: measure, initialDay: a.day) { day, value in
                save(day: day, value: value)
                adding = nil
            } cancel: { adding = nil }
        }
    }

    private struct AddingDay: Identifiable { var day: String; var id: String { day } }

    private func checksTable(_ measure: MergedMeasure) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("Day").frame(maxWidth: .infinity, alignment: .leading)
                Text("This app").frame(width: 100, alignment: .trailing)
                Text("Apple Health").frame(width: 110, alignment: .trailing)
                Text("Difference").frame(width: 100, alignment: .trailing)
                Text("Result").frame(width: 170, alignment: .leading).padding(.leading, 16)
            }
            .font(Theme.caption.weight(.semibold))
            .foregroundStyle(Theme.textSecondary)
            .padding(.bottom, 6)
            Divider()
            ForEach(days) { d in
                Button { selected = selected == d.day ? nil : d.day } label: {
                    HStack {
                        Text(Format.dayLabel(d.day)).frame(maxWidth: .infinity, alignment: .leading)
                        Text(d.appValue.map { Format.value($0, measure) } ?? "None").frame(width: 100, alignment: .trailing)
                        Text(Format.value(d.appleValue, measure)).frame(width: 110, alignment: .trailing)
                        Text(d.appValue.map { Format.signed(Format.rounded($0, measure) - Format.rounded(d.appleValue, measure), measure) } ?? "–").frame(width: 100, alignment: .trailing)
                        resultLabel(d, measure).frame(width: 170, alignment: .leading).padding(.leading, 16)
                    }
                    .monospacedDigit()
                    .font(Theme.body)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .background(selected == d.day ? Theme.fill : .clear)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Change Apple Health's Figure…") { adding = d.day }
                    Button("Remove Day", role: .destructive) { remove(d.day) }
                }
                Divider()
            }
            Text("Click a day to see every source's records for it and which ones the merge used.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
        }
        .tile()
    }

    @ViewBuilder private func resultLabel(_ d: CheckDay, _ measure: MergedMeasure) -> some View {
        if d.appValue == nil {
            Label("No data that day", systemImage: "questionmark.circle").foregroundStyle(Theme.textSecondary)
        } else if d.isMatch(measure) {
            Label("Match", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.chartSecond)
        } else {
            Label("Off by \(Format.percent(d.relativeDifference ?? 0))", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
        }
    }

    private var suggestions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Days worth checking").font(Theme.sectionTitle)
            Text("Recent days when more than one source recorded \(model.mergeMeasure.title.lowercased()), so the merge had work to do.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            ForEach(suggested.filter { s in !days.contains { $0.day == s.day } }, id: \.day) { s in
                HStack {
                    Text(Format.dayLabel(s.day)).frame(width: 160, alignment: .leading)
                    Text("\(s.sources) sources").foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Enter Apple Health's Figure…") { adding = s.day }
                }
                .font(Theme.body)
            }
        }
        .tile()
    }

    private func load() async {
        guard let db = model.database else { return }
        let measure = model.mergeMeasure
        let result = await Task.detached {
            ((try? MergeCheck.days(measure, in: db)) ?? [], (try? MergeCheck.suggestedDays(measure, in: db)) ?? [])
        }.value
        days = result.0
        suggested = result.1
        if let s = selected, !days.contains(where: { $0.day == s }) { selected = nil }
    }

    private func loadRecords() async {
        guard let db = model.database, let day = selected else { records = []; return }
        let measure = model.mergeMeasure
        records = await Task.detached { (try? MergeCheck.records(measure, day: day, in: db)) ?? [] }.value
    }

    private func save(day: String, value: Double) {
        guard let db = model.database else { return }
        try? MergeCheck.setDay(model.mergeMeasure, day: day, appleValue: value, in: db)
        model.mergeVersion += 1
    }

    private func remove(_ day: String) {
        guard let db = model.database else { return }
        try? MergeCheck.removeDay(model.mergeMeasure, day: day, in: db)
        model.mergeVersion += 1
    }
}

/// Enter what the Health app shows for one day.
struct AddDaySheet: View {
    var measure: MergedMeasure
    var initialDay: String
    var save: (String, Double) -> Void
    var cancel: () -> Void

    @State private var date = Date()
    @State private var text = ""

    private var prompt: String {
        switch measure {
        case .steps: "e.g. 12,480"
        case .restingHeartRate: "e.g. 58"
        case .activeEnergy: "e.g. 640"
        case .sleep: "minutes, e.g. 452 for 7 hr 32 min"
        case .heartRate: "e.g. 71"
        }
    }

    private var help: String {
        switch measure {
        case .steps: "In the Health app, open Steps, choose D, and go to that day. Type the total shown."
        case .restingHeartRate: "In the Health app, open Resting Heart Rate, choose D, and go to that day. Type the figure shown."
        case .activeEnergy: "In the Health app, open Active Energy, choose D, and go to that day. Type the total shown, in kilocalories."
        case .sleep: "In the Health app, open Sleep, choose D, and go to the morning the night ended. Type Time Asleep in minutes."
        case .heartRate: "In the Health app, open Heart Rate, choose D, go to that day, and tap Show More Heart Rate Data. Type the average shown."
        }
    }

    var body: some View {
        Form {
            DatePicker("Day", selection: $date, in: ...Date(), displayedComponents: .date)
            TextField("Apple Health shows", text: $text, prompt: Text(prompt))
            Text(help)
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    if let v = Self.number(text) { save(Merger.dayKey(Int64(date.timeIntervalSince1970)), v) }
                }
                .disabled(Self.number(text) == nil)
            }
        }
        .onAppear {
            if let start = Merger.dayStart(key: initialDay) { date = Date(timeIntervalSince1970: TimeInterval(start) + 43200) }
        }
    }

    static func number(_ s: String) -> Double? {
        let cleaned = s.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "")
        return Double(cleaned)
    }
}

/// Every source's records for a day, and which ones the merge used.
struct DayRecordsView: View {
    var day: String
    var measure: MergedMeasure
    var records: [DayRecord]

    var body: some View {
        let groups = Dictionary(grouping: records, by: \.source).sorted { ($0.value.first?.position ?? 0) < ($1.value.first?.position ?? 0) }
        VStack(alignment: .leading, spacing: 10) {
            Text("\(Format.dayLabel(day)), by source").font(Theme.sectionTitle)
            if records.isEmpty {
                Text("No records that day.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            }
            ForEach(groups, id: \.key) { source, rows in
                let raw = rows.reduce(0) { $0 + $1.value }
                let counted = rows.reduce(0) { $0 + $1.counted }
                DisclosureGroup {
                    VStack(spacing: 2) {
                        ForEach(rows) { r in
                            HStack {
                                Text("\(r.start.formatted(date: .omitted, time: .shortened)) – \(r.end.formatted(date: r.end.timeIntervalSince(r.start) > 86400 ? .abbreviated : .omitted, time: .shortened))")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(Format.value(r.value, measure)).frame(width: 90, alignment: .trailing)
                                Text(r.counted == 0 ? "not used" : r.counted < r.value - 0.5 ? "\(Format.value(r.counted, measure)) used" : "used")
                                    .foregroundStyle(r.counted == 0 ? Theme.textSecondary : Theme.text)
                                    .frame(width: 120, alignment: .trailing)
                            }
                            .font(Theme.caption)
                            .monospacedDigit()
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    HStack {
                        Text("\((rows.first?.position ?? 0) + 1). \(source.isEmpty ? "Unnamed source" : source)")
                        Spacer()
                        Text("\(rows.count) records").foregroundStyle(Theme.textSecondary)
                        if measure == .steps {
                            Text("\(Format.value(raw, measure)) recorded, \(Format.value(counted, measure)) used")
                                .monospacedDigit().frame(width: 230, alignment: .trailing)
                        } else {
                            Text(counted > 0 ? "used" : "not used").frame(width: 230, alignment: .trailing)
                        }
                    }
                    .font(Theme.body)
                }
            }
            if measure == .steps {
                Text("Records that start the day before or end the day after count only for the part inside this day.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        .tile()
    }
}

extension Format {
    /// A figure as the table shows it: to the whole unit.
    static func rounded(_ v: Double, _ m: MergedMeasure) -> Double { v.rounded() }

    static func value(_ v: Double, _ m: MergedMeasure) -> String {
        Int(rounded(v, m)).formatted()
    }

    /// A difference between two shown figures, so it never reads "+0".
    static func signed(_ v: Double, _ m: MergedMeasure) -> String {
        v == 0 ? "0" : (v > 0 ? "+" : "−") + value(abs(v), m)
    }

    static func percent(_ f: Double) -> String {
        f < 0.1 ? String(format: "%.1f%%", f * 100) : String(format: "%.0f%%", f * 100)
    }

    /// "Sat 5 Dec"
    static func dayLabel(_ key: String) -> String {
        guard let start = Merger.dayStart(key: key) else { return key }
        let d = Date(timeIntervalSince1970: TimeInterval(start))
        let sameYear = Calendar.current.component(.year, from: d) == Calendar.current.component(.year, from: Date())
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year(sameYear ? .omitted : .defaultDigits))
    }
}

/// How far the background re-merge has got: shown in the sidebar and on Sources and priorities.
struct RemergeStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.remerging {
            let p = model.remergeProgress
            VStack(alignment: .leading, spacing: 4) {
                Text(p.map { $0.total > 0 ? "Merging sources: \($0.done) of \($0.total) metrics" : "Merging sources…" } ?? "Merging sources…")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                if let p, p.total > 0 {
                    ProgressView(value: Double(p.done), total: Double(p.total)).controlSize(.small)
                } else {
                    ProgressView().progressViewStyle(.linear).controlSize(.small)
                }
            }
            .frame(minWidth: 160, maxWidth: 260, alignment: .leading)
            .help("Charts keep their old figures until their metric is merged again, then update. Dashboard metrics go first.")
        }
    }
}

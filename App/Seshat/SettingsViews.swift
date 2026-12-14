import SwiftUI
import SeshatCore

/// Settings: its sections as tabs across the top, as a scope bar.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                ForEach(SettingsItem.allCases) { item in
                    Toggle(item.title, isOn: Binding(
                        get: { (model.settingsItem ?? .sources) == item },
                        set: { if $0 { model.settingsItem = item } }))
                    .toggleStyle(.button)
                    .disabled(!item.isEnabled)
                    .help(item.isEnabled ? "" : "Later")
                }
                Spacer()
            }
            .buttonStyle(.accessoryBar)
            .padding(.horizontal, Theme.screenPadding)
            .padding(.vertical, 8)
            Divider()
            Group {
                if !model.hasData {
                    ContentUnavailableView("Nothing imported yet", systemImage: "tray",
                                           description: Text("Sources appear here once an Apple Health import has run."))
                } else {
                    switch model.settingsItem ?? .sources {
                    case .check: MergeCheckView()
                    case .priorities: PrioritiesView()
                    case .metrics: SeparateSourcesView()
                    default: SourcesView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Settings")
    }
}

/// While a re-merge runs, its progress; otherwise what a change does.
struct RemergeFooter: View {
    @Environment(AppModel.self) private var model
    var idle: String
    var error: String?

    var body: some View {
        HStack {
            if model.remerging {
                RemergeStatus()
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(Theme.body)
            } else {
                Text(idle).font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Check Against Apple Health") { model.settingsItem = .check }
        }
    }
}

// MARK: - SETT-03B · Priorities

struct PrioritiesView: View {
    @Environment(AppModel.self) private var model
    @State private var rows: [PriorityRow] = []
    @State private var devices: [Int64: [String]] = [:]
    @State private var error: String?
    @State private var mode = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Priorities").font(Theme.screenTitle)
                    Spacer()
                    Button("Use Apple Health's Order") { change { try SourceOrder.resetOrder(remerge: false, in: $0) } }
                        .help("Watches first, then phones, then apps from other wearables, then other apps")
                }
                Text("Several devices and apps often record the same metric. Priorities decide which source is used where they overlap, so nothing is counted twice. Every chart, total and average is built from that merged result, so changing the order can change the numbers shown across the app.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                Picker("How sources are ordered", selection: $mode) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("One order for all metrics")
                        Text("One list of sources, used for every metric.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    }
                    .tag(0)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Priority groups (later)")
                        Text("Different orders for different sets of metrics.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    }
                    .tag(1)
                    .disabled(true)
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
                .onChange(of: mode) { if mode != 0 { mode = 0 } }

                Text("Where two sources record the same metric at the same moment, the one higher in this list is used and the other is left out.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    PriorityList(rows: $rows, devices: devices) { change(rows: $0) }
                    HStack(spacing: 4) {
                        Text("Drag a row to change the order. Untick \u{201C}Used\u{201D} to leave a source out of every metric. A combined source moves as one: its devices and their order are set on the")
                        Button("Sources") { model.settingsItem = .sources }.buttonStyle(.link)
                        Text("tab.")
                    }
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    Text("Days after the last full import use Apple Health's own totals for steps, energy and distance, so this order does not change them.")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
                .tile()

                RemergeFooter(idle: "Changing the order re-merges every metric in the background, dashboard metrics first. Each chart updates as soon as its metric is done.", error: error)
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: model.mergeVersion) { await load() }
    }

    private func load() async {
        guard let db = model.database else { return }
        let result = await Task.detached { () -> ([PriorityRow], [Int64: [String]]) in
            let rows = (try? SourceOrder.order(in: db)) ?? []
            let devices = Dictionary(grouping: (try? Devices.all(in: db)) ?? [], by: { $0.sourceID ?? 0 })
                .mapValues { $0.sorted { $0.position < $1.position }.map { $0.name.trimmingCharacters(in: .whitespaces) } }
            return (rows, devices)
        }.value
        rows = result.0
        devices = result.1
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
    var devices: [Int64: [String]]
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
                        HStack(spacing: 6) {
                            Text(row.name.isEmpty ? "Unnamed source" : row.name).lineLimit(1)
                            if row.deviceCount > 1 { CountBadge(text: "\(row.deviceCount) devices") }
                        }
                        .frame(width: 220, alignment: .leading)
                        Text(row.isApp && row.deviceCount == 1 ? SourceText.kind(row.kind) : (devices[row.sourceID] ?? []).joined(separator: ", "))
                            .lineLimit(2)
                            .foregroundStyle(row.isApp && row.deviceCount == 1 ? Theme.textSecondary : Theme.text)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(Format.years(row.first, row.last, exportDate: nil)).frame(width: 130, alignment: .leading).padding(.leading, 12)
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
            Text("Source").frame(width: 220, alignment: .leading)
            Text("Devices").frame(maxWidth: .infinity, alignment: .leading)
            Text("Dates").frame(width: 130, alignment: .leading).padding(.leading, 12)
            Text("Used").frame(width: 50)
        }
        .font(Theme.caption.weight(.semibold))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }
}

/// A small outlined count, such as "2 devices".
struct CountBadge: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.textSecondary, lineWidth: 1))
    }
}

enum SourceText {
    static func kind(_ kind: String) -> String {
        switch kind {
        case "watch": "Watch"
        case "phone": "Phone"
        case "band": "Fitness band"
        case "unsorted": "Not sorted"
        default: "App"
        }
    }
}

// MARK: - SETT-04 · Check against Apple Health

struct MergeCheckView: View {
    @Environment(AppModel.self) private var model
    @State private var metrics: [CheckMetric] = []
    @State private var days: [CheckDay] = []
    @State private var suggested: [(day: String, sources: Int, value: Double)] = []
    @State private var selected: String?
    @State private var records: [DayRecord] = []
    @State private var adding: String?          // day being added, "" for a free choice
    @State private var separate: [String] = []  // sources kept apart from the metric
    @State private var loadedFor: String?       // the metric the figures were loaded for

    private var metric: CheckMetric? { metrics.first { $0.identifier == model.checkMetric } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Check against Apple Health").font(Theme.screenTitle)
                    Spacer()
                    CheckMetricPicker(metrics: metrics)
                    Button("Add a Day") { adding = "" }.disabled(metric == nil)
                }
                Text("Type in what the Health app shows for a few days. This app puts its own merged figure beside each one, so a wrong merge shows up straight away.")
                    .font(Theme.body).fixedSize(horizontal: false, vertical: true)

                if metric != nil, loadedFor != model.checkMetric {
                    ProgressView("Working out this app's figures…").controlSize(.small).padding(.vertical, 8)
                } else if let metric {
                    let matching = days.filter { $0.isMatch(metric.kind) }.count
                    Text("\(metric.kind.title): compares \(metric.figure), and matches \(metric.kind == .daily ? "within 1 \(metric.displayUnit.isEmpty ? "unit" : metric.displayUnit)" : "within 1%").")
                        .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                    if !separate.isEmpty {
                        Text("\(separate.joined(separator: ", ")) \(separate.count == 1 ? "is" : "are") kept separate from this metric or left out of it, but counted here, because Apple Health merges every source.")
                            .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Grid(horizontalSpacing: Theme.tileGap) {
                        GridRow {
                            FigureTile(label: "Days checked", value: "\(days.count)")
                            FigureTile(label: "Matching", value: "\(matching)", unit: metric.kind == .daily ? "within 1 \(metric.displayUnit)" : "within 1%")
                            FigureTile(label: "Off", value: "\(days.count - matching)", unit: days.count - matching > 0 ? "to look into" : nil)
                        }
                    }

                    if days.isEmpty {
                        suggestions(metric)
                    } else {
                        checksTable(metric)
                        if !suggested.filter({ s in !days.contains { $0.day == s.day } }).isEmpty { suggestions(metric) }
                    }

                    if let selected {
                        DayRecordsView(day: selected, metric: metric, records: records)
                    }
                }
            }
            .padding(Theme.screenPadding)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: model.mergeVersion) { await loadMetrics() }
        .task(id: "\(model.checkMetric)-\(model.mergeVersion)") { await load() }
        .task(id: "\(selected ?? "")-\(model.checkMetric)-\(model.mergeVersion)") { await loadRecords() }
        .sheet(item: Binding(get: { adding.map { AddingDay(day: $0) } }, set: { adding = $0?.day })) { a in
            if let metric {
                AddDaySheet(metric: metric, initialDay: a.day) { day, value in
                    save(day: day, value: value)
                    adding = nil
                } cancel: { adding = nil }
            }
        }
    }

    private struct AddingDay: Identifiable { var day: String; var id: String { day } }

    private func checksTable(_ metric: CheckMetric) -> some View {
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
                        Text(d.appValue.map { Format.value($0, metric) } ?? "None").frame(width: 100, alignment: .trailing)
                        Text(Format.value(d.appleValue, metric)).frame(width: 110, alignment: .trailing)
                        Text(d.appValue.map { Format.signed(Format.rounded($0, metric) - Format.rounded(d.appleValue, metric), metric) } ?? "–").frame(width: 100, alignment: .trailing)
                        resultLabel(d, metric).frame(width: 170, alignment: .leading).padding(.leading, 16)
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

    @ViewBuilder private func resultLabel(_ d: CheckDay, _ metric: CheckMetric) -> some View {
        if d.appValue == nil {
            Label("No data that day", systemImage: "questionmark.circle").foregroundStyle(Theme.textSecondary)
        } else if d.isMatch(metric.kind) {
            Label("Match", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.chartSecond)
        } else if metric.kind == .daily {
            Label("Off by \(Format.value(abs(d.difference ?? 0), metric)) \(metric.displayUnit)", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
        } else {
            Label("Off by \(Format.percent(d.relativeDifference ?? 0))", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
        }
    }

    private func suggestions(_ metric: CheckMetric) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Days worth checking").font(Theme.sectionTitle)
            let list = suggested.filter { s in !days.contains { $0.day == s.day } }
            Text(list.isEmpty
                 ? "No recent day had \(metric.name.lowercased()) from more than one source."
                 : "Recent days when more than one source recorded \(metric.name.lowercased()), so the merge had work to do.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            ForEach(list, id: \.day) { s in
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

    private func loadMetrics() async {
        guard let db = model.database else { return }
        metrics = await Task.detached { (try? CheckMetric.all(in: db)) ?? [] }.value
    }

    private func load() async {
        guard let db = model.database else { return }
        let id = model.checkMetric
        let result = await Task.detached {
            ((try? MergeCheck.days(identifier: id, in: db)) ?? [], (try? MergeCheck.suggestedDays(identifier: id, in: db)) ?? [],
             (try? MergeCheck.separateSourceNames(identifier: id, in: db)) ?? [])
        }.value
        // A load for a metric no longer chosen finishes in the background: drop its figures.
        guard !Task.isCancelled, id == model.checkMetric else { return }
        days = result.0
        suggested = result.1
        separate = result.2
        loadedFor = id
        if let s = selected, !days.contains(where: { $0.day == s }) { selected = nil }
    }

    private func loadRecords() async {
        guard let db = model.database, let day = selected else { records = []; return }
        let id = model.checkMetric
        let loaded = await Task.detached { (try? MergeCheck.records(identifier: id, day: day, in: db)) ?? [] }.value
        guard !Task.isCancelled, day == selected, id == model.checkMetric else { return }
        records = loaded
    }

    private func save(day: String, value: Double) {
        guard let db = model.database else { return }
        try? MergeCheck.setDay(identifier: model.checkMetric, day: day, appleValue: value, in: db)
        model.mergeVersion += 1
    }

    private func remove(_ day: String) {
        guard let db = model.database else { return }
        try? MergeCheck.removeDay(identifier: model.checkMetric, day: day, in: db)
        model.mergeVersion += 1
    }
}

/// Any merged metric, grouped as the Explorer groups them.
struct CheckMetricPicker: View {
    @Environment(AppModel.self) private var model
    var metrics: [CheckMetric]

    var body: some View {
        @Bindable var model = model
        let groups = Dictionary(grouping: metrics, by: \.group).sorted { $0.key < $1.key }
        Picker("Metric", selection: $model.checkMetric) {
            ForEach(groups, id: \.key) { group, items in
                Section(group) {
                    ForEach(items) { Text($0.name).tag($0.identifier) }
                }
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// Enter what the Health app shows for one day.
struct AddDaySheet: View {
    var metric: CheckMetric
    var initialDay: String
    var save: (String, Double) -> Void
    var cancel: () -> Void

    @State private var date = Date()
    @State private var text = ""

    private var prompt: String {
        switch MergedMeasure(rawValue: metric.identifier) {
        case .steps: "e.g. 12,480"
        case .restingHeartRate: "e.g. 58"
        case .activeEnergy: "e.g. 640"
        case .sleep: "minutes, e.g. 452 for 7 hr 32 min"
        case .heartRate: "e.g. 71"
        case nil: metric.kind == .stretch ? "minutes" : metric.displayUnit
        }
    }

    private var help: String {
        let open = "In the Health app, open \(metric.name), choose D, and go to that day."
        if metric.isSleep { return "In the Health app, open Sleep, choose D, and go to the morning the night ended. Type Time Asleep in minutes." }
        if metric.identifier == MergedMeasure.heartRate.rawValue {
            return "In the Health app, open Heart Rate, choose D, go to that day, and tap Show More Heart Rate Data. Type the average shown."
        }
        switch metric.kind {
        case .total: return "\(open) Type the total shown\(metric.displayUnit.isEmpty ? "" : ", in \(metric.displayUnit)")."
        case .stretch: return "\(open) Type the total time in minutes."
        case .daily: return "\(open) Type the figure shown."
        case .readings: return "\(open) Type the day's average. Where the Health app shows a range, tap Show More Data for the average."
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

/// Every source's records for a day, each labelled with its device, and which ones the merge used.
/// A source kept apart from the metric is marked so: its records are in the check's figure, not the merge.
struct DayRecordsView: View {
    var day: String
    var metric: CheckMetric
    var records: [DayRecord]

    var body: some View {
        let groups = Dictionary(grouping: records, by: \.source).sorted { ($0.value.first?.position ?? 0) < ($1.value.first?.position ?? 0) }
        let adds = metric.kind == .total || metric.kind == .stretch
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
                                    .frame(width: 150, alignment: .leading)
                                Text("\(source.isEmpty ? "Unnamed source" : source) · \(r.device.isEmpty ? "Unnamed device" : r.device)")
                                    .foregroundStyle(Theme.textSecondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(Format.value(r.value, metric)).frame(width: 90, alignment: .trailing)
                                Text(r.isLeftOut ? "left out" : r.isSeparate ? "kept separate" : r.counted == 0 ? "not used" : adds && r.counted < r.value - 0.5 ? "\(Format.value(r.counted, metric)) used" : "used")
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
                        let isLeftOut = rows.contains(where: \.isLeftOut)
                        let isSeparate = isLeftOut || rows.contains(where: \.isSeparate)
                        // Apple Health's own totals and separate sources have no place in the order.
                        let position = rows.first?.position ?? 0
                        Text(isSeparate || position >= 1_000_000 ? (source.isEmpty ? "Unnamed source" : source) : "\(position + 1). \(source.isEmpty ? "Unnamed source" : source)")
                        let devices = Set(rows.map(\.device)).count
                        if devices > 1 { CountBadge(text: "\(devices) devices") }
                        Spacer()
                        Text("\(rows.count) records").foregroundStyle(Theme.textSecondary)
                        if isSeparate {
                            let what = isLeftOut ? "left out" : "kept separate"
                            Text(adds ? "\(Format.value(raw, metric)) recorded, \(what)" : what)
                                .monospacedDigit().foregroundStyle(Theme.textSecondary).frame(width: 230, alignment: .trailing)
                        } else if adds {
                            Text("\(Format.value(raw, metric)) recorded, \(Format.value(counted, metric)) used")
                                .monospacedDigit().frame(width: 230, alignment: .trailing)
                        } else {
                            Text(counted > 0 ? "used" : "not used").frame(width: 230, alignment: .trailing)
                        }
                    }
                    .font(Theme.body)
                }
            }
            if metric.kind == .total {
                Text("Records that start the day before or end the day after count only for the part inside this day.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary)
            }
        }
        .tile()
    }
}

extension Format {
    /// Decimal places a figure is shown with: none for large figures, more for small ones
    /// (weight in kilograms, blood oxygen as a fraction).
    static func places(_ v: Double, _ m: CheckMetric) -> Int {
        if m.kind == .daily || m.kind == .stretch { return 0 }
        let a = abs(v)
        return a >= 100 ? 0 : a >= 10 ? 1 : 2
    }

    /// A figure as the table shows it.
    static func rounded(_ v: Double, _ m: CheckMetric) -> Double {
        let f = pow(10, Double(places(v, m)))
        return (v * f).rounded() / f
    }

    static func value(_ v: Double, _ m: CheckMetric) -> String {
        rounded(v, m).formatted(.number.precision(.fractionLength(places(v, m))))
    }

    /// A difference between two shown figures, so it never reads "+0".
    static func signed(_ v: Double, _ m: CheckMetric) -> String {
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

import SwiftUI
import SeshatCore

/// EXPL-02A: one measure, its chart, its figures and its sources.
struct MeasureView: View {
    @Environment(AppModel.self) private var model
    var measure: MeasureListItem
    @State private var chart: ChartModel?

    var body: some View {
        Group {
            if let chart {
                MeasureScreen(chart: chart)
            } else {
                ContentUnavailableView(measure.name, systemImage: "chart.xyaxis.line",
                                       description: Text("No chart data for this metric yet."))
            }
        }
        .navigationTitle(measure.name)
        .task(id: "\(measure.id)-\(model.version(of: measure.id))-\(model.mergeVersion)") {
            guard let db = model.database else { return }
            if let chart, chart.measure.id == measure.id {
                chart.reloadSources()
                chart.refresh(force: true)
            } else {
                chart = ChartModel(measure: measure, database: db)
                model.currentChart = chart
            }
        }
        .onDisappear { if model.currentChart === chart { model.currentChart = nil } }
    }
}

struct MeasureScreen: View {
    @Environment(AppModel.self) private var model
    @Bindable var chart: ChartModel
    @State private var showSources = false
    @State private var showOverlay = false
    /// The board a tile was just added to, shown on the button for a moment.
    @State private var added: String?

    private var m: MeasureListItem { chart.measure }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.tileGap) {
                header
                controls
                statTiles
                MeasureChartView(chart: chart, style: model.chartStyle)
                    .tile()
                if !incomplete.isEmpty { incompleteNote }
                bottomTiles
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
        .task(id: "\(m.id)-\(model.version(of: m.id))-\(model.mergeVersion)") { await loadIncomplete() }
    }

    // MARK: First day of a week's totals file

    @State private var incomplete: [Date] = []

    /// Days from the Totals feed that may be incomplete (third brief, section 6). Not repaired.
    private var incompleteNote: some View {
        let days = incomplete.map { $0.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) }
        return Label {
            Text("\(days.joined(separator: ", ")) may be incomplete. \(days.count == 1 ? "It is" : "Each is") the first day of a week's Totals file, which can leave out a record that began the evening before. A newer full import clears this.")
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
        }
        .font(Theme.caption)
    }

    private func loadIncomplete() async {
        guard FeedJoin.isRunningTotal(m.identifier), let db = model.database else { incomplete = []; return }
        let id = m.id
        incomplete = (try? await db.pool.read { try FirstDayCheck.incompleteDays(measureID: id, $0) }) ?? []
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Explorer › \(m.group)").font(Theme.caption).foregroundStyle(Theme.textSecondary)
                Text(m.name).font(Theme.screenTitle)
                // The "Finding" marker sits here once findings exist.
            }
            Spacer()
            Button { showOverlay.toggle() } label: {
                Text(chart.overlay == nil ? "Overlay" : "Overlay: \(chart.overlay!.name)")
            }
            .buttonStyle(.bordered)
            .tint(chart.overlay == nil ? nil : Theme.chartSecond)
            .popover(isPresented: $showOverlay, arrowEdge: .bottom) {
                OverlayPicker(current: chart.overlay, exclude: m.id) { pick in
                    chart.overlay = pick
                    showOverlay = false
                }
            }
            Menu {
                Text("Add a tile to the end of:")
                ForEach(model.dashboard?.boards ?? []) { b in
                    Button(b.name) {
                        model.dashboard?.add(measureID: m.id, to: b.id)
                        added = b.name
                    }
                }
            } label: {
                Text(added.map { "Added to \($0)" } ?? "Add to Dashboard")
            }
            .fixedSize()
            .disabled(model.dashboard == nil)
            .task(id: added) {
                guard added != nil else { return }
                try? await Task.sleep(for: .seconds(2.5))
                added = nil
            }
            Button("Start Experiment") {}
                .disabled(true)
                .help("Experiments come later")
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Text(m.summaryLine).font(Theme.body).foregroundStyle(Theme.textSecondary)
            Spacer()
            Picker("Grouping", selection: $chart.grouping) {
                ForEach([(SummarySize.hour, "Hour"), (.day, "Day"), (.week, "Week"), (.month, "Month")], id: \.0) { size, name in
                    Text(name).tag(size).selectionDisabled(!ChartData.fits(size, span: chart.span))
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("How much time each column or point covers. A grouping needs room for at least two in view. Zooming in further shows hours, then single records.")
            ZoomControl(chart: chart)
            Button { showSources.toggle() } label: {
                Label(chart.chosenSources == nil ? "Sources: Merged" : "Sources: \(chart.chosenSources!.count) Chosen",
                      systemImage: "chevron.up.chevron.down")
                    .labelStyle(TrailingIconLabelStyle())
            }
            .popover(isPresented: $showSources, arrowEdge: .bottom) {
                SourcePopover(chart: chart) {
                    showSources = false
                    openPriorities()
                }
            }
        }
    }

    private func openPriorities() {
        model.settingsItem = .priorities
        model.sidebar = .settings
    }

    // MARK: Stat tiles

    private var statTiles: some View {
        let s = chart.stats
        let unit = m.displayUnit
        return HStack(spacing: Theme.tileGap) {
            Group {
                StatTile(label: "Latest",
                         value: s?.latest.map { Format.number($0.value, unit: unit) } ?? "–",
                         unit: m.adds && unit != "h" ? (unit.isEmpty ? "today" : "\(unit) that day") : unit,
                         note: s?.latest.map { latestNote($0) } ?? " ")
                StatTile(label: "Average",
                         value: s?.average.map { Format.number($0, unit: unit) } ?? "–",
                         unit: m.adds && unit != "h" ? (unit.isEmpty ? "a day" : "\(unit) a day") : unit,
                         note: averageNote(s))
                StatTile(label: "Range",
                         value: rangeText(s?.low, s?.high),
                         unit: unit == "h" ? "" : unit,
                         note: s?.usualLow.map { "Usual range \(rangeText($0, s?.usualHigh))" } ?? " ")
                StatTile(label: "Trend",
                         value: trendWord(s),
                         unit: "",
                         note: trendNote(s))
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func latestNote(_ l: (value: Double, date: Date, source: Int64)) -> String {
        let cal = Merger.calendar
        let day: String
        if cal.isDateInToday(l.date) { day = "Today" } else if cal.isDateInYesterday(l.date) { day = "Yesterday" } else {
            day = l.date.formatted(.dateTime.day().month(.abbreviated).year())
        }
        return m.sourceCount > 1 ? "\(day), from \(chart.sourceName(l.source))" : day
    }

    private var periodLabel: String {
        chart.previousLabel
    }

    private func averageNote(_ s: MeasureStats?) -> String {
        guard let s, let a = s.average else { return " " }
        guard !chart.showsAll, let p = s.previousAverage else { return chart.showsAll ? "Across all history" : "Nothing before this to compare" }
        let d = a - p
        let unit = m.displayUnit
        if abs(d) < max(abs(p) * 0.005, 0.05) { return "Same as \(periodLabel)" }
        let amount = Format.number(abs(d), unit: unit) + (unit.isEmpty || unit == "h" ? "" : " \(unit)")
        return "\(amount) \(d > 0 ? "higher" : "lower") than \(periodLabel)"
    }

    private func rangeText(_ a: Double?, _ b: Double?) -> String {
        guard let a, let b else { return "–" }
        return "\(Format.number(a, unit: m.displayUnit))–\(Format.number(b, unit: m.displayUnit))"
    }

    private func trendWord(_ s: MeasureStats?) -> String {
        guard let s, let t = s.trendPerMonth, let a = s.average else { return "–" }
        if abs(t) < max(abs(a) * 0.01, 1e-9) { return "Steady" }
        return t > 0 ? "Rising" : "Falling"
    }

    private func trendNote(_ s: MeasureStats?) -> String {
        guard let s, let t = s.trendPerMonth, let a = s.average else { return "Needs a week or more of data" }
        if abs(t) < max(abs(a) * 0.01, 1e-9) { return "Less than 1% a month" }
        let unit = m.displayUnit
        return "About \(Format.number(abs(t), unit: unit))\(unit.isEmpty || unit == "h" ? "" : " \(unit)") a month"
    }

    // MARK: Bottom tiles

    private var bottomTiles: some View {
        // Sources takes two of the four columns; the other two tiles take one each.
        HStack(alignment: .top, spacing: Theme.tileGap) {
            SourcesTile(chart: chart, openPriorities: openPriorities)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            HStack(alignment: .top, spacing: Theme.tileGap) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Findings and Experiments").font(Theme.body.weight(.semibold))
                    Text("Nothing yet").font(Theme.body).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                }
                .tile()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Related Trait").font(Theme.body.weight(.semibold))
                        Spacer()
                        Text("DNA").font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Theme.fill, in: Capsule())
                    }
                    Text("No DNA file added").font(Theme.body).foregroundStyle(Theme.textSecondary)
                    Spacer(minLength: 0)
                    Button("About This Trait") {}.buttonStyle(.link).disabled(true)
                }
                .tile()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct StatTile: View {
    var label: String
    var value: String
    var unit: String
    var note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(Theme.headlineNumber).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                if !unit.isEmpty { Text(unit).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            }
            Text(note).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .tile()
    }
}

/// Each source, what it gives, its dates, its order and whether it's on the chart.
struct SourcesTile: View {
    @Environment(AppModel.self) private var model
    var chart: ChartModel
    var openPriorities: () -> Void
    @State private var profiles: [Int64: SourceProfiles.Profile] = [:]
    @State private var profilesLoaded = false

    private var m: MeasureListItem { chart.measure }
    private var parent: MeasureListItem? { m.parentID.flatMap { id in model.measures.first { $0.id == id } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text("Sources for This Metric").font(Theme.body.weight(.semibold))
                Spacer()
                Button("Device Groups") {}.buttonStyle(.link).disabled(true).help("Device groups come later")
                Button("Priorities", action: openPriorities).buttonStyle(.link)
            }
            if m.isKeptApart, let parent { apartNote(parent) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                GridRow {
                    Text("Source"); Text("Provides"); Text("Dates"); Text("Order"); Text("Shown")
                    if !m.isKeptApart { Text("In This Metric") }
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(chart.sources) { s in
                    GridRow {
                        HStack(spacing: 6) {
                            Text(s.name.isEmpty ? "Unnamed source" : s.name).fontWeight(.semibold).lineLimit(1)
                            if let devices = chart.devicesOf[s.sourceID] { CountBadge(text: "\(devices.count) devices") }
                        }
                        Text(providesText(profiles[s.sourceID], metric: m, mergeKind: m.mergeKind, loaded: profilesLoaded))
                            .lineLimit(2)
                        Text(Format.years(s.first, s.last, exportDate: nil))
                        Text(s.used && !chart.apart.contains(s.sourceID) && !chart.leftOut.contains(s.sourceID) ? "\(s.position + 1)" : "–").monospacedDigit()
                        if chart.apart.contains(s.sourceID), let own = ownMetric(s.sourceID) {
                            Button("Own metric") { model.open(own) }.buttonStyle(TextLinkStyle())
                        } else {
                            Text(shown(s))
                        }
                        if !m.isKeptApart {
                            SourceUsePicker(use: use(s.sourceID), source: s.name, metric: m.name) { setUse(s.sourceID, $0) }
                        }
                    }
                    .font(Theme.body)
                    if let p = profiles[s.sourceID],
                       SourceProfiles.extrasText(p) != nil || (m.mergeKind == .total && p.writesLongRecords && !m.isKeptApart && !chart.apart.contains(s.sourceID)) {
                        GridRow {
                            Color.clear.frame(width: 0, height: 0)
                            SourceNotes(profile: p, source: s.name, metric: m.name, mergeKind: m.isKeptApart ? .readings : m.mergeKind)
                                .gridCellColumns(m.isKeptApart ? 4 : 5)
                        }
                    }
                    ForEach(Array((chart.devicesOf[s.sourceID] ?? []).enumerated()), id: \.element.id) { i, d in
                        GridRow {
                            Text(d.name).lineLimit(1).padding(.leading, 14).foregroundStyle(Theme.textSecondary)
                            Text("")
                            Text("")
                            Text(s.used ? "\(s.position + 1).\(i + 1)" : "–").monospacedDigit().foregroundStyle(Theme.textSecondary)
                            Text(chart.chosenSources.map { $0.contains(-d.id) ? "Yes" : "No" } ?? "–").foregroundStyle(Theme.textSecondary)
                            if !m.isKeptApart { Text("") }
                        }
                        .font(Theme.caption)
                    }
                }
            }
            Text(footnote).font(Theme.caption).foregroundStyle(Theme.textSecondary).padding(.top, 2)
            if let join = joinNote { Text(join).font(Theme.caption).foregroundStyle(Theme.textSecondary) }
        }
        .tile()
        .task(id: "\(m.id)-\(model.mergeVersion)") { await loadProfiles() }
    }

    /// What each source gives, worked out off the main thread (about a second for heart rate).
    private func loadProfiles() async {
        guard let db = model.database else { return }
        let id = m.id
        let result = await Task.detached(priority: .userInitiated) {
            try? SourceProfiles.profiles(measureID: id, in: db)
        }.value
        guard !Task.isCancelled else { return }
        profiles = result ?? [:]
        profilesLoaded = true
    }

    private func use(_ source: Int64) -> KeptApart.Use {
        chart.apart.contains(source) ? .separate : chart.leftOut.contains(source) ? .leftOut
            : chart.gapFill.contains(source) ? .fillsGaps : .merged
    }

    private func setUse(_ source: Int64, _ use: KeptApart.Use) {
        guard let db = model.database,
              let touched = try? KeptApart.setUse(use, measureID: m.id, sourceID: source, in: db) else { return }
        model.loadMeasures()
        chart.reloadSources()
        model.remerge(measures: touched)
    }

    private func apartNote(_ parent: MeasureListItem) -> some View {
        HStack(spacing: 6) {
            Text("Kept apart from").foregroundStyle(Theme.textSecondary)
            Button(parent.name) { model.open(parent) }.buttonStyle(TextLinkStyle())
            Text("·").foregroundStyle(Theme.textSecondary)
            Button("Merge Back") {
                guard let source = m.apartSource else { return }
                setApart(source, false, on: parent.id)
                model.open(parent)
            }
            .buttonStyle(TextLinkStyle()).disabled(model.remerging)
        }
        .font(Theme.caption)
    }

    private func ownMetric(_ source: Int64) -> MeasureListItem? {
        model.measures.first { $0.parentID == m.id && $0.apartSource == source }
    }

    private func setApart(_ source: Int64, _ on: Bool, on measureID: Int64? = nil) {
        guard let db = model.database,
              let touched = try? KeptApart.set(measureID: measureID ?? m.id, sourceID: source, apart: on, in: db) else { return }
        model.loadMeasures()
        chart.reloadSources()
        model.remerge(measures: touched)
    }

    /// After the join a running total's hours are Apple Health's, which merge every source.
    private var joinNote: String? {
        guard let join = chart.joinDate else { return nil }
        let midnight = Calendar.current.startOfDay(for: join) == join
        let day = midnight ? join.formatted(.dateTime.day().month(.abbreviated).year())
                           : join.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
        if m.isKeptApart {
            return "Stops at the start of \(day). From then on the Totals feed gives Apple Health's total for every source together, which can't be split."
        }
        guard !chart.apart.isEmpty else { return nil }
        let names = chart.sources.filter { chart.apart.contains($0.sourceID) }.map(\.name).joined(separator: ", ")
        return "From \(day), each hour is Apple Health's own total, which counts \(names) too: the Totals feed can't be split by source."
    }

    private func shown(_ s: PriorityRow) -> String {
        if let chosen = chart.chosenSources { return chosen.contains(s.sourceID) ? "Yes" : "No" }
        return s.used ? "Yes" : "No"
    }

    private var footnote: String {
        switch chart.measure.mergeKind {
        case .total: return "Each quarter hour is counted once, from the highest source in the order that has data then."
        case .stretch: return "Each moment belongs to the highest source in the order that covers it."
        case .daily: return "Each day takes the value from the highest source in the order that has one."
        case .readings: return "Every reading from every source in use is kept."
        }
    }
}

/// "Sources" popover: merged, or chosen sources one line each.
struct SourcePopover: View {
    @Bindable var chart: ChartModel
    var openPriorities: () -> Void
    @State private var open: Set<Int64> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Show Data From").font(Theme.body.weight(.semibold))
            Picker("", selection: Binding(get: { chart.chosenSources == nil },
                                          set: { merged in chart.chosenSources = merged ? nil : Set(chart.sources.prefix(2).map(\.sourceID)) })) {
                Text("All sources, merged").tag(true)
                Text("Chosen sources only").tag(false)
            }
            .pickerStyle(.radioGroup).labelsHidden()
            Divider()
            ForEach(chart.sources) { s in
                if let devices = chart.devicesOf[s.sourceID] {
                    DisclosureGroup(isExpanded: Binding(get: { open.contains(s.sourceID) },
                                                        set: { if $0 { open.insert(s.sourceID) } else { open.remove(s.sourceID) } })) {
                        ForEach(devices) { d in
                            toggle(d.name, id: -d.id)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            toggle(name(s), id: s.sourceID)
                            CountBadge(text: "\(devices.count) devices")
                        }
                    }
                } else {
                    toggle(name(s), id: s.sourceID)
                }
            }
            Text("Choosing sources draws one line for each. Open a combined source to draw one of its devices on its own.")
                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Priorities", action: openPriorities).buttonStyle(.link)
        }
        .padding(14)
        .frame(width: 300)
    }

    private func name(_ s: PriorityRow) -> String { s.name.isEmpty ? "Unnamed source" : s.name }

    private func toggle(_ title: String, id: Int64) -> some View {
        Toggle(title, isOn: Binding(
            get: { chart.chosenSources?.contains(id) ?? false },
            set: { on in
                var set = chart.chosenSources ?? []
                if on { set.insert(id) } else { set.remove(id) }
                chart.chosenSources = set
            }))
        .disabled(chart.chosenSources == nil)
    }
}

/// Picks a measure to draw over this one. Choosing the current one again removes it.
struct OverlayPicker: View {
    @Environment(AppModel.self) private var model
    var current: MeasureListItem?
    var exclude: Int64
    var pick: (MeasureListItem?) -> Void
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Overlay a Metric").font(Theme.body.weight(.semibold))
                Spacer()
                if current != nil { Button("Remove Overlay") { pick(nil) } }
            }
            TextField("Search metrics", text: $search).textFieldStyle(.roundedBorder)
            List(filtered) { m in
                Button { pick(m) } label: {
                    HStack {
                        Text(m.name)
                        Spacer()
                        if m.id == current?.id { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                        Text(m.group).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .frame(height: 300)
            Text("Drawn dashed, on its own scale at the left.").font(Theme.caption).foregroundStyle(Theme.textSecondary)
        }
        .padding(14)
        .frame(width: 320)
    }

    private var filtered: [MeasureListItem] {
        model.measures.filter { $0.id != exclude && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
    }
}

struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) { configuration.title; configuration.icon.imageScale(.small) }
    }
}


/// How much of the history is in view: a zoom slider, with All as its own button.
struct ZoomControl: View {
    let chart: ChartModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus.magnifyingglass").foregroundStyle(Theme.textSecondary)
                .help("Closer")
            Slider(value: Binding(get: { chart.zoomLevel }, set: { chart.zoomLevel = $0 }), in: 0...1)
                .controlSize(.small)
                .frame(width: 140)
                .help("How much time is in view. Scrolling sideways over the chart moves through time at this zoom.")
            Image(systemName: "minus.magnifyingglass").foregroundStyle(Theme.textSecondary)
                .help("Further out")
            Text(spanText).font(Theme.body.monospacedDigit()).foregroundStyle(Theme.textSecondary)
                .frame(width: 64, alignment: .leading)
            Toggle("All", isOn: Binding(get: { chart.showsAll }, set: { if $0 { chart.showAll() } else { chart.show(.year) } }))
                .toggleStyle(.button)
                .help("Show all of the history")
        }
        .fixedSize()
    }

    private var spanText: String {
        let days = chart.span / 86400
        if days < 1.5 { return "\(max(Int((chart.span / 3600).rounded()), 1)) hours" }
        if days < 60 { return "\(Int(days.rounded())) days" }
        if days < 330 { return "\(Int((days / 30.44).rounded())) months" }
        let years = days / 365.25
        return years < 1.5 ? "1 year" : String(format: years < 10 ? "%.1f years" : "%.0f years", years)
    }
}

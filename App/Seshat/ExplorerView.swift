import SwiftUI
import Charts
import SeshatCore

/// Explorer: the list of measures (EXPL-01A), and a measure's screen (EXPL-02A) pushed on top.
struct ExplorerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.explorerPath) {
            ExplorerList()
                .navigationDestination(for: MeasureListItem.self) { MeasureView(measure: $0) }
        }
    }
}

struct ExplorerList: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var group: String?
    @State private var range: ChartRange = .month

    private var groups: [(String, Int)] { MeasureListItem.groups(model.measures).map { ($0.name, $0.count) } }

    private var shown: [MeasureListItem] {
        model.measures.filter { m in
            (group == nil || m.group == group) && (search.isEmpty || m.name.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            groupTabs
            HStack {
                Text("\(shown.count) metrics, most records first").font(Theme.body)
                Spacer()
                Picker("Range", selection: $range) {
                    ForEach(ChartRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Button("Sources: Merged") {}.disabled(true).help("Choose sources on a metric's own screen")
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.tileGap), count: 3), spacing: Theme.tileGap) {
                    ForEach(shown) { m in
                        Button { model.explorerPath.append(m) } label: { MeasureTile(measure: m, range: range) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.bottom, 20)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .navigationTitle("Explorer")
        .searchable(text: $search, placement: .toolbar, prompt: "Search metrics")
    }

    /// One tab per group, as on the dashboard. Scrolls sideways when the window is too narrow for all of them.
    @ViewBuilder private var groupTabs: some View {
        if Self.withoutScrolling { tabRow.fixedSize() } else { ScrollView(.horizontal, showsIndicators: false) { tabRow } }
    }

    /// Set by the picture-taking mode: scroll views come out blank in pictures drawn off screen.
    static var withoutScrolling = false

    private var tabRow: some View {
            HStack(spacing: 10) {
                HStack(spacing: 1) {
                    tab("All", model.measures.count, selected: group == nil) { group = nil }
                    ForEach(groups, id: \.0) { g in
                        tab(g.0, g.1, selected: group == g.0) { group = g.0 }
                    }
                }
                .padding(2)
                .background(Theme.fill, in: Capsule())
                HStack(spacing: 1) {
                    tab("Logged by me", nil, selected: false) {}
                    tab("Traits from DNA", nil, selected: false) {}
                }
                .disabled(true)
                .help("Later")
            }
    }

    private func tab(_ title: String, _ count: Int?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // The bold label's width is kept for every tab, so choosing one doesn't shift the others.
            ZStack {
                label(title, count, bold: true).hidden()
                label(title, count, bold: selected)
            }
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(selected ? Theme.card : .clear, in: Capsule())
            .shadow(color: selected ? .black.opacity(0.12) : .clear, radius: 1, y: 0.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(count == nil ? Theme.textSecondary : Theme.text)
    }

    private func label(_ title: String, _ count: Int?, bold: Bool) -> some View {
        HStack(spacing: 5) {
            Text(title).font(bold ? Theme.body.weight(.semibold) : Theme.body)
            Text(count.map(String.init) ?? "Later").font(Theme.caption).foregroundStyle(Theme.textSecondary).monospacedDigit()
        }
    }
}

/// One measure on the Explorer list: name, figure for the range, a small chart and a line of facts.
struct MeasureTile: View {
    @Environment(AppModel.self) private var model
    var measure: MeasureListItem
    var range: ChartRange
    @State private var points: [ChartPoint] = []
    @State private var average: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(measure.name).font(Theme.body.weight(.semibold)).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(average.map { Format.number($0, unit: measure.displayUnit) } ?? "–").font(Theme.headlineNumber).monospacedDigit()
                Text(unitLine).font(Theme.body).foregroundStyle(Theme.textSecondary)
            }
            Sparkline(points: points, form: measure.chartForm).frame(height: 44)
            Text(meta).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .tile()
        .contentShape(Rectangle())
        .task(id: "\(measure.id)-\(range.rawValue)-\(model.version(of: measure.id))-\(model.mergeVersion)") { await load() }
    }

    private var unitLine: String {
        let u = measure.displayUnit
        if measure.adds { return u == "h" ? "a night" : u.isEmpty ? "a day" : "\(u) a day" }
        return u.isEmpty ? "average" : "\(u) avg"
    }

    private var meta: String {
        var parts = ["\(Format.compact(measure.recordCount)) records", "\(measure.sourceCount) source\(measure.sourceCount == 1 ? "" : "s")"]
        if let s = measure.mergeStatus { parts.append(s) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        guard let db = model.database else { return }
        let m = measure, r = range
        let result = await Task.detached { () -> ([ChartPoint], Double?)? in
            try? db.pool.read { db in
                guard let (a, b) = try ChartData.extent(measureID: m.id, in: db) else { return ([], nil) }
                let from = r.seconds.map { max(a, b.addingTimeInterval(-$0)) } ?? a
                let size: SummarySize = switch r { case .week, .month, .quarter: .day; case .year: .week; case .all: .month }
                let pts = try ChartData.points(m, sourceID: 0, resolution: .summary(size), from: from, to: b, in: db)
                let avg = try MeasureStats.load(m, from: from, to: b, in: db).average
                return (pts, avg)
            }
        }.value
        points = result?.0 ?? []
        average = result?.1
    }
}

/// A small chart: no axis labels, three faint horizontal lines.
struct Sparkline: View {
    var points: [ChartPoint]
    var form: ChartForm = .line
    var color: Color = Theme.chartFirst

    var body: some View {
        Chart {
            if form == .columns {
                ForEach(points, id: \.date) { p in
                    BarMark(x: .value("Date", p.date, unit: TileChart.unit(points)), y: .value("Value", p.value))
                        .foregroundStyle(color)
                }
            } else {
                LinePlot(points, x: .value("Date", \.date), y: .value("Value", \.value))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                if form == .dots, points.count <= 60 {
                    ForEach(points, id: \.date) { p in
                        PointMark(x: .value("Date", p.date), y: .value("Value", p.value)).foregroundStyle(color).symbolSize(10)
                    }
                }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in AxisGridLine().foregroundStyle(Theme.line.opacity(0.6)) }
        }
        .chartYScale(domain: .automatic(includesZero: form == .columns))
        .chartLegend(.hidden)
    }
}

extension Format {
    /// "1.3 million", "216,000", "690"
    static func compact(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1f million", Double(n) / 1_000_000) }
        if n >= 10_000 { return (n / 1000 * 1000).formatted() }
        return n.formatted()
    }
}

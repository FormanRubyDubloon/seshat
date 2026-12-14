import SwiftUI
import Charts
import UniformTypeIdentifiers
import SeshatCore

/// DASH-01A: boards of tiles, each tile a measure at a glance.
struct DashboardView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.dashboardPath) {
            Group {
                if let dash = model.dashboard {
                    DashboardScreen(dash: dash)
                } else {
                    PlaceholderScreen(title: "Dashboard", symbol: "square.grid.2x2", text: "Nothing here until an import has run.")
                }
            }
            .navigationDestination(for: MeasureListItem.self) { MeasureView(measure: $0) }
        }
    }
}

struct DashboardScreen: View {
    @Environment(AppModel.self) private var model
    @Bindable var dash: DashboardModel
    @State private var showPicker = false
    @State private var renaming: Board?
    @State private var newName = ""

    /// Set by the picture-taking mode: pictures of a window come out blank where a scroll view is.
    static var withoutScrolling = false

    var body: some View {
        Group {
            if Self.withoutScrolling { page.frame(maxHeight: .infinity, alignment: .top) } else { ScrollView { page } }
        }
        .navigationTitle("Dashboard")
        .modifier(Popups(dash: dash, showPicker: $showPicker, renaming: $renaming, newName: $newName))
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: Theme.tileGap) {
            header
            controls
            grid
        }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .padding(.bottom, 22)
    }

    // MARK: Header and controls

    private var header: some View {
        HStack(spacing: 10) {
            Text("Dashboard").font(Theme.screenTitle)
            Spacer()
            Button { showPicker = true } label: { Label("Add Chart", systemImage: "plus") }
            Button(dash.editing ? "Done" : "Edit Layout") {
                withAnimation(.snappy) { dash.editing.toggle() }
            }
            .buttonStyle(.bordered)
            .tint(dash.editing ? Theme.accent : nil)
            .keyboardShortcut(dash.editing ? .defaultAction : .init("e", modifiers: [.command]))
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            boardTabs
            Button { if let id = dash.addBoard() { startRename(id) } } label: { Image(systemName: "plus") }
                .help("New board")
            Spacer(minLength: 20)
            FreshnessLine()
            Picker("Range", selection: Binding(get: { dash.range }, set: { dash.range = $0 })) {
                ForEach(ChartRange.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Menu {
                Picker("Sources", selection: Binding(get: { dash.sourceID }, set: { dash.sourceID = $0 })) {
                    Text("Merged").tag(Int64?.none)
                    Divider()
                    ForEach(dash.sources, id: \.id) { s in Text("\(s.name) only").tag(Int64?.some(s.id)) }
                }
                .pickerStyle(.inline)
            } label: {
                Text(dash.sourceLabel)
            }
            .fixedSize()
            .help("Show every tile from its merged sources, or from one source alone")
        }
    }

    /// One tab per board. Right-click a tab to rename, move or remove it.
    private var boardTabs: some View {
        HStack(spacing: 1) {
            ForEach(dash.boards) { b in
                let on = b.id == dash.currentID
                Button { dash.currentID = b.id } label: {
                    Text(b.name)
                        .font(on ? Theme.body.weight(.semibold) : Theme.body)
                        .padding(.horizontal, 13)
                        .frame(height: 26)
                        .background(on ? Theme.card : .clear, in: Capsule())
                        .shadow(color: on ? .black.opacity(0.12) : .clear, radius: 1, y: 0.5)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Rename…") { startRename(b.id) }
                    Button("Move Left") { dash.move(b.id, by: -1) }.disabled(b.id == dash.boards.first?.id)
                    Button("Move Right") { dash.move(b.id, by: 1) }.disabled(b.id == dash.boards.last?.id)
                    Divider()
                    Button("Remove Board", role: .destructive) { dash.remove(b.id) }.disabled(dash.boards.count < 2)
                }
            }
        }
        .padding(2)
        .background(Theme.fill, in: Capsule())
    }

    private func startRename(_ id: Int64) {
        guard let b = dash.boards.first(where: { $0.id == id }) else { return }
        newName = b.name
        renaming = b
    }

    // MARK: Grid

    private var grid: some View {
        DashboardGrid(columns: Theme.dashboardColumns, rowHeight: Theme.tileRowHeight, gap: Theme.tileGap) {
            ForEach(dash.tiles) { tile in
                DashboardTile(dash: dash, tile: tile)
                    .layoutValue(key: TileSpan.self, value: TileSpan.Value(width: tile.width, height: tile.height))
            }
            Button { showPicker = true } label: {
                Text("Add Chart")
                    .font(Theme.body)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: Theme.tileCorner, style: .continuous)
                        .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .layoutValue(key: TileSpan.self, value: TileSpan.Value(width: 1, height: 1))
        }
        .animation(.snappy(duration: 0.25), value: dash.tiles)
    }
}

// MARK: - Grid layout

struct TileSpan: LayoutValueKey {
    struct Value: Equatable { var width: Int; var height: Int }
    static let defaultValue = Value(width: 1, height: 1)
}

/// Four columns of fixed-height rows. Tiles are 1 to 4 columns wide and 1 to 3 rows tall, placed in
/// order at the first free spot, so the others make room when one moves or grows.
struct DashboardGrid: Layout {
    var columns: Int
    var rowHeight: CGFloat
    var gap: CGFloat

    private func spots(_ subviews: Subviews) -> [GridPlacement.Spot] {
        GridPlacement.place(subviews.map { ($0[TileSpan.self].width, $0[TileSpan.self].height) }, columns: columns)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = zip(spots(subviews), subviews).map { $0.row + $1[TileSpan.self].height }.max() ?? 0
        return CGSize(width: proposal.width ?? 800, height: rows == 0 ? 0 : CGFloat(rows) * rowHeight + CGFloat(rows - 1) * gap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let colWidth = (bounds.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        for (spot, view) in zip(spots(subviews), subviews) {
            let span = view[TileSpan.self]
            let w = min(span.width, columns)
            let size = CGSize(width: CGFloat(w) * colWidth + CGFloat(w - 1) * gap,
                              height: CGFloat(span.height) * rowHeight + CGFloat(span.height - 1) * gap)
            let origin = CGPoint(x: bounds.minX + CGFloat(spot.column) * (colWidth + gap),
                                 y: bounds.minY + CGFloat(spot.row) * (rowHeight + gap))
            view.place(at: origin, proposal: ProposedViewSize(size))
        }
    }
}

// MARK: - A tile

struct DashboardTile: View {
    @Environment(AppModel.self) private var model
    var dash: DashboardModel
    var tile: Tile
    @State private var figures: TileFigures?
    @State private var hovering = false

    private var measure: MeasureListItem? { model.measures.first { $0.id == tile.measureID } }
    private var paired: MeasureListItem? {
        guard let m = measure, let id = TileFigures.pairs[m.identifier] else { return nil }
        return model.measures.first { $0.identifier == id }
    }
    private var isWorkouts: Bool { tile.measureID == Tile.workoutsID }
    private var range: ChartRange { dash.range(for: tile) }
    private var bars: Bool { form == .columns }
    private var form: ChartForm { isWorkouts ? .columns : measure?.chartForm ?? .line }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(title).font(Theme.body.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                // The "Finding" marker sits here once findings exist.
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(headline).font(Theme.headlineNumber).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                Text(unitLine).font(Theme.body).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Text(changeLine).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                .lineLimit(figures?.apartWithData.isEmpty == false ? 2 : 1)
            TileChart(points: figures?.points ?? [], paired: figures?.pairedPoints ?? [], form: form)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 4)
            HStack(spacing: 8) {
                Text(sourceLine).font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if tile.pinnedRange != nil {
                    Text(range.longName)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Theme.fill, in: Capsule())
                        .help("Pinned to its own range")
                }
            }
            if dash.editing { editBar }
        }
        .padding(.horizontal, Theme.tilePadding)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.tileCorner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.tileCorner, style: .continuous)
                .strokeBorder(dash.editing ? Theme.accent : Theme.line.opacity(0.6),
                              style: StrokeStyle(lineWidth: dash.editing ? 2 : 1, dash: dash.editing ? [6, 4] : []))
        }
        .opacity(dash.dragging == tile.id ? 0.4 : 1)
        .contentShape(RoundedRectangle(cornerRadius: Theme.tileCorner))
        .onTapGesture { if !dash.editing, let m = measure { model.dashboardPath.append(m) } }
        .onHover { hovering = $0 }
        .modifier(TileDrag(dash: dash, tile: tile))
        .modifier(TileResizeHandles(dash: dash, tile: tile))
        .help(dash.editing || isWorkouts ? "" : "Open \(title)")
        .task(id: "\(tile.measureID)-\(range.rawValue)-\(dash.sourceID ?? 0)-\(model.version(of: tile.measureID))-\(dash.version)") { await load() }
    }

    private var editBar: some View {
        HStack(spacing: 12) {
            Label("Move", systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                .help("Drag the tile to move it")
            Button("Resize") { dash.resize(tile) }
                .help("Steps through 1×1, 2×1, 1×2 and 2×2")
            Menu("Pin Range") {
                ForEach(ChartRange.allCases) { r in
                    Button(r.longName) { dash.pin(tile, r) }
                }
                if tile.pinnedRange != nil {
                    Divider()
                    Button("Follow the Board") { dash.pin(tile, nil) }
                }
            }
            .menuStyle(.button).buttonStyle(.plain).fixedSize()
            Button("Remove", role: .destructive) { withAnimation(.snappy) { dash.remove(tile: tile.id) } }
            Spacer(minLength: 0)
        }
        .labelStyle(.titleOnly)
        .buttonStyle(.plain)
        .font(Theme.caption)
        .foregroundStyle(Theme.accent)
        .padding(.top, 5)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    // MARK: Words

    private var title: String {
        if isWorkouts { return "Workouts" }
        if paired != nil { return "Blood pressure" }
        return measure?.name ?? "A removed metric"
    }

    private var unit: String { measure?.displayUnit ?? "" }

    private var headline: String {
        guard let f = figures else { return " " }
        guard let a = f.average else { return "–" }
        if isWorkouts { return String(format: "%.1f", a) }
        if let p = f.pairedAverage { return "\(Int(a.rounded()))/\(Int(p.rounded()))" }
        return Format.number(a, unit: unit)
    }

    private var unitLine: String {
        if isWorkouts { return "per week" }
        guard let m = measure else { return "" }
        if m.isSleep { return "avg per night" }
        if m.adds { return unit.isEmpty ? "avg per day" : "\(unit) per day" }
        return unit.isEmpty ? "avg" : unit
    }

    private var changeLine: String {
        guard let f = figures else { return " " }
        guard f.average != nil else {
            let last = f.lastData.map { "Nothing in this range. Last on \($0.formatted(.dateTime.day().month(.abbreviated).year()))" } ?? "No data yet"
            // A source kept apart from this metric may hold the recent data: say where it went.
            guard let apart = f.apartWithData.first else { return last }
            return "\(last). \(apart) has data in this range"
        }
        guard range != .all else { return "Across all history" }
        guard let a = f.average, let p = f.previousAverage else { return "Nothing before this to compare" }
        let d = a - p
        let than = "than \(range.previousLabel)"
        if abs(d) < max(abs(p) * 0.005, 0.05) { return "No change" }
        if measure?.isSleep == true {
            return "\(Int((abs(d) * 60).rounded())) min \(d > 0 ? "more" : "less") \(than)"
        }
        if measure?.adds == true, p != 0 {
            return "\(Int((abs(d) / p * 100).rounded()))% \(d > 0 ? "higher" : "lower") \(than)"
        }
        let amount = isWorkouts ? String(format: "%.1f", abs(d)) : Format.number(abs(d), unit: unit)
        return "\(amount) \(d > 0 ? (isWorkouts ? "more" : "higher") : (isWorkouts ? "fewer" : "lower")) \(than)"
    }

    private var sourceLine: String {
        let names = figures?.sources ?? []
        guard !names.isEmpty else { return " " }
        func list(_ n: [String]) -> String {
            switch n.count {
            case 1: n[0]
            case 2: "\(n[0]) and \(n[1])"
            default: "\(n[0]), \(n[1]) and \(n.count - 2) more"
            }
        }
        if dash.sourceID != nil { return names[0] }
        if isWorkouts { return list(names) + (names.count > 1 ? ", matched" : "") }
        if measure != nil { return names.count > 1 ? list(names) + ", merged" : names[0] }
        return names[0]
    }

    // MARK: Loading

    private func load() async {
        guard let db = model.database else { return }
        let m = measure, p = paired, src = dash.sourceID ?? 0, r = range, b = bars, workouts = isWorkouts
        let to = Merger.calendar.date(byAdding: .day, value: 1, to: Merger.calendar.startOfDay(for: Date()))!
        let from = r.seconds.map { to.addingTimeInterval(-$0) }
        let f = await Task.detached(priority: .userInitiated) { () -> TileFigures? in
            try? db.pool.read { db in
                if workouts { return try TileFigures.workouts(from: from, to: to, sourceID: src, in: db) }
                guard let m else { return nil }
                return try TileFigures.load(m, paired: p, from: from, to: to, sourceID: src, bars: b, in: db)
            }
        }.value
        figures = f ?? TileFigures()
        DashboardBench.tileLoaded()
    }
}

/// Dragging tiles while editing: the others make room as the tile passes over them.
private struct TileDrag: ViewModifier {
    var dash: DashboardModel
    var tile: Tile

    func body(content: Content) -> some View {
        if dash.editing {
            content
                .onDrag {
                    dash.dragging = tile.id
                    return NSItemProvider(object: String(tile.id) as NSString)
                }
                .onDrop(of: [.text], delegate: TileDropDelegate(dash: dash, target: tile.id))
        } else {
            content
        }
    }
}

private struct TileDropDelegate: DropDelegate {
    var dash: DashboardModel
    var target: Int64

    func dropEntered(info: DropInfo) {
        withAnimation(.snappy(duration: 0.25)) { dash.moveDragged(onto: target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dash.dragging = nil
        return true
    }
}

// MARK: - Small chart

/// A tile's chart: columns for amounts that add up, a line for readings (marked at each reading when
/// they're occasional), two lines for paired readings.
/// No axis labels, three faint horizontal lines.
struct TileChart: View {
    var points: [ChartPoint]
    var paired: [ChartPoint]
    var form: ChartForm
    private var bars: Bool { form == .columns }

    var body: some View {
        Chart {
            if bars {
                ForEach(points, id: \.date) { p in
                    BarMark(x: .value("Date", p.date, unit: Self.unit(points)), y: .value("Value", p.value))
                        .foregroundStyle(Theme.chartFirst)
                        .cornerRadius(1.5)
                }
            } else {
                LinePlot(points, x: .value("Date", \.date), y: .value("Value", \.value), series: .value("Line", \.series))
                    .foregroundStyle(Theme.chartFirst)
                    .lineStyle(StrokeStyle(lineWidth: Theme.chartLineWidth, lineCap: .round, lineJoin: .round))
                if form == .dots, points.count <= 60 {
                    ForEach(points, id: \.date) { p in
                        PointMark(x: .value("Date", p.date), y: .value("Value", p.value))
                            .foregroundStyle(Theme.chartFirst).symbolSize(14)
                    }
                    ForEach(paired.count <= 60 ? paired : [], id: \.date) { p in
                        PointMark(x: .value("Date", p.date), y: .value("Value", p.value))
                            .foregroundStyle(Theme.chartSecond).symbolSize(14)
                    }
                }
                if !paired.isEmpty {
                    LinePlot(paired.map { var q = $0; q.series = 1; return q },
                             x: .value("Date", \.date), y: .value("Value", \.value), series: .value("Line", \.series))
                        .foregroundStyle(Theme.chartSecond)
                        .lineStyle(StrokeStyle(lineWidth: Theme.chartLineWidth, lineCap: .round, lineJoin: .round, dash: [5, 4]))
                }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) { _ in AxisGridLine().foregroundStyle(Theme.line.opacity(0.6)) }
        }
        .chartYScale(domain: .automatic(includesZero: bars))
        .chartLegend(.hidden)
        .allowsHitTesting(false)
    }

    /// The bar width: the gap between points.
    static func unit(_ points: [ChartPoint]) -> Calendar.Component {
        guard points.count > 1 else { return .day }
        let gap = points[1].date.timeIntervalSince(points[0].date)
        return gap > 20 * 86400 ? .month : gap > 3 * 86400 ? .weekOfYear : .day
    }
}

// MARK: - Add Chart

/// A searchable list of measures. Picking one adds its tile at the end of the board.
struct AddChartSheet: View {
    @Environment(AppModel.self) private var model
    var pick: (Int64) -> Void
    var cancel: () -> Void
    @State private var search = ""

    private var shown: [(Int64, String, String)] {
        var all = model.measures.map { ($0.id, $0.name, $0.group) }
        all.insert((Tile.workoutsID, "Workouts", "Activity"), at: 0)
        return search.isEmpty ? all : all.filter { $0.1.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Chart").font(Theme.sectionTitle)
            TextField("Search metrics", text: $search).textFieldStyle(.roundedBorder)
            List(shown, id: \.0) { m in
                Button { pick(m.0) } label: {
                    HStack {
                        Text(m.1)
                        Spacer()
                        Text(m.2).foregroundStyle(Theme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.bordered)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420, height: 480)
    }
}

// MARK: - Timing

/// `Seshat --bench-dashboard <file>`: writes how long the dashboard took from launch until every
/// tile on the board had its figures, then quits.
@MainActor
enum DashboardBench {
    static let launched = Date()
    static var output: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--bench-dashboard"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }()
    static var loaded = 0
    static weak var dash: DashboardModel?

    static func tileLoaded() {
        guard let output, let dash else { return }
        loaded += 1
        guard loaded == dash.tiles.count else { return }
        let ms = Int(Date().timeIntervalSince(launched) * 1000)
        try? "Dashboard ready \(ms) ms after launch, \(dash.tiles.count) tiles on \(dash.current?.name ?? "?")\n"
            .write(to: output, atomically: true, encoding: .utf8)
        self.output = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }
}

/// Add Chart and Rename Board.
private struct Popups: ViewModifier {
    var dash: DashboardModel
    @Binding var showPicker: Bool
    @Binding var renaming: Board?
    @Binding var newName: String
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showPicker) {
                AddChartSheet { m in
                    dash.add(measureID: m)
                    showPicker = false
                } cancel: { showPicker = false }
            }
            .alert("Rename Board", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Rename") { if let b = renaming { dash.rename(b.id, to: newName) }; renaming = nil }
                Button("Cancel", role: .cancel) { renaming = nil }
            }
    }
}

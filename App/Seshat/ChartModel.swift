import SwiftUI
import SeshatCore

/// One device of a combined source, which can be drawn on its own.
struct LineDevice: Identifiable, Hashable {
    var id: Int64
    var name: String
}

/// One source drawn on its own, when the user picks sources.
struct SourceLine: Identifiable {
    var id: Int64
    var name: String
    var color: Color
    var points: [ChartPoint]
}

enum ChartRange: String, CaseIterable, Identifiable {
    case week = "7D", month = "30D", quarter = "90D", year = "1Y", all = "All"
    var id: String { rawValue }
    var seconds: TimeInterval? {
        switch self {
        case .week: 7 * 86400
        case .month: 30 * 86400
        case .quarter: 90 * 86400
        case .year: 365 * 86400
        case .all: nil
        }
    }
    var previousLabel: String {
        switch self {
        case .week: "the previous 7 days"
        case .month: "the previous 30 days"
        case .quarter: "the previous 90 days"
        case .year: "the previous year"
        case .all: ""
        }
    }
}

/// The state behind one measure's chart: what's in view, what's loaded, and at what size.
///
/// Zooming and panning only move `domain`. Points are read again only when the right summary
/// size changes or the view leaves the loaded stretch, which holds three screens' worth.
@MainActor
@Observable
final class ChartModel {
    let measure: MeasureListItem
    let database: AppDatabase

    private(set) var extent: ClosedRange<Date>
    private(set) var domain: ClosedRange<Date>
    var grouping: SummarySize = .week { didSet { refresh(force: true) } }

    private(set) var resolution: ChartResolution = .summary(.week)
    private(set) var main: [ChartPoint] = []
    private(set) var sourceLines: [SourceLine] = []
    private(set) var overlayPoints: [ChartPoint] = []
    private(set) var history: [ChartPoint] = []
    private(set) var events: [ChartEvent] = []
    /// What's drawn: only the points in view (plus one either side), so the chart never handles
    /// more than about one point per pixel however much is loaded.
    private(set) var visibleMain: [ChartPoint] = []
    private(set) var visibleLines: [SourceLine] = []
    private(set) var visibleOverlay: [ChartPoint] = []
    private(set) var yDomain: ClosedRange<Double> = 0...1
    private(set) var overlayDomain: ClosedRange<Double> = 0...1
    private(set) var stats: MeasureStats?
    private(set) var sources: [PriorityRow] = []
    /// Sources kept apart from this metric, each a metric of its own.
    private(set) var apart: Set<Int64> = []
    /// Sources left out of this metric altogether.
    private(set) var leftOut: Set<Int64> = []
    /// Sources used only on days the others have nothing.
    private(set) var gapFill: Set<Int64> = []
    /// For a running total, where the Totals feed takes over: Apple Health's totals from then on.
    private(set) var joinDate: Date?
    /// The devices of each combined source that recorded this metric, in their inner order.
    private(set) var devicesOf: [Int64: [LineDevice]] = [:]

    var overlay: MeasureListItem? { didSet { refresh(force: true) } }
    /// nil: all sources, merged. Otherwise the sources drawn one line each: a source's id, or
    /// minus a device's id for one device of a combined source.
    var chosenSources: Set<Int64>? { didSet { refresh(force: true) } }
    var pointer: Date?

    var plotWidth: CGFloat = 800 {
        didSet { if abs(plotWidth - oldValue) > 40 { refresh(force: false) } }
    }

    @ObservationIgnored private var loaded: ClosedRange<Date>?
    /// How many times points were read, for the benchmark.
    @ObservationIgnored var loads = 0
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private let animation = FrameAnimation()
    @ObservationIgnored var reduceMotion = false
    /// Visible-range indices into `main`, kept so the y scale is cheap to recompute.
    @ObservationIgnored private var sourceNames: [Int64: String] = [:]

    static let palette: [Color] = [Theme.chartFirst, Theme.chartSecond, .orange, .purple, .pink, .teal, .brown, .indigo]

    init?(measure: MeasureListItem, database: AppDatabase) {
        self.measure = measure
        self.database = database
        guard let (a, b) = try? database.pool.read({ try ChartData.extent(measureID: measure.id, in: $0) }) else { return nil }
        extent = a...b
        let start = max(a, b.addingTimeInterval(-90 * 86400))
        domain = start...b
        grouping = .day
        loadSources()
        history = (try? database.pool.read { db in
            try ChartData.points(measure, sourceID: 0, resolution: .summary(.month), from: a, to: b, in: db)
        }) ?? []
        refresh(force: true)
    }

    func sourceName(_ id: Int64) -> String { sourceNames[id] ?? "Unknown source" }

    func reloadSources() {
        loadSources()
    }

    private func loadSources() {
        sources = (try? Merger.priorities(measureID: measure.id, in: database)) ?? []
        apart = (try? KeptApart.sources(measureID: measure.id, in: database)) ?? []
        leftOut = (try? KeptApart.leftOut(measureID: measure.id, in: database)) ?? []
        gapFill = (try? KeptApart.gapFill(measureID: measure.id, in: database)) ?? []
        joinDate = FeedJoin.isRunningTotal(measure.type)
            ? (try? database.pool.read { db in try FeedJoin.joinHour(db) }).flatMap { $0 }.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            : nil
        devicesOf = ((try? SourceOrder.combinedDevices(measureID: measure.id, in: database)) ?? [:])
            .mapValues { $0.map { LineDevice(id: $0.id, name: $0.name) } }
        var names = Dictionary(sources.map { ($0.sourceID, $0.name) }, uniquingKeysWith: { a, _ in a })
        for devices in devicesOf.values { for d in devices { names[-d.id] = d.name } }
        sourceNames = names
        // After the join, a running total's hours come from the Totals feed, merged by Apple Health.
        sourceNames[FeedJoin.appleHealthSource] = FeedJoin.appleHealthName
        if let chosen = chosenSources {
            let known = Set(names.keys)
            if !chosen.isSubset(of: known) { chosenSources = chosen.intersection(known) }
        }
    }

    // MARK: Moving the view

    var span: TimeInterval { domain.upperBound.timeIntervalSince(domain.lowerBound) }
    var fullSpan: TimeInterval { extent.upperBound.timeIntervalSince(extent.lowerBound) }

    /// Sets what's in view, kept inside the data and no closer than an hour.
    func setDomain(_ lower: Date, _ upper: Date) {
        var lo = lower, hi = upper
        let minSpan: TimeInterval = 3600
        let pad = fullSpan * 0.02
        let first = extent.lowerBound.addingTimeInterval(-pad), last = extent.upperBound.addingTimeInterval(pad)
        let maxSpan = last.timeIntervalSince(first)
        var s = hi.timeIntervalSince(lo)
        if s < minSpan { let mid = lo.addingTimeInterval(s / 2); lo = mid.addingTimeInterval(-minSpan / 2); hi = mid.addingTimeInterval(minSpan / 2); s = minSpan }
        if s > maxSpan { lo = first; hi = last; s = maxSpan }
        if lo < first { lo = first; hi = first.addingTimeInterval(s) }
        if hi > last { hi = last; lo = last.addingTimeInterval(-s) }
        domain = lo...hi
        refresh(force: false)
    }

    /// Zooms by `factor` (above 1 zooms in) keeping `anchor` (0 to 1 across the plot) still.
    func zoom(by factor: Double, anchor: Double) {
        let newSpan = span / factor
        let pivot = domain.lowerBound.addingTimeInterval(span * anchor)
        setDomain(pivot.addingTimeInterval(-newSpan * anchor), pivot.addingTimeInterval(newSpan * (1 - anchor)))
    }

    /// Moves the view by a fraction of its width.
    func pan(by fraction: Double) {
        let shift = span * fraction
        setDomain(domain.lowerBound.addingTimeInterval(shift), domain.upperBound.addingTimeInterval(shift))
    }

    // MARK: Zoom level

    /// The narrowest view the zoom slider reaches.
    static let minZoomSpan: TimeInterval = 6 * 3600
    /// The widest: all of the history, with the small margin either side.
    var maxZoomSpan: TimeInterval { max(fullSpan * 1.04, Self.minZoomSpan * 2) }
    /// Whether all of the history is in view.
    var showsAll: Bool { span >= fullSpan * 0.99 }

    /// The zoom level, 0 (closest) to 1 (all history), on a log scale so each step feels the same.
    var zoomLevel: Double {
        get {
            let lo = log(Self.minZoomSpan), hi = log(maxZoomSpan)
            return min(max((log(span) - lo) / (hi - lo), 0), 1)
        }
        set { setSpan(exp(log(Self.minZoomSpan) + (log(maxZoomSpan) - log(Self.minZoomSpan)) * newValue)) }
    }

    /// Changes how much is in view. Stays pinned to the latest reading when that is in view,
    /// otherwise keeps the middle still.
    func setSpan(_ s: TimeInterval) {
        let atEnd = domain.upperBound >= extent.upperBound.addingTimeInterval(-span * 0.01)
        let anchor = atEnd ? 1.0 : 0.5
        let pivot = domain.lowerBound.addingTimeInterval(span * anchor)
        stepGroupingDown(for: s)
        setDomain(pivot.addingTimeInterval(-s * anchor), pivot.addingTimeInterval(s * (1 - anchor)))
    }

    /// Shows all of the history.
    func showAll() { show(.all) }

    /// "the previous 90 days" and the like, for the stretch just before what's in view.
    var previousLabel: String {
        let days = span / 86400
        if days < 1.5 { return "the previous \(max(Int((span / 3600).rounded()), 1)) hours" }
        if days < 60 { return "the previous \(Int(days.rounded())) days" }
        if days < 330 { return "the previous \(Int((days / 30.44).rounded())) months" }
        let years = days / 365.25
        return years < 1.5 ? "the previous year" : "the previous \(Int(years.rounded())) years"
    }

    /// A grouping too long for a view `s` wide steps down to the longest that fits.
    private func stepGroupingDown(for s: TimeInterval) {
        if !ChartData.fits(grouping, span: s) {
            grouping = [SummarySize.month, .week, .day, .hour].first { ChartData.fits($0, span: s) } ?? .hour
        }
    }

    func show(_ r: ChartRange) {
        let target: ClosedRange<Date>
        if let s = r.seconds {
            target = max(extent.lowerBound, extent.upperBound.addingTimeInterval(-s))...extent.upperBound
        } else {
            target = extent
        }
        stepGroupingDown(for: target.upperBound.timeIntervalSince(target.lowerBound))
        animate(to: target)
    }

    /// Centres the view on a moment, keeping its width.
    func centre(on date: Date) {
        setDomain(date.addingTimeInterval(-span / 2), date.addingTimeInterval(span / 2))
    }

    /// Eases to a new view. Zooms in even steps of scale, so a big change doesn't rush at the start.
    func animate(to target: ClosedRange<Date>) {
        let from = domain
        guard !reduceMotion else { setDomain(target.lowerBound, target.upperBound); return }
        let s0 = log(from.upperBound.timeIntervalSince(from.lowerBound)), s1 = log(target.upperBound.timeIntervalSince(target.lowerBound))
        let c0 = from.lowerBound.timeIntervalSince1970 + exp(s0) / 2, c1 = target.lowerBound.timeIntervalSince1970 + exp(s1) / 2
        animation.run(duration: 0.45) { [weak self] f in
            guard let self else { return }
            let s = exp(s0 + (s1 - s0) * f), c = c0 + (c1 - c0) * f
            self.setDomain(Date(timeIntervalSince1970: c - s / 2), Date(timeIntervalSince1970: c + s / 2))
        }
    }

    // MARK: Loading

    /// Reads points again if the summary size should change or the view has left the loaded stretch.
    func refresh(force: Bool) {
        let res = ChartData.resolution(span: span, maxPoints: Double(max(plotWidth, 200)) * 1.5, grouping: grouping)
        let needsLoad = force || res != resolution || loaded.map { !($0.lowerBound <= domain.lowerBound && $0.upperBound >= domain.upperBound) } ?? true
        if needsLoad { load(res) }
        updateYDomain()
        updateVisible()
        scheduleStats()
    }

    /// The slowest read so far and what it was, for the benchmark.
    @ObservationIgnored var slowestLoad: (ms: Double, what: String) = (0, "")

    private func load(_ res: ChartResolution) {
        let started = Date()
        defer {
            let ms = Date().timeIntervalSince(started) * 1000
            if ms > slowestLoad.ms { slowestLoad = (ms, "\(res) over \(Int(span / 86400)) days") }
        }
        let from = domain.lowerBound.addingTimeInterval(-span), to = domain.upperBound.addingTimeInterval(span)
        let m = measure, overlay = overlay, chosen = chosenSources
        // Each chosen line in the priority order: a source, then its chosen devices.
        let lineIDs = sources.flatMap { [$0.sourceID] + (devicesOf[$0.sourceID] ?? []).map { -$0.id } }
        do {
            let (main, lines, over, events) = try database.pool.read { db -> ([ChartPoint], [(Int64, [ChartPoint])], [ChartPoint], [ChartEvent]) in
                let main = chosen == nil ? try ChartData.points(m, sourceID: 0, resolution: res, from: from, to: to, in: db) : []
                var lines: [(Int64, [ChartPoint])] = []
                if let chosen {
                    for id in lineIDs where chosen.contains(id) {
                        lines.append((id, try ChartData.points(m, sourceID: id, resolution: res, from: from, to: to, in: db)))
                    }
                }
                // The overlay uses the same size, so both lines have matching points.
                let over = try overlay.map { try ChartData.points($0, sourceID: 0, resolution: res, from: from, to: to, in: db) } ?? []
                let events = try ChartEvent.workouts(from: from, to: to, in: db)
                return (main, lines, over, events)
            }
            let gap = Self.solidGap(res)
            self.main = Self.segmented(main, gap: gap, base: 0)
            self.sourceLines = lines.enumerated().map { i, l in
                SourceLine(id: l.0, name: sourceName(l.0), color: Self.palette[i % Self.palette.count],
                           points: Self.segmented(l.1, gap: gap, base: (i + 2) * 1_000_000))
            }
            self.overlayPoints = Self.segmented(over, gap: gap, base: 1_000_000)
            self.events = events
            resolution = res
            loaded = from...to
            loads += 1
        } catch {
            main = []
        }
    }

    /// The longest gap a solid line crosses: neighbouring points only. Single records allow an hour.
    static func solidGap(_ res: ChartResolution) -> TimeInterval {
        switch res { case .raw: 3600; case .summary(let s): s.seconds * 1.5 }
    }

    /// The longest gap a dotted "no readings" line crosses. Longer gaps, such as a missing day at
    /// hourly detail, stay as breaks. Values are never filled in: the dotted line only joins real readings.
    var bridgeGap: TimeInterval {
        switch resolution {
        case .raw: 24 * 3600
        case .summary(let s):
            switch s {
            case .hour: 24 * 3600
            case .day: 4 * 86400
            case .week: 4 * 7 * 86400
            case .month: 95 * 86400
            }
        }
    }

    /// Pairs of real readings either side of a gap short enough to bridge, each pair its own series.
    static func bridges(_ pts: [ChartPoint], limit: TimeInterval, base: Int) -> [ChartPoint] {
        var out: [ChartPoint] = []
        guard pts.count > 1 else { return out }
        var n = base
        for i in 1..<pts.count where pts[i].series != pts[i - 1].series
            && pts[i].date.timeIntervalSince(pts[i - 1].date) <= limit {
            var a = pts[i - 1], b = pts[i]
            a.series = n; b.series = n
            out.append(a); out.append(b)
            n += 1
        }
        return out
    }

    /// Readings with no neighbour close enough for a solid line, which would otherwise not show.
    static func singles(_ pts: [ChartPoint]) -> [ChartPoint] {
        pts.indices.filter { i in
            (i == 0 || pts[i - 1].series != pts[i].series) && (i == pts.count - 1 || pts[i + 1].series != pts[i].series)
        }.map { pts[$0] }
    }

    /// Numbers each stretch of points between long gaps, starting at `base`, so every line and
    /// every stretch is its own series.
    static func segmented(_ pts: [ChartPoint], gap: TimeInterval, base: Int) -> [ChartPoint] {
        var out = pts
        var n = base
        for i in out.indices {
            if i > 0, out[i].date.timeIntervalSince(out[i - 1].date) > gap { n += 1 }
            out[i].series = n
        }
        return out
    }

    // MARK: Scales

    /// The y range of what's in view, with a little room above and below.
    private func updateYDomain() {
        let lo = domain.lowerBound, hi = domain.upperBound
        func inView(_ pts: [ChartPoint]) -> ArraySlice<ChartPoint> {
            guard !pts.isEmpty else { return [] }
            let a = max(0, firstIndex(pts, atOrAfter: lo) - 1), b = min(pts.count, firstIndex(pts, atOrAfter: hi) + 1)
            return a < b ? pts[a..<b] : []
        }
        /// The line's own values set the scale. Highs and lows widen it only as far as most of them
        /// reach, so one stray reading (a 0 bpm glitch) doesn't squash everything else.
        func bounds(_ pts: ArraySlice<ChartPoint>) -> (Double, Double)? {
            guard let first = pts.first else { return nil }
            var a = first.value, b = first.value
            for p in pts { a = min(a, p.value); b = max(b, p.value) }
            if pts.contains(where: { $0.low != $0.value || $0.high != $0.value }) {
                let lows = pts.map(\.low).sorted(), highs = pts.map(\.high).sorted()
                a = min(a, lows[Int(Double(lows.count - 1) * 0.02)])
                b = max(b, highs[Int(Double(highs.count - 1) * 0.98)])
            }
            return (a, b)
        }
        var range: (Double, Double)?
        for pts in [main] + sourceLines.map(\.points) {
            if let r = bounds(inView(pts)) { range = range.map { (min($0.0, r.0), max($0.1, r.1)) } ?? r }
        }
        if let r = range {
            var (a, b) = r
            if measure.adds { a = min(a, 0) }
            if b - a < 1e-9 { a -= 1; b += 1 }
            let pad = (b - a) * 0.08
            yDomain = (measure.adds ? a : a - pad)...(b + pad)
        }
        if let r = bounds(inView(overlayPoints)) {
            var (a, b) = r
            if overlay?.adds == true { a = min(a, 0) }
            if b - a < 1e-9 { a -= 1; b += 1 }
            let pad = (b - a) * 0.08
            overlayDomain = (a - pad)...(b + pad)
        }
    }

    private func slice(_ pts: [ChartPoint]) -> [ChartPoint] {
        guard !pts.isEmpty else { return [] }
        let a = max(0, firstIndex(pts, atOrAfter: domain.lowerBound) - 1)
        let b = min(pts.count, firstIndex(pts, atOrAfter: domain.upperBound) + 1)
        return a < b ? Array(pts[a..<b]) : []
    }

    /// Cuts the loaded points down to what's in view, and moves the overlay onto the main scale.
    private func updateVisible() {
        visibleMain = slice(main)
        visibleLines = sourceLines.map { var l = $0; l.points = slice($0.points); return l }
        let m = yDomain, o = overlayDomain
        let k = (m.upperBound - m.lowerBound) / (o.upperBound - o.lowerBound)
        visibleOverlay = slice(overlayPoints).map { p in
            var q = p
            q.value = m.lowerBound + (p.value - o.lowerBound) * k
            q.low = q.value; q.high = q.value
            return q
        }
    }

    /// Main-scale position for an overlay value, and back.
    func overlayValue(atMain y: Double) -> Double {
        let m = yDomain, o = overlayDomain
        return o.lowerBound + (y - m.lowerBound) * (o.upperBound - o.lowerBound) / (m.upperBound - m.lowerBound)
    }

    func firstIndex(_ pts: [ChartPoint], atOrAfter d: Date) -> Int {
        var lo = 0, hi = pts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pts[mid].date < d { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// One data set's value at the hovered moment, for the hover card and its dot.
    struct HoverRow: Identifiable {
        var id: String
        var name: String?
        /// For the merged line, the source its figure came from.
        var detail: String?
        var color: Color
        var dashed = false
        /// The point as stored, for the card's figure.
        var point: ChartPoint
        /// Where its dot goes on the plot's own scale (an overlay is drawn moved onto it).
        var plotted: Double
        var measure: MeasureListItem
    }

    /// Every data set on show at the moment nearest `d`: the merged line, or each chosen source
    /// or device, then the overlay. Each reads its own nearest point, so a card never shows one
    /// line's figure beside another line's dot. A line with nothing close enough is left out.
    func hover(at d: Date) -> (date: Date, rows: [HoverRow])? {
        // The first line on show decides the moment; the others are read at that moment.
        let first: [ChartPoint] = !main.isEmpty ? main : (sourceLines.first { !$0.points.isEmpty }?.points ?? overlayPoints)
        guard let anchor = Self.closest(first, to: d, within: .infinity, firstIndex) else { return nil }
        let at = anchor.date
        // Close enough to count as the same moment: half a summary, or a few pixels of records.
        let reach: TimeInterval = {
            switch resolution {
            case .summary(let size): return size.seconds / 2
            case .raw: return max(span / Double(max(plotWidth, 1)) * 8, 1)
            }
        }()
        var rows: [HoverRow] = []
        if !main.isEmpty, let p = Self.closest(main, to: at, within: reach, firstIndex) {
            rows.append(HoverRow(id: "main", name: measure.name, detail: measure.sourceCount > 1 ? sourceName(p.source) : nil,
                                 color: Theme.chartFirst, point: p, plotted: p.value, measure: measure))
        }
        for line in sourceLines {
            if let p = Self.closest(line.points, to: at, within: reach, firstIndex) {
                rows.append(HoverRow(id: "line\(line.id)", name: line.name, color: line.color, point: p, plotted: p.value, measure: measure))
            }
        }
        if let over = overlay, let p = Self.closest(overlayPoints, to: at, within: reach, firstIndex) {
            let m = yDomain, o = overlayDomain
            let y = m.lowerBound + (p.value - o.lowerBound) * (m.upperBound - m.lowerBound) / (o.upperBound - o.lowerBound)
            rows.append(HoverRow(id: "overlay", name: over.name, color: Theme.chartSecond, dashed: true, point: p, plotted: y, measure: over))
        }
        return rows.isEmpty ? nil : (at, rows)
    }

    static func closest(_ pts: [ChartPoint], to d: Date, within reach: TimeInterval,
                        _ firstIndex: ([ChartPoint], Date) -> Int) -> ChartPoint? {
        guard !pts.isEmpty else { return nil }
        let i = firstIndex(pts, d)
        var best: ChartPoint?
        var gap = TimeInterval.infinity
        for j in [i - 1, i] where j >= 0 && j < pts.count {
            let g = abs(pts[j].date.timeIntervalSince(d))
            if g < gap { gap = g; best = pts[j] }
        }
        return gap <= reach ? best : nil
    }

    // MARK: Stat tiles

    /// The tiles follow what's in view, once it has stopped moving.
    private func scheduleStats() {
        statsTask?.cancel()
        let m = measure, db = database, a = domain.lowerBound, b = domain.upperBound
        let delay = stats == nil ? 0 : 250
        statsTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled else { return }
            let s = await Task.detached { try? db.pool.read { try MeasureStats.load(m, from: a, to: b, in: $0) } }.value
            guard !Task.isCancelled else { return }
            self?.stats = s
        }
    }
}

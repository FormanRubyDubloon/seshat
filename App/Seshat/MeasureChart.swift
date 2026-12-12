import SwiftUI
import Charts
import AppKit
import SeshatCore

/// How the chart is drawn. "Rich" is the chart-styling test: heavier line, a fill, and a glow.
enum ChartStyle: String, CaseIterable, Identifiable {
    case standard, rich
    var id: String { rawValue }
    var title: String { self == .standard ? "Standard" : "Rich (styling test)" }
}

/// The measure screen's chart: events lane, the plot, the legend and the all-history strip.
struct MeasureChartView: View {
    @Bindable var chart: ChartModel
    var style: ChartStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var plotRect: CGRect = .zero
    @State private var hovering: CGPoint?
    @State private var dragLast: CGFloat?
    @State private var pinchLast: CGFloat?
    @State private var scroll = ScrollMonitor()
    /// The plot's height, set with the handle under the chart and kept between launches.
    @AppStorage("measureChartHeight") private var plotHeight: Double = 300
    @State private var resizeStart: Double?
    static let plotHeights: ClosedRange<Double> = 200...700

    /// The rich style's fill: each point reaching down to the floor of the chart.
    private var richFill: [ChartPoint] {
        let floor = chart.yDomain.lowerBound
        // Its own series numbers, so Swift Charts doesn't join it with the highs-and-lows band.
        return chart.visibleMain.map { var p = $0; p.low = floor; p.series += 500_000; return p }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            EventsLane(events: chart.events, domain: chart.domain)
                .frame(height: 22)
                .padding(.leading, plotRect.minX)
                .frame(width: plotRect.maxX > 0 ? plotRect.maxX : nil, alignment: .leading)
            plot
                .frame(height: min(max(plotHeight, Self.plotHeights.lowerBound), Self.plotHeights.upperBound))
            legend
            resizeHandle
        }
        .onAppear {
            chart.reduceMotion = reduceMotion
            scroll.install { event in handleScroll(event) }
        }
        .onDisappear { scroll.remove() }
        .onChange(of: reduceMotion) { chart.reduceMotion = reduceMotion }
    }

    /// Drag to make the chart taller or shorter; double-click to go back to the usual height.
    private var resizeHandle: some View {
        Capsule()
            .fill(Theme.textSecondary.opacity(0.35))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity, minHeight: 12)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in
                    let start = resizeStart ?? plotHeight
                    resizeStart = start
                    plotHeight = min(max(start + v.translation.height, Self.plotHeights.lowerBound), Self.plotHeights.upperBound)
                }
                .onEnded { _ in resizeStart = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { plotHeight = 300 })
            .help("Drag to change the chart's height. Double-click for the usual height.")
            .accessibilityLabel("Chart height")
            .accessibilityValue("\(Int(plotHeight)) points")
            .accessibilityAdjustableAction { d in
                plotHeight = min(max(plotHeight + (d == .increment ? 50 : -50), Self.plotHeights.lowerBound), Self.plotHeights.upperBound)
            }
    }

    // MARK: Plot

    private var plot: some View {
        Chart {
            if chart.sourceLines.isEmpty, let s = chart.stats, let lo = s.usualLow, let hi = s.usualHigh {
                RectangleMark(xStart: .value("Start", chart.domain.lowerBound), xEnd: .value("End", chart.domain.upperBound),
                              yStart: .value("Usual low", lo), yEnd: .value("Usual high", hi))
                    .foregroundStyle(Theme.chartFirst.opacity(Theme.chartBandOpacity))
            }
            if showsEnvelope {
                AreaPlot(chart.visibleMain, x: .value("Date", \.date), yStart: .value("Low", \.low), yEnd: .value("High", \.high),
                         series: .value("Stretch", \.series))
                    .foregroundStyle(Theme.textSecondary.opacity(0.11))
            }
            if style == .rich, chart.sourceLines.isEmpty, form != .columns {
                AreaPlot(richFill, x: .value("Date", \.date), yStart: .value("Base", \.low),
                         yEnd: .value("Value", \.value), series: .value("Stretch", \.series))
                    .foregroundStyle(LinearGradient(colors: [Theme.chartFirst.opacity(0.35), Theme.chartFirst.opacity(0.0)],
                                                    startPoint: .top, endPoint: .bottom))
            }
            if form == .columns && chart.sourceLines.isEmpty {
                let half = barWidth / 2
                ForEach(chart.visibleMain, id: \.date) { p in
                    RectangleMark(xStart: .value("Start", p.date.addingTimeInterval(-half)), xEnd: .value("End", p.date.addingTimeInterval(half)),
                            yStart: .value("Zero", 0), yEnd: .value(chart.measure.name, p.value))
                        .foregroundStyle(style == .rich
                            ? AnyShapeStyle(LinearGradient(colors: [Theme.chartFirst, Theme.chartFirst.opacity(0.45)], startPoint: .top, endPoint: .bottom))
                            : AnyShapeStyle(Theme.chartFirst))
                        .cornerRadius(barWidthPoints > 6 ? 2 : 0)
                }
            } else {
                LinePlot(chart.visibleMain, x: .value("Date", \.date), y: .value(chart.measure.name, \.value), series: .value("Stretch", \.series))
                    .foregroundStyle(Theme.chartFirst)
                    .lineStyle(StrokeStyle(lineWidth: style == .rich ? 2.5 : Theme.chartLineWidth, lineCap: .round, lineJoin: .round))
                    .shadow(color: style == .rich ? Theme.chartFirst.opacity(0.7) : .clear, radius: style == .rich ? 5 : 0)
                if form == .dots, chart.sourceLines.isEmpty, chart.visibleMain.count <= 400 {
                    ForEach(chart.visibleMain, id: \.date) { p in
                        PointMark(x: .value("Date", p.date), y: .value(chart.measure.name, p.value))
                            .foregroundStyle(Theme.chartFirst)
                            .symbolSize(chart.visibleMain.count > 120 ? 12 : 26)
                    }
                }
            }
            if form != .columns || !chart.sourceLines.isEmpty {
                gapMarks(form == .columns ? [] : chart.visibleMain, color: Theme.chartFirst, base: 700_000_000)
            }
            ForEach(chart.visibleLines) { line in
                LinePlot(line.points, x: .value("Date", \.date), y: .value(line.name, \.value), series: .value("Stretch", \.series))
                    .foregroundStyle(line.color)
                    .lineStyle(StrokeStyle(lineWidth: Theme.chartLineWidth, lineCap: .round, lineJoin: .round))
                gapMarks(line.points, color: line.color, base: 800_000_000 + Int(line.id) * 100_000)
            }
            if chart.overlay != nil {
                LinePlot(chart.visibleOverlay, x: .value("Date", \.date), y: .value("Overlay", \.value), series: .value("Stretch", \.series))
                    .foregroundStyle(Theme.chartSecond)
                    .lineStyle(StrokeStyle(lineWidth: Theme.chartLineWidth, lineCap: .round, lineJoin: .round, dash: [6, 5]))
                gapMarks(chart.visibleOverlay, color: Theme.chartSecond, base: 900_000_000)
            }
            if let h = hovered {
                RuleMark(x: .value("Pointer", h.date))
                    .foregroundStyle(Theme.textSecondary)
                    .lineStyle(StrokeStyle(lineWidth: 1))
                // A dot on every line on show, each at its own point.
                ForEach(h.rows) { r in
                    PointMark(x: .value("Pointer", r.point.date), y: .value("Value", r.plotted))
                        .foregroundStyle(r.color)
                        .symbolSize(40)
                }
            }
        }
        .chartXScale(domain: chart.domain)
        .chartYScale(domain: chart.yDomain)
        .chartYAxis {
            AxisMarks(position: .trailing) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let y = value.as(Double.self) {
                        Text(Format.number(y, unit: chart.measure.displayUnit)).frame(width: 44, alignment: .leading)
                    }
                }
            }
            if chart.overlay != nil {
                AxisMarks(position: .leading, values: overlayTicks) { value in
                    AxisValueLabel {
                        if let y = value.as(Double.self) {
                            Text(Format.number(chart.overlayValue(atMain: y), unit: chart.overlay?.displayUnit ?? ""))
                                .foregroundStyle(Theme.chartSecond)
                                .frame(width: 44, alignment: .trailing)
                        }
                    }
                }
            }
        }
        .chartPlotStyle { $0.clipped() }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                let frame = proxy.plotFrame.map { geo[$0] } ?? .zero
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            hovering = p
                            chart.pointer = proxy.value(atX: p.x - frame.minX, as: Date.self)
                        case .ended:
                            hovering = nil
                            chart.pointer = nil
                        }
                    }
                    .gesture(dragGesture(width: frame.width))
                    .simultaneousGesture(pinchGesture(frame: frame))
                    .onAppear { updatePlot(frame) }
                    .onChange(of: frame) { updatePlot(frame) }
                if let h = hovered, let x = proxy.position(forX: h.date) {
                    let px = frame.minX + x
                    let onLeft = px > frame.minX + frame.width * 0.62
                    callout(h.date, h.rows)
                        .fixedSize()
                        .frame(width: 1, alignment: onLeft ? .trailing : .leading)
                        .offset(x: onLeft ? px - 11 : px + 10, y: frame.minY + 8)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private var form: ChartForm { chart.measure.chartForm }

    /// Where a line has no readings: a faint dotted line between the readings either side of a
    /// short gap, and a dot for a reading with no neighbour near enough to join.
    @ChartContentBuilder
    private func gapMarks(_ pts: [ChartPoint], color: Color, base: Int) -> some ChartContent {
        LinePlot(ChartModel.bridges(pts, limit: chart.bridgeGap, base: base),
                 x: .value("Date", \.date), y: .value("No readings", \.value), series: .value("Stretch", \.series))
            .foregroundStyle(color.opacity(0.5))
            .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.5, 4.5]))
        if form != .dots {
            ForEach(ChartModel.singles(pts), id: \.date) { p in
                PointMark(x: .value("Date", p.date), y: .value("Reading", p.value))
                    .foregroundStyle(color)
                    .symbolSize(18)
            }
        }
    }

    /// A column's width in time: the summary size on show, or for single records a few points' worth.
    private var barWidth: TimeInterval {
        let pointsWide = max(plotRect.width, 200)
        switch chart.resolution {
        case .summary(let size): return size.seconds * 0.8
        case .raw: return chart.span / Double(pointsWide) * 3
        }
    }

    private var barWidthPoints: CGFloat { CGFloat(barWidth / max(chart.span, 1)) * max(plotRect.width, 200) }

    private var showsEnvelope: Bool {
        guard !chart.measure.adds, form != .dots, chart.sourceLines.isEmpty, case .summary = chart.resolution else { return false }
        return true
    }

    private var hovered: (date: Date, rows: [ChartModel.HoverRow])? {
        guard let d = chart.pointer else { return nil }
        return chart.hover(at: d)
    }

    private var overlayTicks: [Double] {
        let d = chart.yDomain
        return (0...4).map { d.lowerBound + (d.upperBound - d.lowerBound) * Double($0) / 4 }
    }

    private func updatePlot(_ frame: CGRect) {
        let rounded = frame.integral
        if plotRect != rounded { plotRect = rounded }
        if abs(chart.plotWidth - rounded.width) >= 1 { chart.plotWidth = rounded.width }
    }

    /// The hover card: the moment, then each data set on show with its colour, name and value.
    /// With one data set, its value is the card's large figure, as before.
    private func callout(_ date: Date, _ rows: [ChartModel.HoverRow]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(Format.pointDate(date, chart.resolution)).font(Theme.caption).foregroundStyle(Theme.textSecondary)
            if let time = Format.pointTime(date, chart.resolution) {
                Text(time).font(Theme.caption).foregroundStyle(Theme.textSecondary).monospacedDigit()
            }
            if rows.count == 1, let r = rows.first {
                Text(Format.value(r.point.value, r.measure, chart.resolution)).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                if let name = r.id == "main" ? r.detail : r.name {
                    Text(name).font(Theme.caption).foregroundStyle(Theme.textSecondary)
                }
            } else {
                Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 3) {
                    ForEach(rows) { r in
                        GridRow {
                            swatch(r)
                            Text([r.name ?? chart.measure.name, r.detail].compactMap { $0 }.joined(separator: " · "))
                                .font(Theme.caption).foregroundStyle(Theme.textSecondary)
                            Text(Format.value(r.point.value, r.measure, chart.resolution))
                                .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .padding(.top, 3)
            }
        }
        .lineLimit(1)
        // The card takes the width of its longest line, so the date and time are never cut off.
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.line))
        .shadow(color: .black.opacity(0.18), radius: 7, y: 4)
    }

    @ViewBuilder private func swatch(_ r: ChartModel.HoverRow) -> some View {
        if r.dashed {
            Path { p in p.move(to: CGPoint(x: 0, y: 1)); p.addLine(to: CGPoint(x: 12, y: 1)) }
                .stroke(r.color, style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
                .frame(width: 12, height: 2)
        } else {
            Circle().fill(r.color).frame(width: 8, height: 8).frame(width: 12)
        }
    }

    // MARK: Gestures

    private func dragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                let last = dragLast ?? 0
                chart.pan(by: -Double(v.translation.width - last) / Double(max(width, 1)))
                dragLast = v.translation.width
            }
            .onEnded { _ in dragLast = nil }
    }

    private func pinchGesture(frame: CGRect) -> some Gesture {
        MagnifyGesture()
            .onChanged { v in
                let last = pinchLast ?? 1
                let anchor = Double((v.startLocation.x - frame.minX) / max(frame.width, 1))
                chart.zoom(by: Double(v.magnification / last), anchor: min(max(anchor, 0), 1))
                pinchLast = v.magnification
            }
            .onEnded { _ in pinchLast = nil }
    }

    /// Scrolling sideways over the chart moves through time at the same zoom. Scrolling up and down
    /// scrolls the page as usual; the zoom slider and pinching change the zoom.
    private func handleScroll(_ e: NSEvent) -> Bool {
        guard hovering != nil, plotRect.width > 0 else { return false }
        let precise = e.hasPreciseScrollingDeltas
        let dy = Double(e.scrollingDeltaY) * (precise ? 1 : 10)
        let dx = Double(e.scrollingDeltaX) * (precise ? 1 : 10)
        guard dx != 0, abs(dx) >= abs(dy) else { return false }
        chart.pan(by: -dx / Double(plotRect.width))
        return true
    }

    // MARK: Legend and history strip

    private var legend: some View {
        HStack(spacing: 16) {
            if chart.sourceLines.isEmpty {
                legendDot(Theme.chartFirst, chart.measure.name)
                if chart.stats?.usualLow != nil {
                    legendSwatch(Theme.chartFirst.opacity(0.3), "Usual Range")
                }
                if showsEnvelope { legendSwatch(Theme.textSecondary.opacity(0.3), "Highs and Lows") }
                if form != .columns, !ChartModel.bridges(chart.visibleMain, limit: chart.bridgeGap, base: 0).isEmpty {
                    HStack(spacing: 6) {
                        Path { p in p.move(to: CGPoint(x: 1, y: 1)); p.addLine(to: CGPoint(x: 16, y: 1)) }
                            .stroke(Theme.chartFirst.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 4]))
                            .frame(width: 16, height: 2)
                        Text("No readings")
                    }
                    .help("A dotted line joins the readings either side of a short gap. Nothing is filled in. Longer gaps are left as breaks.")
                }
            } else {
                ForEach(chart.sourceLines) { legendDot($0.color, $0.name) }
            }
            if let over = chart.overlay {
                HStack(spacing: 6) {
                    Path { p in p.move(to: CGPoint(x: 0, y: 1)); p.addLine(to: CGPoint(x: 16, y: 1)) }
                        .stroke(Theme.chartSecond, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                        .frame(width: 16, height: 2)
                    Text("\(over.name) (overlay)")
                }
            }
            Spacer(minLength: 8)
            Text(Format.resolutionLabel(chart.resolution, chart.measure)).foregroundStyle(Theme.textSecondary)
            Text("All history").foregroundStyle(Theme.textSecondary)
            HistoryStrip(chart: chart).frame(width: 320, height: 22)
        }
        .font(Theme.caption)
    }

    private func legendDot(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 6) { Circle().fill(c).frame(width: 9, height: 9); Text(label).lineLimit(1) }
    }

    private func legendSwatch(_ c: Color, _ label: String) -> some View {
        HStack(spacing: 6) { RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 9, height: 9); Text(label) }
    }
}

/// A small chart of all history, with the part in view outlined. Click or drag to move the view.
struct HistoryStrip: View {
    var chart: ChartModel

    var body: some View {
        GeometryReader { geo in
            let full = chart.extent
            let fullSpan = full.upperBound.timeIntervalSince(full.lowerBound)
            let x0 = CGFloat(chart.domain.lowerBound.timeIntervalSince(full.lowerBound) / fullSpan) * geo.size.width
            let x1 = CGFloat(chart.domain.upperBound.timeIntervalSince(full.lowerBound) / fullSpan) * geo.size.width
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(Theme.fill)
                Chart {
                    LinePlot(chart.history, x: .value("Date", \.date), y: .value("Value", \.value))
                        .foregroundStyle(Theme.textSecondary.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
                .chartXScale(domain: full)
                .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
                .padding(.vertical, 3)
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Theme.chartFirst, lineWidth: 2)
                    .frame(width: max(8, min(x1, geo.size.width) - max(x0, 0)), height: geo.size.height)
                    .offset(x: max(0, min(x0, geo.size.width - 8)))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let f = min(max(v.location.x / geo.size.width, 0), 1)
                chart.centre(on: full.lowerBound.addingTimeInterval(fullSpan * Double(f)))
            })
        }
        .accessibilityLabel("All history. Click or drag to move the chart.")
    }
}

/// Events above the chart, at the same scale. Labels where there's room, ticks where there isn't.
struct EventsLane: View {
    var events: [ChartEvent]
    var domain: ClosedRange<Date>

    var body: some View {
        Canvas { ctx, size in
            let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
            guard span > 0 else { return }
            func x(_ d: Date) -> CGFloat { CGFloat(d.timeIntervalSince(domain.lowerBound) / span) * size.width }
            let visible = events.filter { $0.end >= domain.lowerBound && $0.start <= domain.upperBound }
            if visible.count > 30 {
                for e in visible {
                    let a = x(e.start), b = max(a + 1.5, x(e.end))
                    ctx.fill(Path(CGRect(x: a, y: 6, width: b - a, height: 10)), with: .color(Theme.textSecondary.opacity(0.3)))
                }
                return
            }
            var nextFree: CGFloat = -.infinity
            for e in visible {
                let a = max(0, x(e.start))
                let text = ctx.resolve(Text(e.label).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text))
                let w = text.measure(in: size).width + 16
                if a >= nextFree, a + w <= size.width + 40 {
                    let rect = CGRect(x: a, y: 1, width: w, height: 20)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 10), with: .color(Theme.fill))
                    ctx.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
                    nextFree = rect.maxX + 6
                } else {
                    let b = max(a + 1.5, x(e.end))
                    ctx.fill(Path(CGRect(x: a, y: 6, width: b - a, height: 10)), with: .color(Theme.textSecondary.opacity(0.45)))
                }
            }
        }
        .accessibilityLabel("\(events.count) workouts in view")
    }
}

/// Watches scroll-wheel events in the window and hands them to the chart under the pointer.
@MainActor
final class ScrollMonitor {
    private var token: Any?

    func install(_ handler: @escaping (NSEvent) -> Bool) {
        remove()
        token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            MainActor.assumeIsolated { handler(e) } ? nil : e
        }
    }

    func remove() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }
}

extension Format {
    /// "83", "9,480", "7h 12m", "4.6"
    static func number(_ v: Double, unit: String) -> String {
        if unit == "h" {
            let m = Int((v * 60).rounded())
            return "\(m / 60)h \(String(format: "%02d", m % 60))m"
        }
        if v == 0 { return "0" }
        if abs(v) >= 20 { return Int(v.rounded()).formatted() }
        if abs(v) >= 1 { return String(format: "%.1f", v) }
        return String(format: "%.2f", v)
    }

    static func value(_ v: Double, _ m: MeasureListItem, _ r: ChartResolution) -> String {
        let n = number(v, unit: m.displayUnit)
        if m.displayUnit == "h" || m.displayUnit.isEmpty { return n }
        return "\(n) \(m.displayUnit)"
    }

    static func pointDate(_ d: Date, _ r: ChartResolution) -> String {
        switch r {
        case .raw, .summary(.hour): return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
        case .summary(.day): return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
        case .summary(.week):
            let start = Merger.calendar.dateInterval(of: .weekOfYear, for: d)?.start ?? d
            return "Week of " + start.formatted(.dateTime.day().month(.abbreviated).year())
        case .summary(.month): return d.formatted(.dateTime.month(.wide).year())
        }
    }

    /// The time on the hover card's own line: a record's time, or the hour a point covers.
    static func pointTime(_ d: Date, _ r: ChartResolution) -> String? {
        switch r {
        case .raw: return d.formatted(date: .omitted, time: .shortened)
        case .summary(.hour):
            let start = Merger.calendar.dateInterval(of: .hour, for: d)?.start ?? d
            return start.formatted(date: .omitted, time: .shortened) + " – " + start.addingTimeInterval(3600).formatted(date: .omitted, time: .shortened)
        default: return nil
        }
    }

    /// What each point on the line is, such as "Each point: a week's daily average".
    static func resolutionLabel(_ r: ChartResolution, _ m: MeasureListItem) -> String {
        switch r {
        case .raw: return "Each point: one record"
        case .summary(.hour): return m.adds ? "Each point: an hour's total" : "Each point: an hour's average"
        case .summary(.day): return m.adds ? "Each point: a day's total" : "Each point: a day's average"
        case .summary(let s): return m.adds ? "Each point: a \(s.rawValue)'s daily average" : "Each point: a \(s.rawValue)'s average"
        }
    }
}

import AppKit
import SwiftUI
import SeshatCore

/// For testing: `Seshat --step6-shots <folder>` pictures the check screen on heart rate, the
/// steps chart with each watch drawn on its own line, and the hover card on an hour's point.
@MainActor
enum StepSixShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--step6-shots"), i + 1 < args.count, let db = model.database else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task {
            NSApp.activate()
            NSApp.windows.first?.setContentSize(NSSize(width: 1440, height: 1000))
            @MainActor func shot(_ name: String) async {
                try? await Task.sleep(for: .seconds(1.5))
                DebugSnapshots.capture(to: folder.appendingPathComponent(name + ".png"))
            }
            @MainActor func open(_ identifier: String) async -> ChartModel? {
                guard let m = model.measures.first(where: { $0.identifier == identifier }) else { return nil }
                model.sidebar = .explorer
                model.explorerPath = []
                try? await Task.sleep(for: .seconds(0.3))
                model.open(m)
                try? await Task.sleep(for: .seconds(0.8))
                model.currentChart?.reduceMotion = true
                return model.currentChart
            }
            var lines: [String] = []
            // The window capture leaves charts out, so a chart screen is drawn on its own.
            @MainActor func render(_ name: String, _ chart: ChartModel) async {
                try? await Task.sleep(for: .seconds(1.5))
                // The screen scrolls, and a scroll view draws nothing here, so its parts are drawn instead.
                let r = ImageRenderer(content: VStack(spacing: Theme.tileGap) {
                    MeasureChartView(chart: chart, style: model.chartStyle).tile().frame(height: 460)
                    SourcesTile(chart: chart, openPriorities: {})
                }
                .environment(model).padding(22).frame(width: 1100).background(Theme.background))
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
                }
            }

            model.sidebar = .settings
            model.settingsItem = .check
            model.checkMetric = MergedMeasure.heartRate.rawValue
            await shot("check-heart-rate")
            model.checkMetric = "HKQuantityTypeIdentifierBodyMass"
            await shot("check-weight")

            if let chart = await open(MergedMeasure.steps.rawValue) {
                // Third brief, step 3: the line across the join, merged line and the watch alone.
                chart.show(.month)
                try? await Task.sleep(for: .seconds(1))
                chart.pointer = chart.domain.upperBound.addingTimeInterval(-chart.span * 0.08)
                await render("steps-joined", chart)
                chart.pointer = nil
                chart.show(.quarter)
                let watches = chart.sources.first { chart.devicesOf[$0.sourceID] != nil }
                let devices = watches.flatMap { chart.devicesOf[$0.sourceID] } ?? []
                lines.append("Combined sources for steps: \(chart.devicesOf.count); devices in the first: \(devices.count)")
                chart.chosenSources = Set(devices.map { -$0.id } + (watches.map { [$0.sourceID] } ?? []))
                try? await Task.sleep(for: .seconds(0.5))
                lines.append("Lines drawn: \(chart.sourceLines.map { "\($0.points.count) points" }.joined(separator: ", "))")
                await render("steps-each-watch", chart)
                // The hover card with every line on show: the two sources with the most steps.
                chart.chosenSources = Set(chart.sources.prefix(2).map(\.sourceID))
                try? await Task.sleep(for: .seconds(0.8))
                chart.pointer = chart.domain.lowerBound.addingTimeInterval(chart.span * 0.55)
                if let h = chart.pointer.flatMap({ chart.hover(at: $0) }) {
                    lines.append("Hover on each watch: " + h.rows.map { "\($0.name ?? "-") \(Int($0.point.value)) at \($0.point.date)" }.joined(separator: "; "))
                }
                await render("hover-each-watch", chart)
                chart.pointer = nil
                chart.chosenSources = nil
            }

            if let chart = await open(MergedMeasure.heartRate.rawValue) {
                chart.show(.week)
                chart.zoomLevel = 0.05
                try? await Task.sleep(for: .seconds(1))
                chart.pointer = chart.domain.lowerBound.addingTimeInterval(chart.span * 0.4)
                lines.append("Heart rate resolution at 7 days: \(chart.resolution)")
                await render("hover-card-hour", chart)
                chart.overlay = model.measures.first { $0.identifier == "HKQuantityTypeIdentifierRestingHeartRate" }
                chart.show(.quarter)
                try? await Task.sleep(for: .seconds(1))
                chart.pointer = chart.domain.lowerBound.addingTimeInterval(chart.span * 0.5)
                if let h = chart.pointer.flatMap({ chart.hover(at: $0) }) {
                    lines.append("Hover with overlay: " + h.rows.map { "\($0.name ?? "-") \($0.point.value)" }.joined(separator: "; "))
                }
                await render("hover-overlay", chart)
                chart.overlay = nil
                chart.show(.all)
                try? await Task.sleep(for: .seconds(1))
                chart.pointer = chart.domain.lowerBound.addingTimeInterval(chart.span * 0.8)
                await render("hover-card-all", chart)
            }
            _ = db
            try? lines.joined(separator: "\n").appending("\n").write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

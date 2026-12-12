import SwiftUI
import AppKit
import SeshatCore

/// The step 3 pass check, run by hand or by `Seshat --bench-chart [report path]`.
///
/// Opens the all-time heart rate chart, then zooms and pans it frame by frame, with and without
/// resting heart rate overlaid. Each display frame moves the view; a slow frame shows up as a long
/// gap before the next one. Writes the frame times to the report and quits.
@MainActor
enum ChartBench {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--bench-chart") else { return }
        let out = i + 1 < args.count && !args[i + 1].hasPrefix("-") ? args[i + 1] : NSTemporaryDirectory() + "seshat-bench.txt"
        Task { await run(model, out: out) }
    }

    struct Phase {
        var name: String
        var seconds: Double
        var move: (ChartModel, Double) -> Void
    }

    static func run(_ model: AppModel, out: String) async {
        guard let hr = model.measures.first(where: { $0.identifier == "HKQuantityTypeIdentifierHeartRate" }) else {
            finish("No heart rate data.", out: out); return
        }
        let rhr = model.measures.first { $0.identifier == "HKQuantityTypeIdentifierRestingHeartRate" }
        // Run as a person would: window in front, and no App Nap slowing a window macOS thinks is hidden.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Chart benchmark")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        NSApp.activate()
        NSApp.windows.first?.makeKeyAndOrderFront(nil)
        model.open(hr)
        try? await Task.sleep(for: .seconds(2.5))
        guard let chart = model.currentChart else { finish("The chart didn't open.", out: out); return }

        let visible = NSApp.windows.first.map { $0.occlusionState.contains(.visible) } ?? false
        var lines = ["Seshat chart benchmark, \(Date().formatted())",
                     "Window visible on screen: \(visible ? "yes" : "no")",
                     "Heart rate: \(hr.recordCount.formatted()) records, \(chart.extent.lowerBound.formatted(date: .abbreviated, time: .omitted)) to \(chart.extent.upperBound.formatted(date: .abbreviated, time: .omitted))",
                     "Plot width: \(Int(chart.plotWidth)) pt; screen: \(NSScreen.main?.maximumFramesPerSecond ?? 0) Hz", ""]

        if ProcessInfo.processInfo.environment["SESHAT_BENCH_IDLE"] != nil {
            let ts = await frames(seconds: 40) { _ in }
            lines.append(report("Idle 40 s, nothing moving", ts, budget: 1 / 60, loads: 0))
            lines.append("    stalls: " + stalls.joined(separator: ", "))
            finish(lines.joined(separator: "\n"), out: out); return
        }
        let idle = await frames(seconds: 1) { _ in }
        let budget = median(intervals(idle))
        lines.append("Idle frame interval: \(ms(budget)) ms")
        lines.append("")

        let e = chart.extent
        let full = e.upperBound.timeIntervalSince(e.lowerBound)
        let end = e.upperBound.timeIntervalSince1970
        func set(_ c: ChartModel, centre: Double, span: Double) {
            c.setDomain(Date(timeIntervalSince1970: centre - span / 2), Date(timeIntervalSince1970: centre + span / 2))
        }
        let phases: [Phase] = [
            Phase(name: "Zoom in, all history to one day", seconds: 5) { c, f in
                let s = exp(log(full) + (log(86400) - log(full)) * f)
                set(c, centre: end - s / 2, span: s)
            },
            Phase(name: "Zoom out, one day to all history", seconds: 5) { c, f in
                let s = exp(log(86400) + (log(full) - log(86400)) * f)
                set(c, centre: end - s / 2, span: s)
            },
            Phase(name: "Pan across all history, 1 year in view", seconds: 5) { c, f in
                let s = 365 * 86400.0
                set(c, centre: e.lowerBound.timeIntervalSince1970 + s / 2 + (full - s) * f, span: s)
            },
            Phase(name: "Pan across 2 years, 30 days in view", seconds: 5) { c, f in
                let s = 30 * 86400.0
                set(c, centre: end - 2 * 365 * 86400 + 2 * 365 * 86400 * f, span: s)
            },
        ]

        let order = ProcessInfo.processInfo.environment["SESHAT_BENCH_REVERSE"] != nil ? [rhr, nil] : [nil, rhr]
        for overlay in order {
            chart.overlay = overlay
            lines.append(overlay == nil ? "Heart rate alone" : "With \(overlay!.name) overlaid")
            for p in phases {
                chart.loads = 0
                let ts = await frames(seconds: p.seconds) { f in p.move(chart, f) }
                lines.append(report(p.name, ts, budget: budget, loads: chart.loads))
                if !stalls.isEmpty { lines.append("    stalls: " + stalls.joined(separator: ", ") + "; now \(chart.resolution), \(chart.events.count) events loaded") }
                stalls = []
            }
            lines.append("")
        }
        lines.append("Slowest data read: \(String(format: "%.1f", chart.slowestLoad.ms)) ms (\(chart.slowestLoad.what))")
        finish(lines.joined(separator: "\n"), out: out)
    }

    /// Calls `step` once a frame with progress 0...1, and returns each frame's timestamp.
    static func frames(seconds: Double, step: @escaping (Double) -> Void) async -> [CFTimeInterval] {
        await withCheckedContinuation { cont in
            var stamps: [CFTimeInterval] = []
            var driver: FrameDriver?
            driver = FrameDriver { t in
                if stamps.isEmpty { stamps.append(t) }
                let f = min(1, (t - stamps[0]) / seconds)
                step(f)
                if stamps.count > 1 || t != stamps[0] {
                    if let last = stamps.last, t - last > 0.1 { stalls.append(String(format: "%.0f ms at %.0f%%", (t - last) * 1000, f * 100)) }
                    stamps.append(t)
                }
                if f >= 1 {
                    driver?.stop(); driver = nil
                    cont.resume(returning: stamps)
                }
            }
            driver?.start()
        }
    }

    static var stalls: [String] = []
    static func intervals(_ ts: [CFTimeInterval]) -> [Double] { zip(ts.dropFirst(), ts).map { $0 - $1 } }
    static func median(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.sorted()[xs.count / 2] }
    static func ms(_ x: Double) -> String { String(format: "%.1f", x * 1000) }

    static func report(_ name: String, _ ts: [CFTimeInterval], budget: Double, loads: Int) -> String {
        let iv = intervals(ts).sorted()
        guard !iv.isEmpty else { return "  \(name): no frames" }
        let total = (ts.last ?? 0) - (ts.first ?? 0)
        let fps = Double(iv.count) / max(total, 0.001)
        let slow = iv.filter { $0 > budget * 1.5 }.count
        func pct(_ p: Double) -> Double { iv[min(iv.count - 1, Int(Double(iv.count) * p))] }
        return "  \(name): \(String(format: "%.0f", fps)) fps, median \(ms(pct(0.5))) ms, 95th \(ms(pct(0.95))) ms, worst \(ms(iv.last!)) ms, "
            + "\(slow) of \(iv.count) frames late (\(String(format: "%.1f", Double(slow) / Double(iv.count) * 100))%), \(loads) data reads"
    }

    static func finish(_ text: String, out: String) {
        print(text)
        try? text.write(toFile: out, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }
}

/// `Seshat --shots <folder>`: opens the heart rate screen and writes pictures of it, for checking
/// the layout and the chart-styling test without screen-recording permission.
@MainActor
enum ChartShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--shots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { await run(model, folder) }
    }

    static func run(_ model: AppModel, _ folder: URL) async {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Pictures")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        NSApp.activate()
        let window = NSApp.windows.first
        window?.setContentSize(NSSize(width: 1440, height: 1000))
        func shot(_ name: String) async {
            try? await Task.sleep(for: .seconds(1.2))
            DebugSnapshots.capture(to: folder.appendingPathComponent(name + ".png"))
        }
        model.sidebar = .explorer
        await shot("01-explorer")
        guard let hr = model.measures.first(where: { $0.identifier == "HKQuantityTypeIdentifierHeartRate" }) else { NSApp.terminate(nil); return }
        model.open(hr)
        await shot("02-heart-rate-90d")
        guard let chart = model.currentChart else { NSApp.terminate(nil); return }
        chart.reduceMotion = true
        chart.show(.all)
        await shot("03-heart-rate-all")
        chart.overlay = model.measures.first { $0.identifier == "HKQuantityTypeIdentifierRestingHeartRate" }
        await shot("04-overlay-all")
        chart.overlay = nil
        chart.pointer = chart.extent.upperBound.addingTimeInterval(-200 * 86400)
        model.chartStyle = .rich
        await shot("05-rich-all")
        chart.show(.quarter)
        await shot("06-rich-90d")
        model.chartStyle = .standard
        chart.pointer = nil
        chart.chosenSources = Set(chart.sources.prefix(3).map(\.sourceID))
        chart.show(.year)
        await shot("07-sources-1y")
        chart.chosenSources = nil
        NSApp.appearance = NSAppearance(named: .darkAqua)
        chart.show(.quarter)
        await shot("08-dark-90d")
        model.chartStyle = .rich
        chart.show(.all)
        await shot("09-dark-rich-all")
        model.chartStyle = .standard
        if let steps = model.measures.first(where: { $0.identifier == "HKQuantityTypeIdentifierStepCount" }) {
            NSApp.appearance = nil
            model.open(steps)
            await shot("10-steps-90d")
        }
        NSApp.terminate(nil)
    }
}

/// `Seshat --dash-shots <folder>`: pictures of the dashboard's boards, editing, and dark mode.
@MainActor
enum DashboardShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--dash-shots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task { await run(model, folder) }
    }

    static func run(_ model: AppModel, _ folder: URL) async {
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Pictures")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        NSApp.activate()
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.title == "Seshat" }?
            .setContentSize(NSSize(width: 1440, height: 1000))
        DashboardScreen.withoutScrolling = true
        model.sidebar = .explorer
        try? await Task.sleep(for: .seconds(0.5))
        func shot(_ name: String) async {
            try? await Task.sleep(for: .seconds(1.5))
            DebugSnapshots.capture(to: folder.appendingPathComponent(name + ".png"))
        }
        model.sidebar = .dashboard
        guard let dash = model.dashboard else { NSApp.terminate(nil); return }
        let original = dash.currentID
        for b in dash.boards {
            dash.currentID = b.id
            await shot("board-\(b.position)-\(b.name)")
        }
        dash.currentID = original
        dash.editing = true
        await shot("editing")
        dash.editing = false
        NSApp.appearance = NSAppearance(named: .darkAqua)
        await shot("dark")
        NSApp.terminate(nil)
    }
}

/// `--feed-shots <folder>`: a picture of the Feeds screen, then quits.
@MainActor enum FeedShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--feed-shots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task {
            NSApp.activate()
            NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.title == "Seshat" }?
                .setContentSize(NSSize(width: 1440, height: 1000))
            FeedScreen.withoutScrolling = true
            model.sidebar = .connections
            model.connection = .feed
            // Let the folders be looked at and their files handled first.
            try? await Task.sleep(for: .seconds(3))
            while model.feed?.busy == true { try? await Task.sleep(for: .seconds(1)) }
            try? await Task.sleep(for: .seconds(1))
            // Drawn off screen, so the pictures come out whether or not the screen is awake.
            @MainActor func render(_ view: some View, _ name: String) {
                let r = ImageRenderer(content: view.frame(width: 1100).background(Theme.background))
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
                }
            }
            if let feed = model.feed {
                render(FeedScreen(feed: feed), "feed")
                let was = feed.paused
                feed.setPaused(true)
                render(FeedScreen(feed: feed), "feed-paused")
                feed.setPaused(was)
                render(FeedSetupGuide(feed: feed), "setup-guide")
                DashboardScreen.withoutScrolling = true
                model.sidebar = .dashboard
                try? await Task.sleep(for: .seconds(4))
                if let dash = model.dashboard { render(DashboardScreen(dash: dash).environment(model).frame(height: 900), "dashboard") }
            }
            NSApp.terminate(nil)
        }
    }
}

/// `--form-shots <folder>`: one measure of each chart form, the Explorer and the Overview board.
@MainActor enum FormShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--form-shots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task {
            NSApp.activate()
            NSApp.windows.first?.setContentSize(NSSize(width: 1440, height: 1000))
            @MainActor func shot(_ name: String) async {
                try? await Task.sleep(for: .seconds(1.5))
                DebugSnapshots.capture(to: folder.appendingPathComponent(name + ".png"))
            }
            await shot("explorer")
            for id in ["StepCount", "SleepAnalysis", "BodyMass", "HeartRate"] {
                guard let m = model.measures.first(where: { $0.identifier.hasSuffix(id) }) else { continue }
                model.explorerPath = []
                try? await Task.sleep(for: .seconds(0.3))
                model.open(m)
                try? await Task.sleep(for: .seconds(0.5))
                model.currentChart?.reduceMotion = true
                model.currentChart?.show(.quarter)
                await shot("measure-\(id)")
                if id == "HeartRate", let c = model.currentChart {
                    c.zoomLevel = 0.45
                    c.pan(by: -0.6)
                    await shot("hr-zoom")
                    c.show(.week)
                    c.grouping = .hour
                    await shot("hr-7d")
                    c.overlay = model.measures.first { $0.identifier.hasSuffix("RestingHeartRate") }
                    await shot("hr-7d-overlay")
                    c.overlay = nil
                }
                if id == "StepCount", let c = model.currentChart {
                    c.grouping = .month
                    await shot("steps-90d-month")
                    c.show(.year)
                    c.grouping = .week
                    await shot("steps-1y-week")
                    c.show(.week)
                    await shot("steps-7d-after-week")
                }
            }
            DashboardScreen.withoutScrolling = true
            model.sidebar = .dashboard
            await shot("dashboard")
            NSApp.terminate(nil)
        }
    }
}

/// `--explorer-shots <folder>`: the top of the Explorer with its group tabs, drawn off screen, then quits.
@MainActor enum ExplorerShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--explorer-shots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task {
            try? await Task.sleep(for: .seconds(3))
            ExplorerList.withoutScrolling = true
            for (name, width) in [("explorer-tabs", 1460.0)] {
                let r = ImageRenderer(content: ExplorerList().environment(model).frame(width: width, height: 120, alignment: .top).background(Theme.background))
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
                }
            }
            // The sources tile of resting heart rate, with WHOOP kept apart, and of WHOOP's own steps,
            // once a re-merge after the upgrade has given those their figures.
            for _ in 0..<240 where model.remerging { try? await Task.sleep(for: .seconds(0.5)) }
            model.loadMeasures()
            for (name, identifier) in [("sources-resting-hr", "HKQuantityTypeIdentifierRestingHeartRate"),
                                       ("sources-steps-whoop", "HKQuantityTypeIdentifierStepCount@"),
                                       ("sources-steps", "HKQuantityTypeIdentifierStepCount")] {
                guard let db = model.database,
                      let m = model.measures.first(where: { identifier.hasSuffix("@") ? $0.identifier.hasPrefix(identifier) : $0.identifier == identifier }) else { continue }
                guard let chart = ChartModel(measure: m, database: db) else { continue }
                let r = ImageRenderer(content: SourcesTile(chart: chart, openPriorities: {}).environment(model)
                    .frame(width: 760).padding(16).background(Theme.background))
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
                }
            }
            NSApp.terminate(nil)
        }
    }
}

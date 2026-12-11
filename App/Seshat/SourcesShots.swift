import AppKit
import SeshatCore

/// For testing: `Seshat --sources-shots <folder>` takes pictures of the Sources and Priorities
/// tabs, then makes one change through each tab's own calls (leaves the current watch out on
/// Sources, then the whole watch source on Priorities), waits for the background re-merge, and
/// pictures the steps chart before and after each. The figures go in results.txt. Every change is
/// put back before it quits.
@MainActor
enum SourcesShots {
    static func startIfAsked(_ model: AppModel) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--sources-shots"), i + 1 < args.count, let db = model.database else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task {
            NSApp.activate()
            NSApp.windows.first?.setContentSize(NSSize(width: 1440, height: 1000))
            var lines: [String] = []
            @MainActor func shot(_ name: String) async {
                try? await Task.sleep(for: .seconds(1.5))
                DebugSnapshots.capture(to: folder.appendingPathComponent(name + ".png"))
            }
            @MainActor func settled() async {
                try? await Task.sleep(for: .seconds(0.5))
                while model.remerging { try? await Task.sleep(for: .seconds(0.2)) }
            }
            @MainActor func steps(_ name: String) async -> Double? {
                guard let m = model.measures.first(where: { $0.identifier == "HKQuantityTypeIdentifierStepCount" }) else { return nil }
                model.sidebar = .explorer
                model.explorerPath = []
                try? await Task.sleep(for: .seconds(0.3))
                model.open(m)
                try? await Task.sleep(for: .seconds(0.5))
                model.currentChart?.reduceMotion = true
                model.currentChart?.show(.quarter)
                await shot(name)
                return model.currentChart?.stats?.average
            }
            func f(_ v: Double?) -> String { v.map { Int($0.rounded()).formatted() } ?? "-" }

            model.sidebar = .settings
            model.settingsItem = .sources
            await shot("settings-sources")
            model.settingsItem = .priorities
            await shot("settings-priorities")

            let before = await steps("steps-before")
            lines.append("Steps, 90-day daily average, before: \(f(before))")

            // Sources tab: leave the current watch out.
            let watch = (try? Devices.all(in: db))?.first { $0.kind == .watch && $0.position == 0 }
            if let watch {
                var t = Date()
                let touched = (try? SourceEditing.setUsed(device: watch.id, false, in: db)) ?? []
                model.remerge(measures: touched)
                await settled()
                let s = Date().timeIntervalSince(t)
                let off = await steps("steps-after-sources-change")
                lines.append("Sources tab, first watch left out: \(f(off)) (re-merged \(touched.count) metrics in \(String(format: "%.1f", s)) s)")
                t = Date()
                model.remerge(measures: (try? SourceEditing.setUsed(device: watch.id, true, in: db)) ?? [])
                await settled()
                let back = await steps("steps-sources-put-back")
                lines.append("  put back: \(f(back)) (\(String(format: "%.1f", Date().timeIntervalSince(t))) s)")
            }

            // Priorities tab: leave the whole watch source out.
            if var rows = try? SourceOrder.order(in: db), let w = rows.firstIndex(where: { $0.kind == "watch" }) {
                rows[w].used = false
                var t = Date()
                try? SourceOrder.setOrder(rows, remerge: false, in: db)
                model.remerge()
                await settled()
                let s = Date().timeIntervalSince(t)
                let off = await steps("steps-after-priorities-change")
                lines.append("Priorities tab, watch source left out: \(f(off)) (re-merged every metric in \(String(format: "%.1f", s)) s)")
                rows[w].used = true
                t = Date()
                try? SourceOrder.setOrder(rows, remerge: false, in: db)
                model.remerge()
                await settled()
                let back = await steps("steps-priorities-put-back")
                lines.append("  put back: \(f(back)) (\(String(format: "%.1f", Date().timeIntervalSince(t))) s)")
            }
            try? (lines.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }
}

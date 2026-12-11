import AppKit
import SeshatCore

/// For testing: `Seshat --bench-remerge <file>` starts a background re-merge of every metric soon
/// after launch. Meanwhile the main thread keeps a heartbeat and switches the dashboard board's
/// range every second, as someone using the app might. When the re-merge is done it writes how
/// long it took, when the dashboard's metrics were done, and the longest the main thread was held
/// up, then quits.
@MainActor
enum RemergeBench {
    static let output: URL? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--bench-remerge"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1])
    }()
    private static var started = Date()
    private static var last = Date()
    private static var worstGap = 0.0
    private static var gaps = 0
    private static var switches = 0
    private static var dashboardMetrics = 0
    private static var dashboardDone: Double?
    private static var timer: Timer?
    private static weak var model: AppModel?

    static func startIfAsked(_ model: AppModel) {
        guard output != nil, let db = model.database else { return }
        self.model = model
        dashboardMetrics = (try? db.pool.read { try Int.fetchOne($0, sql: "SELECT count(DISTINCT measure_id) FROM tiles WHERE measure_id != 0") ?? 0 }) ?? 0
        // Let the dashboard show first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            started = Date(); last = Date()
            model.remerge()
            var tick = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
                MainActor.assumeIsolated { beat(&tick) }
            }
        }
    }

    private static func beat(_ tick: inout Int) {
        let now = Date()
        let gap = now.timeIntervalSince(last)
        worstGap = max(worstGap, gap)
        if gap > 0.1 { gaps += 1 }
        last = now
        tick += 1
        if dashboardDone == nil, let p = model?.remergeProgress, p.done >= dashboardMetrics, p.done > 0 {
            dashboardDone = now.timeIntervalSince(started)
        }
        if tick % 50 == 0, let dash = model?.dashboard {
            dash.range = dash.range == .month ? .week : .month
            switches += 1
        }
    }

    static func finished(seconds: Double) {
        guard let output, timer != nil else { return }
        timer?.invalidate()
        timer = nil
        let text = """
            Re-merge of every metric: \(String(format: "%.1f", seconds)) s
            Dashboard's \(dashboardMetrics) metrics done after \(dashboardDone.map { String(format: "%.1f", $0) } ?? "?") s
            Range switched \(switches) times meanwhile
            Longest the main thread was held up: \(Int(worstGap * 1000)) ms; held up over 100 ms \(gaps) times

            """
        try? text.write(to: output, atomically: true, encoding: .utf8)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }
}

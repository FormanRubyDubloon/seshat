import AppKit

/// For checking screens without screen-recording permission:
/// `Seshat --snapshots <folder> [every-seconds] [count]` writes the main window's content to
/// numbered PNGs from inside the app.
enum DebugSnapshots {
    static func startIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--snapshots"), i + 1 < args.count else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        let every = (i + 2 < args.count ? Double(args[i + 2]) : nil) ?? 3
        let count = (i + 3 < args.count ? Int(args[i + 3]) : nil) ?? 5
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var n = 0
        Timer.scheduledTimer(withTimeInterval: every, repeats: true) { timer in
            n += 1
            capture(to: folder.appendingPathComponent(String(format: "shot-%02d.png", n)))
            if n >= count { timer.invalidate() }
        }
    }

    static func capture(to url: URL) {
        // The main window: the largest visible one (menus and tooltips are windows too).
        guard let window = NSApp.windows.filter({ $0.isVisible && $0.contentView != nil })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

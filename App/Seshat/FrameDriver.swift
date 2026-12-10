import AppKit
import QuartzCore

/// Calls back once per display frame. Used for range animations and for timing the chart.
@MainActor
final class FrameDriver: NSObject {
    private var link: CADisplayLink?
    private let onFrame: (CFTimeInterval) -> Void

    init(onFrame: @escaping (CFTimeInterval) -> Void) {
        self.onFrame = onFrame
    }

    func start() {
        guard link == nil, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let l = screen.displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ l: CADisplayLink) { onFrame(l.timestamp) }
}

/// Runs a value from 0 to 1 over a duration, eased, one step per frame.
@MainActor
final class FrameAnimation {
    private var driver: FrameDriver?
    private var started: CFTimeInterval?

    func run(duration: Double, step: @escaping (Double) -> Void, done: (() -> Void)? = nil) {
        driver?.stop()
        started = nil
        let d = FrameDriver { [weak self] t in
            guard let self else { return }
            if self.started == nil { self.started = t }
            let f = min(1, (t - self.started!) / duration)
            let eased = f < 0.5 ? 2 * f * f : 1 - pow(-2 * f + 2, 2) / 2
            step(eased)
            if f >= 1 { self.driver?.stop(); self.driver = nil; done?() }
        }
        driver = d
        d.start()
    }

    func cancel() { driver?.stop(); driver = nil }
}

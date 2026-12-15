#if DEBUG
import AppKit
import QuartzCore

/// UI lifecycle timestamps and the next window display tick are separate measurements.
/// A display tick estimates presentation; it does not prove a particular pixel reached the panel.
@MainActor enum LoadMetrics {
    private static var started: CFTimeInterval?
    private static var seen = Set<String>()
    private static var links: [String: DisplayTick] = [:]
    private(set) static var framePresented = false

    private static weak var target:NSWindow?
    static func begin(_ window:NSWindow) {
        target=window
        for tick in links.values { tick.link?.invalidate() }
        links = [:]; seen = []; framePresented = false
        started = CACurrentMediaTime()
    }
    static func bench() { mark("bench") }
    static func frame() { mark("frame") }

    private static func elapsed(_ start: CFTimeInterval) -> String {
        String(format: "%.2f", (CACurrentMediaTime() - start) * 1000)
    }
    private static func mark(_ name: String) {
        guard let started, seen.insert(name).inserted else { return }
        print("open_to_\(name)_appear_ms=\(elapsed(started))")
        fflush(stdout)
        // Allow SwiftUI to commit the view's transaction before observing the next refresh.
        DispatchQueue.main.async {
            guard let window = target ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
            let tick = DisplayTick {
                print("open_to_\(name)_display_tick_ms=\(elapsed(started))")
                links.removeValue(forKey: name)
                if name == "frame" { framePresented = true }
                fflush(stdout)
            }
            links[name] = tick
            tick.start(window)
        }
    }

    @MainActor private final class DisplayTick: NSObject {
        var link: CADisplayLink?
        let finish: () -> Void
        init(finish: @escaping () -> Void) { self.finish = finish }
        func start(_ window: NSWindow) {
            let display = window.displayLink(target: self, selector: #selector(tick(_:)))
            link = display
            display.add(to: .main, forMode: .common)
        }
        @objc private func tick(_ sender: CADisplayLink) {
            sender.invalidate(); link = nil; finish()
        }
    }
}
#endif

import SwiftUI
import AppKit

/// The preview and exporter use the same immutable scene. Only this layer
/// subscribes to time. Drag handles, guides and the inspector stay independent.
struct StudioPreview: View {
    let items: [StudioItem]
    let clock: RouteClock
    @State private var status = PreviewStatus()

    var body: some View {
        let scene = StudioScene(items: items, drive: clock.drive, duration: clock.duration)
        PreviewHost(clock: clock, scene: scene, playing: clock.playing, status: status)
            .overlay {
                if let error = status.error {
                    Text(error).foregroundStyle(.white).font(.title).padding(12).background(.black)
                } else if !status.ready {
                    ProgressView().colorScheme(.dark)
                }
            }
            .accessibilityLabel("출력 장면 미리보기")
    }
}

@MainActor @Observable private final class PreviewStatus {
    var ready = false
    var error: String?
}

private struct PreviewHost: NSViewRepresentable {
    let clock: RouteClock
    let scene: StudioScene
    let playing: Bool
    let status: PreviewStatus

    func makeNSView(context: Context) -> SceneSurface { SceneSurface(clock: clock, status: status) }
    func updateNSView(_ view: SceneSurface, context: Context) { view.bind(scene, playing: playing) }
    static func dismantleNSView(_ view: SceneSurface, coordinator: ()) { view.stop() }
}

/// One render in flight and one replaceable request. Repeated ticks cannot
/// queue an entire movie or cancel every render before it becomes visible.
@MainActor private final class SceneSurface: NSView {
    private struct Request {
        let scene: StudioScene
        let time: Double
        let epoch:UInt64
    }
    private weak var clock: RouteClock?
    private let subscription = UUID()
    private let status: PreviewStatus
    private var scene: StudioScene?
    private var playing = false
    private var pending: Request?
    private var work: Task<CGImage,Error>?
    private var previous = -Double.infinity
    private let image = CALayer()

    init(clock: RouteClock, status: PreviewStatus) {
        self.clock = clock
        self.status = status
        super.init(frame: .zero)
        wantsLayer = true
        image.contentsGravity = .resize
        image.backgroundColor = CGColor(gray: 0, alpha: 1)
        layer?.addSublayer(image)
        clock.subscribe(subscription) { [weak self] t in self?.request(t) }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        image.frame = bounds
        CATransaction.commit()
    }

    func bind(_ next: StudioScene, playing: Bool) {
        guard let clock, scene != next || self.playing != playing else { return }
        self.playing = playing
        scene = next
        request(clock.time, force: true)
    }

    func stop() {
        clock?.unsubscribe(subscription)
        clock = nil
        scene = nil
        pending = nil
        work?.cancel()
        work = nil
        image.contents = nil
    }

    private func request(_ time: Double, force: Bool = false) {
        guard let scene else { return }
        // Preview only. Export evaluates every requested output sample.
        // The shared display link already paces requests. Comparing route
        // seconds with a wall-time interval stutters at slow playback speeds.
        if !force, time == previous { return }
        previous = time
        pending = Request(scene: scene, time: time, epoch:clock?.discontinuity ?? 0)
        if work == nil { renderLatest() }
    }

    private func renderLatest() {
        guard let request = pending else { return }
        pending = nil
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try autoreleasepool { try request.scene.image(at: request.time) }
        }
        work = task
        Task { [weak self] in
            let result = await task.result
            guard let self, let clock = self.clock, !task.isCancelled else { return }
            self.work = nil
            // Never present an obsolete seek or a frame from another route.
            let advancing = clock.playing && clock.time >= request.time && clock.time-request.time < 0.25
            if request.epoch == clock.discontinuity && request.scene.drive?.plan === self.scene?.drive?.plan &&
               (request.time == clock.time || advancing) {
                switch result {
                case .success(let value):
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self.image.contents = value
                    CATransaction.commit()
                    if !self.status.ready { self.status.ready = true }
                    if self.status.error != nil { self.status.error = nil }
                    #if DEBUG
                    LoadMetrics.sceneDelivered(at: request.time)
                    #endif
                case .failure(let error):
                    self.image.contents = nil
                    self.status.error = "장면 렌더링 실패 · " + error.localizedDescription
                }
            }
            self.renderLatest()
        }
    }
}

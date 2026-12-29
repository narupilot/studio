#if DEBUG
import AppKit
import AVFoundation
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
    static var elapsedSinceOpen:String { started.map(elapsed) ?? "—" }
    static func signpost(_ name:String) {
        guard let start=started,seen.insert(name).inserted else{return}
        print("stage_\(name)_ms=\(elapsed(start))")
    }
    static func bench() { mark("bench") }
    static func frame() { mark("frame") }
    private(set) static var last:[String:FrameStamp] = [:]
    private(set) static var receipts:[String:[(wall:Double, t:Double, skew:Double, sample:FrameStamp)]] = [:]
    private static var renderers=NSMapTable<NSString,AVSampleBufferVideoRenderer>.strongToWeakObjects()
    static func register(_ renderer:AVSampleBufferVideoRenderer,key:String) {
        renderers.setObject(renderer,forKey:key as NSString)
    }
    // Debug-only end-to-end check. Compare the visible NV12 planes of the
    // paused renderer against a fresh decode of the selected source ordinal.
    // Padding bytes can differ even for two identical visible images.
    nonisolated private static func pixels(_ pixel: CVPixelBuffer) -> Data? {
        guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(pixel) == 2,
              CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        var result = Data()
        for plane in 0..<2 {
            guard let address = CVPixelBufferGetBaseAddressOfPlane(pixel, plane) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixel, plane) * (plane + 1)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane)
            guard stride >= width else { return nil }
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixel, plane) {
                result.append(address.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self), count: width)
            }
        }
        return result
    }
    private static var queued = [String:(FrameStamp,CVPixelBuffer)]()
    static let checkOverlay=ProcessInfo.processInfo.environment["NARU_OVERLAY_REVIEW"]=="1"
    private(set) static var submittedInk=[String:(frame:FrameStamp,visible:Bool,note:String?)]()
    private static let checkScrub=ProcessInfo.processInfo.environment["NARU_SCRUB"]=="1"
    static func verifyRequest(_ source:String,stamp:FrameStamp,buffer:CMSampleBuffer,annotated:Bool,note:String?) {
        guard checkScrub || checkOverlay, let pixel=buffer.imageBuffer else {return}
        if checkOverlay {submittedInk[source]=(stamp,annotated,note)}
        queued[source]=(stamp,pixel)
    }
    static func checkPausedFrame(_ drive: DriveData, key: String, time: Double,
                                 overlay:CameraOverlay?=nil,mount:MountAdjustment = .zero) async throws {
        guard let renderer = renderers.object(forKey: key as NSString),
              let stamp = drive.media.nearestStamp(key, at: time) else { throw DriveFailure("표시 프레임 없음") }
        let original = try await Task.detached {
            let isolated = try DriveMedia(files: drive.plan.files.filter { $0.segment == stamp.segment },
                                          frames: [stamp], partialTiming: true)
            guard let buffer = try await isolated.pixelBuffer(key, at: stamp.t),
                  let data = pixels(buffer) else { throw DriveFailure("원본 프레임 대조 실패") }
            if let overlay {
                let ink=try CameraInk.render(overlay,drive:drive,stamp:stamp,width:CVPixelBufferGetWidth(buffer),
                                             height:CVPixelBufferGetHeight(buffer),mount:mount)
                // A scrub can legitimately land in a missing or inactive
                // interval. In that case the raw pixels must be untouched.
                guard let image=ink.image else {return data}
                guard let reference=pixels(try CameraInkBlender().composite(buffer,overlay:image)),reference != data
                else {throw DriveFailure(ink.note ?? "오버레이가 표시되지 않았습니다.")}
                return reference
            }
            return data
        }.value
        guard let submitted=queued[key],submitted.0==stamp,pixels(submitted.1)==original else {
            throw DriveFailure("마지막으로 제출한 프레임과 기준 영상이 다릅니다.")
        }
        // macOS can suspend presentation when the Space isn't visible. Never
        // count an enqueued frame or a previous, covered still as a visible pass.
        let stop = CACurrentMediaTime() + 15
        var visibleSince:Double?
        repeat {
            if target?.occlusionState.contains(.visible) == true {
                if let pixel = renderer.displayedPixelBuffer(), pixels(pixel) == original {
                    print("Renderer pixels PASS", key, stamp.segment, stamp.ordinal)
                    fflush(stdout)
                    return
                }
                if let visibleSince {
                    if CACurrentMediaTime()-visibleSince>1 {
                        throw DriveFailure("마지막으로 탐색한 시각과 화면의 프레임이 다릅니다.")
                    }
                } else { visibleSince=CACurrentMediaTime() }
            } else { visibleSince=nil }
            try await Task.sleep(for: .milliseconds(20))
        } while CACurrentMediaTime() < stop
        throw DriveFailure("검사 창이 가려져 마지막 프레임을 확인할 수 없습니다.")

    }
    static func systemReport(_ key:String) async {
        guard let renderer=renderers.object(forKey:key as NSString) else{return}
        if let m=await renderer.videoPerformanceMetrics {
            print(key,"AVFoundation total",m.totalNumberOfFrames,"dropped",m.numberOfDroppedFrames,
                  "corrupt",m.numberOfCorruptedFrames)
        }
        print(key,"paused pixel",renderer.displayedPixelBuffer() != nil,"status",renderer.status.rawValue)
    }
    private(set) static var submissions:[String:[(t:Double,lead:Double,sample:FrameStamp)]] = [:]
    static func submit(_ source:String,stamp:FrameStamp,now:Double) {
        guard started != nil else{return}
        mark("enqueue")
        if recording {submissions[source,default:[]].append((stamp.t,stamp.t-now,stamp))}
    }
    static var recording=false
    private(set) static var scenes:[(wall:Double,t:Double)] = []
    static func sceneDelivered(at time:Double) {
        if recording {scenes.append((CACurrentMediaTime(),time))}
    }
    static func delivered(_ source:String,stamp:FrameStamp,now:Double) {
        guard started != nil else{return}
        last[source]=stamp
        if recording {receipts[source,default:[]].append((CACurrentMediaTime(),stamp.t,stamp.t-now,stamp))}
    }
    static func ready(_ data:DriveData) {
        if data.readyTimes {mark("timing")}
        if !data.partial {mark("window")}
    }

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

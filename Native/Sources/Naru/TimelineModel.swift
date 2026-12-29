import Foundation
import Observation
import AppKit
import QuartzCore
import CoreMedia

/// Maps seconds to a horizontal plot coordinate. The same transform is used by all plots.
struct TimeAxis {
    let range: ClosedRange<Double>
    let width: Double

    func x(_ time: Double) -> Double {
        guard range.upperBound > range.lowerBound, width > 0 else { return 0 }
        return (time - range.lowerBound) / (range.upperBound - range.lowerBound) * width
    }

    func time(_ x: Double) -> Double {
        guard width > 0 else { return range.lowerBound }
        return range.lowerBound + x / width * (range.upperBound - range.lowerBound)
    }
}

enum RouteTrack: String, CaseIterable, Identifiable {
    case video, speed, position, motion
    var id: Self { self }
    var title: String {
        switch self {
        case .video: return "영상"
        case .speed: return "속도"
        case .position: return "GPS 위치"
        case .motion: return "종가속도"
        }
    }
    var symbol: String {
        switch self {
        case .video: return "video"
        case .speed: return "speedometer"
        case .position: return "location"
        case .motion: return "waveform.path"
        }
    }
}

enum RouteRangeKind: String, CaseIterable {
    case analysis, output, loop
    var title: String {
        switch self {
        case .analysis: return "분석"
        case .output: return "내보내기"
        case .loop: return "반복"
        }
    }
}

struct RouteMarker: Identifiable, Equatable {
    let id: UUID
    var time: Double
    var title: String
    init(id: UUID = UUID(), time: Double, title: String) {
        self.id = id
        self.time = time
        self.title = title
    }
}

@MainActor @Observable final class RouteClock {
    static let fps = 20.0
    static let speedGap = 226.8...244.8
    private(set) var duration = 480.0
    private(set) var durationKnown=true
    @ObservationIgnored var moved:((Double)->Void)?
    @ObservationIgnored var stepBeyondWindow:((Bool)->Void)?
    var panelError:String?
    private(set) var time = 0.0 {
        didSet {
            if followPlayhead { revealPlayhead() }
            moved?(time)
            for handler in consumers.values { handler(time) }
        }
    }
    // High-rate clients subscribe without rebuilding their SwiftUI host on every refresh.
    @ObservationIgnored private var consumers: [UUID:(Double)->Void] = [:]
    func subscribe(_ id: UUID, _ handler: @escaping (Double)->Void) { consumers[id] = handler }
    // A paused camera must also wake on a new data window. Deliver directly,
    // even if SwiftUI is busy laying out the graph or the signal browser.
    @ObservationIgnored private var mediaConsumers = Set<UUID>()
    func subscribeToMedia(_ id: UUID, _ handler: @escaping (Double) -> Void) {
        mediaConsumers.insert(id)
        subscribe(id, handler)
    }
    func unsubscribe(_ id: UUID) {
        consumers.removeValue(forKey:id)
        mediaConsumers.remove(id)
    }
    func refineDuration(_ end:Double){
        guard end.isFinite,end>0 else{return}
        durationKnown=true
        guard end != duration else{return}
        let old=duration
        duration=end
        func trim(_ r:ClosedRange<Double>)->ClosedRange<Double>{
            if r==0...old {return 0...end}
            return min(end,r.lowerBound)...min(end,r.upperBound)
        }
        analysis=trim(analysis);output=trim(output);loop=loop.map(trim)
        viewport=trim(viewport)
        if time>end {seek(end)}
    }
    // Linked graphs and the timeline move together. Advance by overlapping
    // pages so navigation doesn't start a new range query on every display tick.
    var followPlayhead = true {
        didSet { if followPlayhead { revealPlayhead() } }
    }
    nonisolated static func following(_ range: ClosedRange<Double>, time: Double, duration: Double, playing: Bool = true) -> ClosedRange<Double> {
        guard duration.isFinite, duration > 0, time.isFinite else { return range }
        let width = min(duration, range.upperBound - range.lowerBound)
        guard width > 0, width < duration else { return 0...duration }
        // A paused click near the right edge must not move the target under
        // the pointer. Only playing sessions advance before leaving the page.
        guard time < range.lowerBound || time > range.lowerBound + (playing ? 0.86 : 1) * width else { return range }
        let start = min(max(0, time - 0.22 * width), duration - width)
        return start...(start + width)
    }
    private func revealPlayhead() {
        let next = Self.following(storedViewport, time: time, duration: duration, playing: playing)
        if next != storedViewport { storedViewport = next }
    }
    private var storedViewport: ClosedRange<Double> = 0...480
    var viewport: ClosedRange<Double> {
        get { storedViewport }
        set { setViewport(newValue) }
    }
    var analysis: ClosedRange<Double> = 180...275
    private(set) var directory:SignalDirectory = .example
    var drive:DriveData? {
        didSet {
            guard let drive else {directory = .example;return}
            if oldValue?.plan !== drive.plan {directory = .empty}
            for id in mediaConsumers {consumers[id]?(time)}
            if !drive.partial && (directory.fields.count != drive.paths.count || oldValue?.units != drive.units || directory === SignalDirectory.empty) {
                directory=drive.directory
            }
        }
    }
    let mount=RouteMount()
    let overview=RouteOverview()
    let trace=RouteTraceStore()
    var tracksExpanded=false
    var displayData:DriveData? {overview.primary ?? drive}
    var comparisonData:DriveData? {overview.secondary ?? drive?.comparison}
    var videoIssue:String?
    var gpsMissing=false
    var comparison = false
    private(set) var output: ClosedRange<Double> = 200...260
    private(set) var loop: ClosedRange<Double>?
    var playbackRate = 1.0 {
        didSet {
            if playing && oldValue != playbackRate { anchorMedia(at:time) }
        }
    }
    private var rate: Double { playbackRate.isFinite ? min(4,max(0.25,playbackRate)) : 1 }

    /// One host-clock mapping for this route, shared by every display layer.
    /// A delayed view update may miss a UI tick without delaying scheduled video.
    let mediaTimebase: CMTimebase? = {
        var base: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(allocator:kCFAllocatorDefault,sourceClock:CMClockGetHostTimeClock(),
                                             timebaseOut:&base)==noErr else { return nil }
        return base
    }()
    @ObservationIgnored private(set) var discontinuity:UInt64=0
    private func anchorMedia(at seconds:Double) {
        guard let mediaTimebase else {return}
        let host=CMClockGetTime(CMClockGetHostTimeClock())
        CMTimebaseSetRateAndAnchorTime(mediaTimebase,rate:playing ? rate : 0,
                                      anchorTime:CMTime(seconds:seconds,preferredTimescale:1_000_000_000),
                                      immediateSourceTime:host)
    }
    private func jump(_ seconds:Double) {
        discontinuity &+= 1
        anchorMedia(at:seconds)
        time=seconds
    }
    private(set) var playing = false
    let cursor=SignalCursor()
    @ObservationIgnored var cursorPaths=Set<String>()
    var hover: Double? {
        didSet {cursor.inspect(hover,source:drive,paths:cursorPaths)}
    }
    private(set) var markers: [RouteMarker] = []
    private(set) var tracks = RouteTrack.allCases
    var hiddenTracks: Set<RouteTrack> = []
    var collapsedTracks: Set<RouteTrack> = []
    @ObservationIgnored private var markerSequence = 0
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var pulse: PlaybackPulse?

    func bind(_ window:NSWindow) {
        guard self.window !== window else {return}
        self.window=window
        if playing {startPulse()}
    }
    private func startPulse() {
        pulse?.stop()
        guard let window else {return}
        pulse=PlaybackPulse(window:window,clock:self)
    }

    init() {}

    func reset(_ duration: Double) {
        pause()
        overview.reset()
        trace.reset()
        cursorPaths=[];cursor.reset()
        durationKnown=drive == nil
        self.duration = duration.isFinite ? max(0, duration) : 0
        jump(0)
        viewport = 0...self.duration
        followPlayhead = true
        analysis = min(180, self.duration)...min(275, self.duration)
        output = min(200, self.duration)...min(260, self.duration)
        loop = nil
        hover = nil
        markers = []
        markerSequence = 0
        playbackRate = 1
        comparison = false
        tracks = RouteTrack.allCases
        hiddenTracks = []
        collapsedTracks = []
    }

    private func bounded(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(duration, max(0, value))
    }

    func seek(_ seconds: Double) {
        jump(bounded(seconds))
    }

    func toggle() {
        if playing { pause(); return }
        guard duration > 0 else { return }
        if let loop, loop.upperBound > loop.lowerBound, !loop.contains(time) {
            jump(loop.lowerBound)
        } else if time >= duration {
            jump(0)
        }
        playing = true
        anchorMedia(at:time)
        for handler in consumers.values {handler(time)}
        startPulse()
    }

    func pause() {
        guard playing else {return}
        playing = false
        pulse?.stop()
        pulse = nil
        anchorMedia(at:time)
        discontinuity &+= 1
        for handler in consumers.values {handler(time)}
    }

    /// The playhead follows elapsed display time, independent of decoder throughput.
    func advanceFrame(elapsed:Double = 0.05) {
        guard playing else { return }
        advance(to: time + rate * elapsed)
    }

    fileprivate func refreshDisplay(elapsed:Double) {
        guard playing else {return}
        if let mediaTimebase {
            let value = CMTimebaseGetTime(mediaTimebase).seconds
            if value.isFinite {advance(to:max(time,value)); return}
        }
        advanceFrame(elapsed:elapsed)
    }

    private func advance(to next:Double) {
        if let loop, loop.upperBound > loop.lowerBound, next >= loop.upperBound {
            jump(loop.lowerBound)
        } else if next >= duration {
            time = duration
            pause()
        } else {
            time = next
        }
    }

    func step(_ frames: Int) {
        pause()
        if let drive {
            let times=drive.media.times
            guard !times.isEmpty else{return}
            var lo=0,hi=times.count
            while lo<hi {
                let mid=(lo+hi)/2
                if times[mid] < time-0.000001 || (frames>0 && times[mid]<=time+0.000001){lo=mid+1}else{hi=mid}
            }
            let index=lo+frames-(frames>0 ? 1 : 0)
            if !times.indices.contains(index),abs(frames)==1,let stepBeyondWindow {
                stepBeyondWindow(frames>0)
            } else {seek(times[max(0,min(times.count-1,index))])}
        } else {seek(time + Double(frames) / Self.fps)}
    }

    func mark() {
        addMarker(at: time)
    }

    func addMarker(at seconds: Double) {
        markerSequence += 1
        markers.append(RouteMarker(time: bounded(seconds), title: "마커 \(markerSequence)"))
        markers.sort { $0.time < $1.time }
    }

    func moveMarker(_ id: UUID, to seconds: Double) {
        guard let i = markers.firstIndex(where: { $0.id == id }) else { return }
        markers[i].time = bounded(seconds)
        markers.sort { $0.time < $1.time }
    }

    func renameMarker(_ id: UUID, to title: String) {
        guard let i = markers.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { markers[i].title = trimmed }
    }

    func deleteMarker(_ id: UUID) {
        markers.removeAll { $0.id == id }
    }

    func range(_ kind: RouteRangeKind) -> ClosedRange<Double>? {
        switch kind {
        case .analysis: return analysis
        case .output: return output
        case .loop: return loop
        }
    }

    func setRange(_ kind: RouteRangeKind, _ range: ClosedRange<Double>?) {
        let value = range.map { bounded($0.lowerBound)...bounded($0.upperBound) }
        switch kind {
        case .analysis: if let value { analysis = value }
        case .output: if let value { output = value }
        case .loop: loop = value
        }
    }

    func copyRange(from source: RouteRangeKind, to target: RouteRangeKind) {
        if let value = range(source) { setRange(target, value) }
    }

    func reorder(_ track: RouteTrack, to index: Int) {
        guard let old = tracks.firstIndex(of: track), tracks.indices.contains(index) else { return }
        tracks.remove(at: old)
        tracks.insert(track, at: index)
    }

    func setViewport(_ range: ClosedRange<Double>) {
        let length = min(duration, max(min(1, duration), range.upperBound - range.lowerBound))
        let start = min(max(0, range.lowerBound), max(0, duration - length))
        storedViewport = start...(start + length)
    }

    func zoom(_ factor: Double, anchor: Double? = nil) {
        guard factor.isFinite, factor > 0, duration > 0 else { return }
        let oldLength = viewport.upperBound - viewport.lowerBound
        guard oldLength > 0 else { return }
        let pivot = min(viewport.upperBound, max(viewport.lowerBound, anchor ?? time))
        let fraction = (pivot - viewport.lowerBound) / oldLength
        let length = min(duration, max(min(1, duration), oldLength / factor))
        let start = pivot - fraction * length
        setViewport(start...(start + length))
    }

    func pan(_ seconds: Double) {
        guard seconds.isFinite, seconds != 0, viewport != 0...duration else { return }
        followPlayhead = false
        setViewport((viewport.lowerBound + seconds)...(viewport.upperBound + seconds))
    }

    func fit() { viewport = 0...duration; followPlayhead = true }

    func fitSelection(_ kind: RouteRangeKind = .analysis) {
        guard let selection = range(kind) else { return }
        let padding = max(0.5, (selection.upperBound - selection.lowerBound) * 0.08)
        setViewport((selection.lowerBound - padding)...(selection.upperBound + padding))
    }

    static func timestamp(_ seconds: Double, precise: Bool = false) -> String {
        let safe = seconds.isFinite ? max(0, seconds) : 0
        let ms = Int((safe * 1000).rounded())
        let minutes = ms / 60000
        let secs = (ms / 1000) % 60
        return precise ? String(format: "%02d:%02d.%03d", minutes, secs, ms % 1000)
                       : String(format: "%02d:%02d", minutes, secs)
    }
}

@MainActor private final class PlaybackPulse: NSObject {
    weak var clock:RouteClock?
    private var link:CADisplayLink?
    private var previous:CFTimeInterval
    init(window:NSWindow, clock:RouteClock) {
        previous=CACurrentMediaTime()
        self.clock=clock
        super.init()
        let display=window.displayLink(target:self, selector:#selector(tick(_:)))
        display.preferredFrameRateRange=CAFrameRateRange(minimum:30, maximum:60, preferred:60)
        link=display
        display.add(to:.main,forMode:.common)
    }
    func stop() { link?.invalidate(); link=nil }
    @objc private func tick(_ sender:CADisplayLink) {
        guard let clock,clock.playing else {stop();return}
        let now=CACurrentMediaTime()
        let elapsed=now-previous
        previous=now
        clock.refreshDisplay(elapsed:elapsed)
    }
}

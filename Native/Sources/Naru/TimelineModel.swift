import Foundation
import Observation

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
        case .motion: return "관성 센서"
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
    @ObservationIgnored var moved:((Double)->Void)?
    var panelError:String?
    private(set) var time = 0.0 { didSet {moved?(time)} }
    func refineDuration(_ end:Double){
        guard end.isFinite,end>0,end != duration else{return}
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
    private var storedViewport: ClosedRange<Double> = 0...480
    var viewport: ClosedRange<Double> {
        get { storedViewport }
        set { setViewport(newValue) }
    }
    var analysis: ClosedRange<Double> = 180...275
    var drive:DriveData?
    var videoIssue:String?
    var gpsMissing=false
    var comparison = false
    private(set) var output: ClosedRange<Double> = 200...260
    private(set) var loop: ClosedRange<Double>?
    var playbackRate = 1.0
    private(set) var playing = false
    var hover: Double?
    private(set) var markers: [RouteMarker] = []
    private(set) var tracks = RouteTrack.allCases
    var hiddenTracks: Set<RouteTrack> = []
    var collapsedTracks: Set<RouteTrack> = []
    @ObservationIgnored private var markerSequence = 0
    @ObservationIgnored private var playback: Task<Void, Never>?

    init() {}

    func reset(_ duration: Double) {
        pause()
        self.duration = duration.isFinite ? max(0, duration) : 0
        time = 0
        viewport = 0...self.duration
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
        time = bounded(seconds)
    }

    func toggle() {
        if playing { pause(); return }
        guard duration > 0 else { return }
        if let loop, loop.upperBound > loop.lowerBound, !loop.contains(time) {
            time = loop.lowerBound
        } else if time >= duration {
            time = 0
        }
        playing = true
        playback = Task { @MainActor [weak self] in
            var tick=ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                let now=ContinuousClock.now
                let elapsed=tick.duration(to:now).components
                tick=now
                self.advanceFrame(elapsed:Double(elapsed.seconds)+Double(elapsed.attoseconds)/1e18)
                if !self.playing { return }
            }
        }
    }

    func pause() {
        playing = false
        playback?.cancel()
        playback = nil
    }

    /// One synthetic frame at 20 fps. Exposed for deterministic verification.
    func advanceFrame(elapsed:Double = 0.05) {
        guard playing else { return }
        let next = time + max(0.25, min(4, playbackRate)) * elapsed
        if let loop, loop.upperBound > loop.lowerBound, next >= loop.upperBound {
            time = loop.lowerBound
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
            seek(times[max(0,min(times.count-1,lo+frames-(frames>0 ? 1 : 0)))])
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
        guard seconds.isFinite else { return }
        setViewport((viewport.lowerBound + seconds)...(viewport.upperBound + seconds))
    }

    func fit() { viewport = 0...duration }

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

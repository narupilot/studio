import Foundation
import AVFoundation
import VideoToolbox
import CoreImage
import CoreMedia
import CoreVideo

struct FrameStamp: Sendable, Hashable {
    let source: String
    let segment: Int
    let ordinal: Int
    let t: Double
    let frameID: Int
    var captureNS: Int64?
    var publishedNS: Int64?
    var endOfFrameNS: Int64?
    // A standalone movie with one continuous edit explicitly schedules each
    // sample. A capture timestamp, by contrast, identifies a measurement.
    var usesMovieTime = false

    func displayTime(after previous: Double) -> Double {
        usesMovieTime ? t : previous + (t - previous) / 2
    }
}

enum MediaError: LocalizedError {
    case invalid(String), decode(Int32)
    var errorDescription: String? {
        switch self {
        case .invalid(let s): return "영상 읽기 실패 · " + s
        case .decode(let code): return "영상 디코딩 실패 · \(code)"
        }
    }
}

func mediaSource(_ name: String) -> String? {
    // Nearly every display tick already provides a canonical name.
    switch name {
    case "Road","Wide","Driver","QCamera":return name
    default:break
    }
    let s = name.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
    if s.contains("qcamera") || s.contains("qencode") { return "QCamera" }
    if s.contains("ecamera") || s.contains("wide") { return "Wide" }
    if s.contains("dcamera") || s.contains("driver") { return "Driver" }
    if s.contains("fcamera") || s.contains("road") || s.contains("front") { return "Road" }
    return ["road": "Road", "wide": "Wide", "driver": "Driver", "qcamera": "QCamera"][s]
}

/// Bounded, per-resource exclusive leases. Different URLs may decode concurrently.
/// A slot remains reserved while its resource is opening or in use.
/// The resource must not escape the withResource closure.
final class MediaDecoderPool<Resource: AnyObject>: @unchecked Sendable {
    private final class Slot {
        var resource: Resource?
        var busy = true
        var used: UInt64 = 0
    }
    private let condition = NSCondition()
    private let limit: Int
    private let open: (URL) throws -> Resource
    private let close: (Resource) -> Void
    private var slots: [URL: Slot] = [:]
    private var sequence: UInt64 = 0

    init(limit: Int, open: @escaping (URL) throws -> Resource, close: @escaping (Resource) -> Void) {
        precondition(limit > 0)
        self.limit = limit
        self.open = open
        self.close = close
    }

    private func acquire(_ url: URL) throws -> (Slot, Resource) {
        condition.lock()
        while true {
            if Task.isCancelled { condition.unlock(); throw CancellationError() }
            if let slot = slots[url] {
                if slot.busy { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05)); continue }
                guard let resource = slot.resource else { _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05)); continue }
                slot.busy = true
                condition.unlock()
                return (slot, resource)
            }
            if slots.count >= limit {
                guard let victim = slots.filter({ !$0.value.busy }).min(by: { $0.value.used < $1.value.used }) else {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                    continue
                }
                // Invalidate only idle resources, before opening their replacement.
                // Keeping this inside the condition protects the strict live-resource limit.
                if let resource = victim.value.resource { close(resource) }
                slots.removeValue(forKey: victim.key)
            }
            let slot = Slot()
            slots[url] = slot
            condition.unlock()
            do {
                let resource = try open(url)
                condition.lock()
                slot.resource = resource
                condition.unlock()
                return (slot, resource)
            } catch {
                condition.lock()
                slots.removeValue(forKey: url)
                condition.broadcast()
                condition.unlock()
                throw error
            }
        }
    }

    func withResource<T>(for url: URL, _ body: (Resource) throws -> T) throws -> T {
        let (slot, resource) = try acquire(url)
        defer {
            condition.lock()
            sequence &+= 1
            slot.used = sequence
            slot.busy = false
            condition.broadcast()
            condition.unlock()
        }
        return try body(resource)
    }
}

/// Share one read-only timing window and bounded decoder pool across surfaces.
final class DriveMedia: @unchecked Sendable {
    let duration: Double
    let times: [Double]
    let segmentRange: ClosedRange<Int>?
    private let pool: MediaDecoderPool<MediaDecoder>
    private let files: [String: [Int: SourceFile]]
    private let stateLock = NSLock()
    let stampCount: Int
    let unconfirmedCapture: Set<String>
    private let stamps: [String: [FrameStamp]]
    private let segmentStamps: [String: [Int: [FrameStamp]]]
    private var storedCoverage: [String: [ClosedRange<Double>]]
    private var checked: [URL: Bool] = [:]
    private var verifiedOrdinals: [URL: Set<Int>] = [:]
    private let partialTiming: Bool
    private var problems: [String]
    private let structurallyValid: Bool
    private var hardware: [URL: Bool] = [:]

    var coverage: [String: [ClosedRange<Double>]] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return storedCoverage
    }
    var synchronized: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let count = files.values.reduce(0) { $0 + $1.count }
        return structurallyValid && count > 0 && checked.count == count && checked.values.allSatisfy { $0 }
    }
    var issues: [String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return problems
    }
    var hardwareAccelerated: Bool? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return hardware.isEmpty ? nil : hardware.values.allSatisfy { $0 }
    }

    init(files input: [SourceFile], frames: [FrameStamp], sharing: DriveMedia? = nil,
         firstSegment: Int? = nil, allowEstimates: Bool = true, partialTiming: Bool = false) throws {
        self.partialTiming = partialTiming
        pool = sharing?.pool ?? MediaDecoderPool<MediaDecoder>(limit: 6, open: { try MediaDecoder(url: $0) }, close: { $0.close() })
        var mapped: [String: [Int: SourceFile]] = [:]
        let videos = input.filter { CatalogDisk.videos.contains($0.url.pathExtension.lowercased()) }
        for file in videos {
            let key = mediaSource(file.name) ?? mediaSource(file.url.lastPathComponent) ?? (videos.count == 1 ? "Road" : nil)
            guard let key else { continue }
            if mapped[key]?[file.segment] != nil { throw MediaError.invalid("중복 카메라 구간") }
            mapped[key, default: [:]][file.segment] = file
        }
        files = mapped
        var grouped: [String: [FrameStamp]] = [:]
        // Only for complete, standalone media. Keys are last sample PTS,
        // values are the exclusive ends of their respective source files.
        var presentationEnds: [String: [Double: Double]] = [:]
        var valid = !mapped.isEmpty && !frames.isEmpty && !partialTiming && frames.allSatisfy { $0.captureNS != nil }
        var messages: [String] = []
        var frameIndex: [String: [Int: [FrameStamp]]] = [:]
        for frame in frames where frame.t.isFinite && frame.t >= 0 && frame.ordinal >= 0 {
            if let key = mediaSource(frame.source), mapped[key]?[frame.segment] != nil {
                frameIndex[key, default: [:]][frame.segment, default: []].append(frame)
            }
        }
        let origin = firstSegment ?? mapped.values.flatMap { $0.keys }.min() ?? 0
        for (source, segments) in mapped {
            var accepted: [FrameStamp] = []
            for segment in segments.keys.sorted() {
                try Task.checkCancellation()
                guard let file = segments[segment] else { continue }
                var values = frameIndex[source]?[segment] ?? []
                var movieEnd: Double?
                // Logged snapshots never open media during initialization.
                if frames.isEmpty && allowEstimates && segment >= origin {
                    do {
                        if partialTiming {
                            // An untimed video can already present its first frame.
                            // The decoder validates the ordinal before enqueueing.
                            values = [FrameStamp(source:source,segment:segment,ordinal:0,
                                t:Double(segment-origin)*60,frameID:0)]
                        } else {
                            values = try pool.withResource(for:file.url) { decoder in
                                let count = try decoder.totalCount()
                                let base = decoder.presentationTime(at: 0) ?? 0
                                let continuous = decoder.continuousMovie
                                movieEnd = decoder.presentationEnd.map { Double(segment - origin) * 60 + $0 }
                                return try (0..<count).map { ordinal in
                                    if ordinal.isMultiple(of: 256) { try Task.checkCancellation() }
                                    let local = decoder.presentationTime(at: ordinal).map { $0 - base } ?? Double(ordinal) / 20
                                    return FrameStamp(source: source, segment: segment, ordinal: ordinal,
                                        t: Double(segment - origin) * 60 + max(0, local), frameID: ordinal,
                                        usesMovieTime: continuous)
                                }
                            }
                        }
                    } catch is CancellationError {throw CancellationError()}
                    catch {
                        messages.append("\(source) · \(segment) · \(error.localizedDescription)")
                    }
                }
                let ordered: [FrameStamp]
                if frames.isEmpty {
                    // Standalone samples were emitted in ordinal order above.
                    ordered = values
                } else {
                    let unique = Dictionary(grouping: values, by: \.ordinal)
                    ordered = unique.values.compactMap { $0.count == 1 ? $0.first : nil }.sorted { $0.ordinal < $1.ordinal }
                }
                let increasing = !zip(ordered, ordered.dropFirst()).contains { $0.t >= $1.t }
                if ordered.count != values.count || !increasing || ordered.isEmpty ||
                    ordered.enumerated().contains(where: { $0.offset != $0.element.ordinal }) {
                    valid = false
                    messages.append("\(source) · \(segment) · 로그 프레임 누락 또는 순서 불일치")
                }
                if increasing {
                    accepted += ordered
                    if frames.isEmpty, allowEstimates, !partialTiming, let last = ordered.last {
                        let delta = ordered.dropLast().last.map { last.t - $0.t } ?? 0
                        let estimate = last.t + ((delta > 0 && delta < 1) ? delta : 1.0 / 20)
                        let end = movieEnd.flatMap { $0.isFinite && $0 > last.t ? $0 : nil } ?? estimate
                        presentationEnds[source, default: [:]][last.t] = end
                    }
                }
            }
            grouped[source] = accepted.sorted { $0.t < $1.t }
        }
        stamps = grouped
        unconfirmedCapture = Set(grouped.compactMap { name, samples in
            samples.contains { $0.captureNS == nil } ? name : nil
        })
        stampCount = grouped.values.reduce(0) { $0 + $1.count }
        segmentStamps = grouped.mapValues { Dictionary(grouping: $0, by: \.segment) }
        var coverage: [String: [ClosedRange<Double>]] = [:]
        var end = 0.0
        for (source, samples) in grouped {
            let tails = presentationEnds[source] ?? [:]
            let runs: [ClosedRange<Double>]
            if samples.contains(where: \.usesMovieTime) {
                // Within a continuous movie edit, a long presentation is a
                // held picture. Never join across files or unknown edits.
                runs = (segmentStamps[source] ?? [:]).values.flatMap { part -> [ClosedRange<Double>] in
                    if let first = part.first, first.usesMovieTime, let last = part.last {
                        return [first.t...last.t]
                    }
                    return Self.intervals(part.map(\.t))
                }.sorted { $0.lowerBound < $1.lowerBound }
            } else {
                runs = Self.intervals(samples.map(\.t))
            }
            coverage[source] = runs.map { run in
                // A 20 fps sample at 1.95 is still the displayed picture at
                // 1.9667 in a 2 s movie. Never extend a logged capture or
                // invent a sample for a hole inside the file.
                let exclusive = tails[run.upperBound]
                end = max(end, exclusive ?? run.upperBound)
                return run.lowerBound...(exclusive?.nextDown ?? run.upperBound)
            }
        }
        storedCoverage = coverage
        duration = end
        let reference = ["Road", "Wide", "Driver", "QCamera"].compactMap { grouped[$0] }.first { !$0.isEmpty } ?? []
        times = Array(Set(reference.map(\.t))).sorted()
        let segments=reference.map(\.segment)
        if let a=segments.min(),let b=segments.max(){segmentRange=a...b}
        else {segmentRange=nil}
        structurallyValid = valid && !reference.isEmpty
        problems = messages
    }

    static func intervals(_ input: [Double]) -> [ClosedRange<Double>] {
        guard let first = input.first else { return [] }
        let deltas = zip(input, input.dropFirst()).map { $1 - $0 }.filter { $0 > 0 && $0 < 1 }.sorted()
        let cadence = deltas.isEmpty ? 0.05 : deltas[deltas.count / 2]
        // At 20 Hz one missing encoded frame spans 100 ms. A fixed 150 ms
        // threshold would incorrectly present that hole as normal coverage.
        let gap = cadence * 1.6
        var start = first, end = first
        var result: [ClosedRange<Double>] = []
        for t in input.dropFirst() {
            if t - end > gap {
                result.append(start...end)
                start = t
            }
            end = t
        }
        result.append(start...end)
        return result
    }

    func nearestStamp(_ source: String, at time: Double) -> FrameStamp? {
        guard time.isFinite, let key = mediaSource(source) else { return nil }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let entries = stamps[key], !entries.isEmpty,
              storedCoverage[key]?.contains(where: { $0.contains(time) }) == true else { return nil }
        var lo = 0, hi = entries.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if entries[mid].t < time { lo = mid + 1 } else { hi = mid }
        }
        if lo < entries.count, entries[lo].t == time { return entries[lo] }
        if lo > 0, entries[lo - 1].usesMovieTime { return entries[lo - 1] }
        let index = lo == 0 ? 0 : lo == entries.count ? lo - 1 :
            (time - entries[lo - 1].t <= entries[lo].t - time ? lo - 1 : lo)
        return entries[index]
    }

    /// Successors are actual encoded frames. Never infer ordinals from nominal FPS.
    func successors(of value:FrameStamp,limit:Int) -> [FrameStamp] {
        guard limit>0 else{return []}
        stateLock.lock()
        defer {stateLock.unlock()}
        guard let all=stamps[value.source] else{return []}
        var lo=0,hi=all.count
        while lo<hi {
            let mid=(lo+hi)/2
            if all[mid].t<=value.t {lo=mid+1} else {hi=mid}
        }
        guard let run=storedCoverage[value.source]?.first(where:{$0.contains(value.t)}) else {return []}
        return Array(all[lo...].prefix(limit).prefix(while: {
            $0.t <= run.upperBound && (value.usesMovieTime || $0.t - value.t < 0.5)
        }))
    }

    /// Validate the requested ordinal without scanning the remainder of the file.
    private func validate(_ source: String, stamp: FrameStamp, file: SourceFile, decoder: MediaDecoder) throws -> Bool {
        guard try decoder.contains(stamp.ordinal) else {
            stateLock.lock()
            let message = "\(source) · \(stamp.segment) · 영상 프레임 \(stamp.ordinal) 없음"
            if !problems.contains(message) { problems.append(message) }
            checked[file.url] = false
            stateLock.unlock()
            return false
        }
        let values = segmentStamps[source]?[stamp.segment] ?? []
        if let first = values.first,
           let p0 = decoder.presentationTime(at: first.ordinal),
           let p = decoder.presentationTime(at: stamp.ordinal),
           abs((p - p0) - (stamp.t - first.t)) > 0.025 {
            stateLock.lock()
            let message = "\(source) · \(stamp.segment) · 표시 시간 불일치"
            if !problems.contains(message) { problems.append(message) }
            checked[file.url] = false
            stateLock.unlock()
            return false
        }
        // An incomplete log intentionally contains only the frames observed so far.
        // Probe the end only when the last logged frame is actually requested.
        var complete = false
        if !partialTiming, let last = values.last, last.ordinal == stamp.ordinal {
            complete = !(try decoder.contains(last.ordinal + 1))
            if complete, let first = values.first, let p0 = decoder.presentationTime(at: first.ordinal) {
                complete = values.allSatisfy { value in
                    guard let p = decoder.presentationTime(at: value.ordinal) else { return false }
                    return abs((p - p0) - (value.t - first.t)) <= 0.025
                }
            }
            stateLock.lock()
            if complete {
                checked[file.url] = true
            } else {
                checked[file.url] = false
                let message = "\(source) · \(stamp.segment) · 로그와 영상 프레임 수 또는 표시 시간 불일치"
                if !problems.contains(message) { problems.append(message) }
            }
            stateLock.unlock()
        }
        return true
    }

    /// Container movies can have an edit, display transform or baked-in crop.
    /// Until that transform is known, annotate only the original sensor raster.
    func isSensorFrame(_ stamp: FrameStamp) -> Bool {
        guard !stamp.usesMovieTime, stamp.captureNS != nil,
              let file=files[stamp.source]?[stamp.segment],
              ["hevc","h265","h264"].contains(file.url.pathExtension.lowercased()) else {return false}
        return nearestStamp(stamp.source,at:stamp.t)==stamp
    }

    func verified(_ source: String, at time: Double) -> Bool {
        guard let stamp = nearestStamp(source, at: time), let key = mediaSource(source),
              let url = files[key]?[stamp.segment]?.url else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        return verifiedOrdinals[url]?.contains(stamp.ordinal) == true
    }

    private func decode<T>(_ source: String, at time: Double,
                           _ body: (MediaDecoder, Int) throws -> T?) throws -> T? {
        try Task.checkCancellation()
        guard let stamp = nearestStamp(source, at: time), let key = mediaSource(source),
              let file = files[key]?[stamp.segment] else { return nil }
        do {
            return try pool.withResource(for: file.url) { decoder in
                try Task.checkCancellation()
                guard try validate(key, stamp: stamp, file: file, decoder: decoder) else { return nil }
                let result = try body(decoder, stamp.ordinal)
                try Task.checkCancellation()
                if result != nil {
                    stateLock.lock()
                    verifiedOrdinals[file.url, default: []].insert(stamp.ordinal)
                    stateLock.unlock()
                }
                if let accelerated = decoder.hardwareAccelerated {
                    stateLock.lock()
                    hardware[file.url] = accelerated
                    stateLock.unlock()
                }
                return result
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            stateLock.lock()
            let message = "\(key) · \(stamp.segment) · \(error.localizedDescription)"
            if !problems.contains(message) { problems.append(message) }
            checked.removeValue(forKey: file.url)
            stateLock.unlock()
            throw error
        }
    }

    /// The composition renderer already owns a media worker and a CGContext
    /// for the duration of a single scene. Do not suspend while drawing.
    func imageForRendering(_ source: String, at time: Double) throws -> CGImage? {
        try decode(source, at: time) { try $0.image(at: $1) }
    }

    /// Only from a media worker. Release the decoder lease before requesting
    /// a second camera, even if both cameras are visible in multiple panels.
    func sensorBuffer(_ stamp: FrameStamp) throws -> CVPixelBuffer? {
        guard isSensorFrame(stamp) else { return nil }
        return try bufferForRendering(stamp.source,at:stamp.t)
    }

    /// The caller is already on a media worker. Keep decoder leases and
    /// buffer processing in one job without sending mutable buffers across it.
    func bufferForRendering(_ source:String, at time:Double) throws -> CVPixelBuffer? {
        try decode(source,at:time) { try $0.pixelBuffer(at:$1) }
    }

    /// Suspend the caller before taking a decoder lease or waiting on AVFoundation.
    func pixelBuffer(_ source: String, at time: Double) async throws -> CVPixelBuffer? {
        try await MediaWorkers.playback.run {
            try self.bufferForRendering(source,at:time)
        }
    }
}

enum ElementaryCodec {
    case hevc, h264
}

struct MediaUnit {
    var nals: [Range<Int>]
    let key: Bool
    let offset: Int
}

/// Serialize thumbnail work so opening a large gallery cannot spawn a decoder per visible cell.
enum CatalogImages {
    static func image(_ url: URL) async throws -> CGImage? {
        try await MediaWorkers.thumbnails.run { try makeImage(url) }
    }

    private static func makeImage(_ url: URL) throws -> CGImage? {
        try Task.checkCancellation()
        let decoder = try MediaDecoder(url:url)
        defer {decoder.close()}
        guard try decoder.contains(0),let frame=try decoder.image(at:0) else {return nil}
        try Task.checkCancellation()
        let ratio=min(1,480/Double(frame.width),270/Double(frame.height))
        let w=max(1,Int(Double(frame.width)*ratio)),h=max(1,Int(Double(frame.height)*ratio))
        guard let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{return nil}
        ctx.draw(frame,in:CGRect(x:0,y:0,width:w,height:h))
        return ctx.makeImage()
    }
}

private final class MediaDecoder {
    private let elementary: ElementaryDecoder?
    private let container: ContainerDecoder?
    func totalCount() throws -> Int {
        if let elementary { return try elementary.totalCount() }
        return try container?.totalCount() ?? 0
    }
    func contains(_ ordinal: Int) throws -> Bool {
        if let elementary { return try elementary.contains(ordinal) }
        return try container?.ensure(ordinal) ?? false
    }
    func presentationTime(at ordinal: Int) -> Double? {
        if let elementary { return elementary.presentationTime(at: ordinal) }
        return container?.presentationTime(at: ordinal)
    }
    var presentationEnd: Double? { container?.presentationEnd }
    var continuousMovie: Bool { container?.continuousEdit == true }
    var hardwareAccelerated: Bool? { elementary?.hardwareAccelerated }
    func close() { elementary?.close() }

    init(url: URL) throws {
        switch url.pathExtension.lowercased() {
        case "hevc", "h265", "h264":
            elementary = try ElementaryDecoder(stream: ElementaryStreamIndex(
                url: url, codec: url.pathExtension.lowercased() == "h264" ? .h264 : .hevc))
            container = nil
        case "ts":
            elementary = try ElementaryDecoder(stream: ElementaryStreamIndex(
                url: url, codec: .h264, isTransport: true))
            container = nil
        default:
            container = try ContainerDecoder(url: url)
            elementary = nil
        }
    }

    func pixelBuffer(at ordinal: Int) throws -> CVPixelBuffer? {
        if let elementary { return try elementary.pixelBuffer(at: ordinal) }
        return try container?.pixelBuffer(at: ordinal)
    }

    // Preview, sequential Studio export and playback reuse the same leased
    // reader. Avoid a fresh asset-image request for every container frame.
    private static let context = CIContext(options: [.cacheIntermediates: false])
    func image(at ordinal: Int) throws -> CGImage? {
        guard let pixel = try pixelBuffer(at: ordinal) else { return nil }
        let ci = CIImage(cvPixelBuffer: pixel)
        guard let image = Self.context.createCGImage(ci, from: ci.extent) else {
            throw MediaError.invalid("이미지 변환 실패")
        }
        return image
    }
}

private final class ContainerDecoder {
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private var pixelReader: AVAssetReader?
    private var pixelOutput: AVAssetReaderTrackOutput?
    private var pixelCache: [(CMTime, CVPixelBuffer)] = []
    private var lastPixelTime = CMTime.invalid
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private let generator: AVAssetImageGenerator
    private let cursor: (sample: AVSampleCursor, mapping: CMTimeMapping)?
    private let requiresTransform: Bool
    private var timestamps: [CMTime] = []
    private var lastReaderEnd = CMTime.invalid
    var continuousEdit: Bool {
        guard cursor != nil, let end = presentationEnd, let last = timestamps.last,
              let first = timestamps.first else { return false }
        return end.isFinite && end > CMTimeSubtract(last, first).seconds
    }
    var presentationEnd: Double? {
        guard finished, let first = timestamps.first else { return nil }
        let end = cursor.map { CMTimeRangeGetEnd($0.mapping.target) } ?? lastReaderEnd
        guard end.isNumeric else { return nil }
        return CMTimeSubtract(end, first).seconds
    }
    private var finished = false

    init(url: URL) throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = asset.tracks(withMediaType: .video).first else { throw MediaError.invalid("비디오 트랙이 없습니다.") }
        self.asset = asset
        self.track = track
        requiresTransform = !track.preferredTransform.isIdentity
        // A cursor addresses the underlying media, while generators and
        // readers use movie time. Even an untrimmed H.264 file can have a
        // nonzero media start because of encoder reordering.
        let edits = track.segments.filter { !$0.isEmpty }
        if edits.count == 1, let edit = edits.first?.timeMapping,
           edit.source.start.isNumeric, edit.target.start.isNumeric,
           edit.source.duration.isNumeric, CMTimeCompare(edit.source.duration, edit.target.duration) == 0,
           let sample = track.makeSampleCursor(presentationTimeStamp: edit.source.start),
           CMTimeCompare(sample.presentationTimeStamp, edit.source.start) == 0 {
            cursor = (sample, edit)
        } else {
            cursor = nil
        }
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
    }

    deinit { pixelReader?.cancelReading() }

    // B pictures can have earlier PTS than the preceding packet's DTS.
    // Traverse the sample table in presentation order. This also avoids
    // fetching the compressed payload just to find the next timestamp.
    func ensure(_ ordinal: Int) throws -> Bool {
        guard ordinal >= 0 else { return false }
        if !finished && timestamps.count <= ordinal {
            if let cursor {
                while timestamps.count <= ordinal {
                    try Task.checkCancellation()
                    let pts = cursor.sample.presentationTimeStamp
                    let edit = cursor.mapping
                    guard pts.isNumeric else { throw MediaError.invalid("영상 표시 시각이 없습니다.") }
                    if CMTimeCompare(pts, CMTimeRangeGetEnd(edit.source)) >= 0 { finished = true; break }
                    let time = CMTimeAdd(CMTimeSubtract(pts, edit.source.start), edit.target.start)
                    guard time.isNumeric, timestamps.last.map({ CMTimeCompare(time, $0) >= 0 }) ?? true else {
                        throw MediaError.invalid("영상 표시 시각을 확인할 수 없습니다.")
                    }
                    guard timestamps.count < 1_000_000 else { throw MediaError.invalid("영상 시간 인덱스 제한 초과") }
                    timestamps.append(time)
                    if cursor.sample.stepInPresentationOrder(byCount: 1) != 1 {
                        finished = true
                        break
                    }
                }
            } else {
                timestamps = try readPresentationTimes()
                finished = true
            }
        }
        return timestamps.indices.contains(ordinal)
    }

    // For compound edits or assets without a cursor, use movie-time PTS for one
    // bounded file. Publish nothing if the read is interrupted or truncated.
    private func readPresentationTimes() throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError.invalid("비디오 트랙을 읽을 수 없습니다.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaError.invalid("영상 인덱스를 읽을 수 없습니다.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var times: [CMTime] = []
        var lastPTS = CMTime.invalid, lastEnd = CMTime.invalid
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard pts.isNumeric else { throw MediaError.invalid("영상 표시 시각이 없습니다.") }
            guard times.count < 1_000_000 else { throw MediaError.invalid("영상 시간 인덱스 제한 초과") }
            if !lastPTS.isNumeric || CMTimeCompare(pts, lastPTS) > 0 {
                lastPTS = pts
                lastEnd = CMTimeAdd(pts, CMSampleBufferGetOutputDuration(sample))
            }
            times.append(pts)
        }
        guard reader.status == .completed else { throw reader.error ?? MediaError.invalid("영상 샘플을 읽을 수 없습니다.") }
        lastReaderEnd = lastEnd
        return times.sorted { CMTimeCompare($0, $1) < 0 }
    }

    func totalCount() throws -> Int {
        while !finished { _ = try ensure(timestamps.count) }
        return timestamps.count
    }

    func presentationTime(at ordinal: Int) -> Double? {
        guard timestamps.indices.contains(ordinal) else { return nil }
        // Subtract in rational time before conversion. A floating-point
        // offset can otherwise put a request just beyond the last sample.
        return CMTimeSubtract(timestamps[ordinal], timestamps[0]).seconds
    }

    private func restartPixels(at time: CMTime) throws {
        pixelReader?.cancelReading()
        pixelReader = nil
        pixelOutput = nil
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: time, duration: .positiveInfinity)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { throw MediaError.invalid("영상 픽셀 트랙을 읽을 수 없습니다.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaError.invalid("영상 디코딩을 시작할 수 없습니다.") }
        pixelReader = reader
        pixelOutput = output
        lastPixelTime = .invalid
    }

    func pixelBuffer(at ordinal: Int) throws -> CVPixelBuffer? {
        guard try ensure(ordinal) else { return nil }
        let time = timestamps[ordinal]
        if let cached = pixelCache.first(where: { CMTimeCompare($0.0, time) == 0 }) { return cached.1 }
        // A display transform requires the image generator's orientation handling.
        if requiresTransform { return try renderedPixel(at: ordinal) }
        if pixelReader == nil || !lastPixelTime.isNumeric ||
            CMTimeCompare(time, lastPixelTime) < 0 || CMTimeSubtract(time, lastPixelTime).seconds > 1 {
            do { try restartPixels(at: time) }
            catch {
                try Task.checkCancellation()
                return try renderedPixel(at: ordinal)
            }
        }
        while let output = pixelOutput {
            try Task.checkCancellation()
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard CMSampleBufferGetNumSamples(sample) > 0,
                  let pixel = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard pts.isNumeric else { continue }
            lastPixelTime = pts
            pixelCache.append((pts, pixel))
            if pixelCache.count > 8 { pixelCache.removeFirst() }
            let comparison = CMTimeCompare(pts, time)
            if comparison == 0 { return pixel }
            if comparison > 0 { break }
        }
        // Some assets cannot start a reader at an arbitrary presentation time.
        return try renderedPixel(at: ordinal)
    }

    private func renderedPixel(at ordinal: Int) throws -> CVPixelBuffer? {
        guard let image = try exactImage(at: ordinal) else { return nil }
        var pixel: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, image.width, image.height,
            kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixel)
        guard status == kCVReturnSuccess, let pixel else { throw MediaError.decode(status) }
        Self.context.render(CIImage(cgImage: image), to: pixel)
        return pixel
    }

    private func exactImage(at ordinal: Int) throws -> CGImage? {
        guard try ensure(ordinal) else { return nil }
        var actual = CMTime.invalid
        let image = try generator.copyCGImage(at: timestamps[ordinal], actualTime: &actual)
        guard abs(CMTimeSubtract(actual, timestamps[ordinal]).seconds) < 0.001 else {
            throw MediaError.invalid("요청한 프레임의 표시 시간이 일치하지 않습니다.")
        }
        return image
    }
}

private final class ElementaryDecoder {
    private let stream: ElementaryStreamIndex
    private let format: CMVideoFormatDescription
    private var session: VTDecompressionSession?
    private let cacheLock = NSLock()
    private var buffers: [Int: CVPixelBuffer] = [:]
    private var next = 0
    private(set) var hardwareAccelerated: Bool?

    init(stream: ElementaryStreamIndex) throws {
        self.stream = stream
        let codec = stream.codec
        let params = stream.parameters.map { $0 as NSData }
        let pointers = params.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = params.map(\.length)
        var result: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeBufferPointer { p in
            sizes.withUnsafeBufferPointer { s in
                if codec == .hevc {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: p.count,
                        parameterSetPointers: p.baseAddress!, parameterSetSizes: s.baseAddress!,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &result)
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: p.count,
                    parameterSetPointers: p.baseAddress!, parameterSetSizes: s.baseAddress!,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &result)
            }
        }
        guard status == noErr, let result else { throw MediaError.decode(status) }
        format = result
    }

    func contains(_ ordinal: Int) throws -> Bool { try stream.ensure(ordinal) }
    func totalCount() throws -> Int { try stream.allCount() }
    func presentationTime(at ordinal: Int) -> Double? { stream.presentationTime(at: ordinal) }
    private func unit(_ ordinal: Int) -> MediaUnit { stream.unit(ordinal) }

    deinit { invalidateSession() }

    private func invalidateSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func createSession() throws {
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: { ref, frameRef, status, _, image, _, _ in
                guard status == noErr, let ref, let frameRef, let image else { return }
                let decoder = Unmanaged<ElementaryDecoder>.fromOpaque(ref).takeUnretainedValue()
                decoder.store(image, at: Int(bitPattern: frameRef) - 1)
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &session)
        if status != noErr {
            let software = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: false] as CFDictionary
            status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault, formatDescription: format,
                decoderSpecification: software, imageBufferAttributes: attributes as CFDictionary,
                outputCallback: &callback, decompressionSessionOut: &session)
        }
        guard status == noErr else { throw MediaError.decode(status) }
        if let session {
            var value: CFTypeRef?
            let status = withUnsafeMutablePointer(to: &value) { pointer in
                VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                      allocator: kCFAllocatorDefault, valueOut: UnsafeMutableRawPointer(pointer))
            }
            if status == noErr {
                hardwareAccelerated = (value as? NSNumber)?.boolValue
            }
        }
    }

    func close() {
        invalidateSession()
        next = 0
        cacheLock.lock()
        buffers.removeAll()
        cacheLock.unlock()
    }

    private func store(_ image: CVPixelBuffer, at ordinal: Int) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        buffers[ordinal] = image
        if buffers.count > 12, let oldest = buffers.keys.min() { buffers.removeValue(forKey: oldest) }
    }

    private func buffer(at ordinal: Int) -> CVPixelBuffer? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return buffers[ordinal]
    }

    private func restart(at ordinal: Int) throws {
        var key = ordinal
        while key > 0 && !unit(key).key {
            if key % 256 == 0 { try Task.checkCancellation() }
            key -= 1
        }
        guard unit(key).key else { throw MediaError.invalid("키프레임이 없습니다.") }
        // A forward seek within the same group of pictures can continue
        // decoding from the last submission. Restarting would repeat the GOP.
        if session != nil, ordinal >= next, key <= next { return }
        close()
        next = key
        try createSession()
    }

    private func submit(_ ordinal: Int) throws {
        guard let session else { throw MediaError.invalid("디코더가 없습니다.") }
        var bytes = Data()
        for nal in unit(ordinal).nals {
            guard nal.count <= Int(UInt32.max) else { throw MediaError.invalid("잘못된 NAL 크기") }
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(try stream.read(nal))
        }
        var block: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        guard status == kCMBlockBufferNoErr, let block else { throw MediaError.decode(status) }
        status = bytes.withUnsafeBytes { p in
            CMBlockBufferReplaceDataBytes(with: p.baseAddress!, blockBuffer: block,
                                         offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard status == kCMBlockBufferNoErr else { throw MediaError.decode(status) }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(ordinal), timescale: 20), decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw MediaError.decode(status) }
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
            flags: [], frameRefcon: UnsafeMutableRawPointer(bitPattern: ordinal + 1), infoFlagsOut: nil)
        guard status == noErr else { throw MediaError.decode(status) }
    }

    func pixelBuffer(at ordinal: Int) throws -> CVPixelBuffer? {
        guard try contains(ordinal) else { return nil }
        if let cached = buffer(at: ordinal) { return cached }
        do {
            if ordinal < next || ordinal > next + 45 || session == nil { try restart(at: ordinal) }
            while try contains(next), buffer(at: ordinal) == nil {
                try Task.checkCancellation()
                try submit(next)
                next += 1
                // A reordered picture may need later input. Bound lookahead for malformed streams.
                if next > ordinal + 16 { break }
            }
            if buffer(at: ordinal) == nil, let session {
                let finish = VTDecompressionSessionFinishDelayedFrames(session)
                guard finish == noErr else { throw MediaError.decode(finish) }
                let wait = VTDecompressionSessionWaitForAsynchronousFrames(session)
                guard wait == noErr else { throw MediaError.decode(wait) }
            }
            guard let image = buffer(at: ordinal) else {
                throw MediaError.invalid("요청한 프레임이 디코딩되지 않았습니다.")
            }
            return image
        } catch is CancellationError {
            // Cancellation is checked between complete submissions. Keep the
            // decoder reference pictures and the bounded frame cache for reuse.
            throw CancellationError()
        } catch {
            close()
            throw error
        }
    }
}

import Foundation
import AVFoundation
import VideoToolbox
import CoreImage
import CoreMedia
import CoreVideo

struct FrameStamp: Sendable, Equatable {
    let source: String
    let segment: Int
    let ordinal: Int
    let t: Double
    let frameID: Int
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

/// Call frame from a worker thread for playback and export.
final class DriveMedia: @unchecked Sendable {
    let duration: Double
    let times: [Double]
    private let pool: MediaDecoderPool<MediaDecoder>
    private let files: [String: [Int: SourceFile]]
    private let stateLock = NSLock()
    private var stamps: [String: [FrameStamp]]
    private var storedCoverage: [String: [ClosedRange<Double>]]
    private var checked: [URL: Bool] = [:]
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
         firstSegment: Int? = nil, allowEstimates: Bool = true) throws {
        pool = sharing?.pool ?? MediaDecoderPool<MediaDecoder>(limit: 4, open: { try MediaDecoder(url: $0) }, close: { $0.close() })
        var mapped: [String: [Int: SourceFile]] = [:]
        let videos = input.filter { ["hevc", "h265", "h264", "ts", "mp4", "mov", "m4v"].contains($0.url.pathExtension.lowercased()) }
        for file in videos {
            let key = mediaSource(file.name) ?? mediaSource(file.url.lastPathComponent) ?? (videos.count == 1 ? "Road" : nil)
            guard let key else { continue }
            if mapped[key]?[file.segment] != nil { throw MediaError.invalid("중복 카메라 구간") }
            mapped[key, default: [:]][file.segment] = file
        }
        files = mapped
        var grouped: [String: [FrameStamp]] = [:]
        var valid = !mapped.isEmpty && !frames.isEmpty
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
                var values = (frameIndex[source]?[segment] ?? []).sorted { $0.ordinal < $1.ordinal }
                // Logged snapshots never open media during initialization.
                if frames.isEmpty && allowEstimates && segment >= origin {
                    do {
                        let decoder = try MediaDecoder(url: file.url)
                        let native = decoder.presentationTimes
                        let base = native.compactMap { $0 }.first ?? 0
                        values = (0..<decoder.count).map { ordinal in
                            let local = native[ordinal].map { $0 - base } ?? Double(ordinal) / 20
                            return FrameStamp(source: source, segment: segment, ordinal: ordinal,
                                t: Double(segment - origin) * 60 + max(0, local), frameID: ordinal)
                        }
                    } catch {
                        messages.append("\(source) · \(segment) · \(error.localizedDescription)")
                    }
                }
                let unique = Dictionary(grouping: values, by: \.ordinal)
                let ordered = unique.values.compactMap { $0.count == 1 ? $0.first : nil }.sorted { $0.ordinal < $1.ordinal }
                let increasing = !zip(ordered, ordered.dropFirst()).contains { $0.t >= $1.t }
                if ordered.count != values.count || !increasing || ordered.isEmpty ||
                    ordered.map(\.ordinal) != Array(0..<ordered.count) {
                    valid = false
                    messages.append("\(source) · \(segment) · 로그 프레임 누락 또는 순서 불일치")
                }
                if increasing { accepted += ordered }
            }
            grouped[source] = accepted.sorted { $0.t < $1.t }
        }
        stamps = grouped
        storedCoverage = grouped.mapValues { Self.intervals($0.map(\.t)) }
        let reference = ["Road", "Wide", "Driver", "QCamera"].compactMap { grouped[$0] }.first { !$0.isEmpty } ?? []
        times = Array(Set(reference.map(\.t))).sorted()
        duration = max(0, grouped.values.flatMap { $0.map(\.t) }.max() ?? 0)
        structurallyValid = valid && !reference.isEmpty
        problems = messages
    }

    /// Decode a full-size first image. Raw streams first use a bounded prefix to avoid
    /// indexing the entire segment for a thumbnail.
    static func poster(_ file: SourceFile) throws -> CGImage? {
        try Task.checkCancellation()
        let ext = file.url.pathExtension.lowercased()
        if ["hevc", "h265", "h264"].contains(ext) {
            let handle = try FileHandle(forReadingFrom: file.url)
            defer { try? handle.close() }
            if let prefix = try handle.read(upToCount: 4 * 1024 * 1024), !prefix.isEmpty,
               let index = try? ElementaryIndex(data: prefix, codec: ext == "h264" ? .h264 : .hevc),
               let decoder = try? ElementaryDecoder(index: index) {
                defer { decoder.close() }
                if let image = try? decoder.image(at: 0) { return image }
            }
        }
        try Task.checkCancellation()
        let decoder = try MediaDecoder(url: file.url)
        defer { decoder.close() }
        return decoder.count > 0 ? try decoder.image(at: 0) : nil
    }

    static func intervals(_ input: [Double]) -> [ClosedRange<Double>] {
        guard let first = input.first else { return [] }
        let deltas = zip(input, input.dropFirst()).map { $1 - $0 }.filter { $0 > 0 && $0 < 1 }.sorted()
        let cadence = deltas.isEmpty ? 0.05 : deltas[deltas.count / 2]
        let gap = max(0.15, cadence * 2.5)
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
        let index = lo == 0 ? 0 : lo == entries.count ? lo - 1 :
            (time - entries[lo - 1].t <= entries[lo].t - time ? lo - 1 : lo)
        return entries[index]
    }

    /// Validate only the requested source and segment while its decoder is exclusively leased.
    private func validate(_ source: String, segment: Int, file: SourceFile, decoder: MediaDecoder) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard checked[file.url] == nil else { return }
        let values = (stamps[source] ?? []).filter { $0.segment == segment }.sorted { $0.ordinal < $1.ordinal }
        let native = decoder.presentationTimes
        var usable = values.filter { $0.ordinal < decoder.count }
        var valid = values.count == decoder.count && !values.isEmpty
        if let first = usable.first, native.indices.contains(first.ordinal), let p0 = native[first.ordinal] {
            if usable.contains(where: { stamp in
                guard native.indices.contains(stamp.ordinal), let p = native[stamp.ordinal] else { return false }
                return abs((p - p0) - (stamp.t - first.t)) > 0.025
            }) {
                valid = false
                usable = []
                problems.append("\(source) · \(segment) · 표시 시간 불일치")
            }
        }
        if values.count != decoder.count {
            problems.append("\(source) · \(segment) · 로그 \(values.count) / 영상 \(decoder.count)")
        }
        checked[file.url] = valid
        let others = (stamps[source] ?? []).filter { $0.segment != segment }
        let updated = (others + usable).sorted { $0.t < $1.t }
        stamps[source] = updated
        storedCoverage[source] = Self.intervals(updated.map(\.t))
    }

    func verified(_ source:String, at time:Double)->Bool {
        guard let stamp=nearestStamp(source,at:time),let key=mediaSource(source),
              let url=files[key]?[stamp.segment]?.url else{return false}
        stateLock.lock();defer{stateLock.unlock()}
        return checked[url]==true
    }

    func frame(_ source: String, at time: Double) throws -> CGImage? {
        try Task.checkCancellation()
        guard let stamp = nearestStamp(source, at: time), let key = mediaSource(source),
              let file = files[key]?[stamp.segment] else { return nil }
        do {
            return try pool.withResource(for: file.url) { decoder in
                try Task.checkCancellation()
                validate(key, segment: stamp.segment, file: file, decoder: decoder)
                guard let current = nearestStamp(key, at: time), current.segment == stamp.segment,
                      current.ordinal < decoder.count else { return nil }
                try Task.checkCancellation()
                let image = try decoder.image(at: current.ordinal)
                try Task.checkCancellation()
                if let accelerated = decoder.hardwareAccelerated {
                    stateLock.lock()
                    hardware[file.url] = accelerated
                    stateLock.unlock()
                }
                return image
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
}

private enum ElementaryCodec {
    case hevc, h264
}

private struct MediaUnit {
    var nals: [Range<Int>]
    let key: Bool
    let offset: Int
}

private struct ElementaryIndex {
    let data: Data
    let codec: ElementaryCodec
    let units: [MediaUnit]
    let parameters: [Data]
    let pts: [Double?]

    init(data: Data, codec: ElementaryCodec, anchors: [(Int, Double)] = []) throws {
        self.data = data
        self.codec = codec
        var starts: [(Int, Int)] = []
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard bytes.count >= 4 else { return }
            guard let base=bytes.baseAddress else{return}
            var offset=2
            while offset<bytes.count,let one=memchr(base.advanced(by:offset),1,bytes.count-offset) {
                let i=base.distance(to:UnsafeRawPointer(one))
                if bytes[i-1]==0 && bytes[i-2]==0 {
                    starts.append((i - (i>=3 && bytes[i-3]==0 ? 3 : 2),i+1))
                }
                offset=i+1
            }
        }
        var units: [MediaUnit] = []
        var pending: [Range<Int>] = []
        var hasVCL = false
        var key = false
        var unitOffset = 0
        var params: [Int: Data] = [:]
        func flush() {
            if hasVCL { units.append(MediaUnit(nals: pending, key: key, offset: unitOffset)) }
            pending = []
            hasVCL = false
            key = false
        }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in starts.indices {
                let begin = starts[i].1
                let end = i + 1 < starts.count ? starts[i + 1].0 : bytes.count
                guard end > begin + (codec == .hevc ? 2 : 1) else { continue }
                let type = codec == .hevc ? Int((bytes[begin] >> 1) & 0x3f) : Int(bytes[begin] & 0x1f)
                let vcl = codec == .hevc ? type <= 31 : (1...5).contains(type)
                let first = vcl && (bytes[begin + (codec == .hevc ? 2 : 1)] & 0x80 != 0)
                let parameter = codec == .hevc ? (32...34).contains(type) : (type == 7 || type == 8)
                let prefix = codec == .hevc ? (parameter || type == 35 || type == 39) : (parameter || type == 9 || type == 6)
                if hasVCL && ((vcl && first) || prefix) { flush() }
                if parameter && params[type] == nil { params[type] = data.subdata(in: begin..<end) }
                if vcl && !hasVCL { unitOffset = starts[i].0; hasVCL = true }
                if vcl && (codec == .hevc ? (16...23).contains(type) : type == 5) { key = true }
                pending.append(begin..<end)
            }
        }
        flush()
        let needed = codec == .hevc ? [32, 33, 34] : [7, 8]
        guard !units.isEmpty, needed.allSatisfy({ params[$0] != nil }) else {
            throw MediaError.invalid("영상 프레임 또는 코덱 설정이 없습니다.")
        }
        self.units = units
        parameters = needed.compactMap { params[$0] }
        var anchorIndex = 0
        var current: Double?
        var timestamps: [Double?] = []
        for unit in units {
            while anchorIndex < anchors.count && anchors[anchorIndex].0 <= unit.offset {
                current = anchors[anchorIndex].1
                anchorIndex += 1
            }
            timestamps.append(current)
        }
        pts = timestamps
    }

    static func transport(_ data: Data) throws -> ElementaryIndex {
        var stream = Data()
        var anchors: [(Int, Double)] = []
        var videoPID: Int?
        var lastPTS: Int64?
        var wrap: Int64 = 0
        try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            guard b.count >= 188 else { throw MediaError.invalid("짧은 전송 스트림") }
            var start = 0
            while start + 376 < b.count && !(b[start] == 0x47 && b[start + 188] == 0x47 && b[start + 376] == 0x47) { start += 1 }
            guard start + 376 < b.count else { throw MediaError.invalid("MPEG-TS 동기 바이트가 없습니다.") }
            while start + 188 <= b.count {
                guard b[start] == 0x47 else { throw MediaError.invalid("MPEG-TS 패킷 불연속") }
                let pid = (Int(b[start + 1] & 0x1f) << 8) | Int(b[start + 2])
                let payloadStart = b[start + 1] & 0x40 != 0
                let control = (b[start + 3] >> 4) & 3
                var p = start + 4
                if control == 2 || control == 3 { p += 1 + Int(b[p]) }
                if (control == 1 || control == 3) && p < start + 188 {
                    if payloadStart && p + 9 <= start + 188 && b[p] == 0 && b[p + 1] == 0 && b[p + 2] == 1 &&
                        (0xe0...0xef).contains(b[p + 3]) {
                        if videoPID == nil { videoPID = pid }
                        if videoPID == pid {
                            if b[p + 7] & 0x80 != 0 && p + 14 <= start + 188 {
                                let raw = (Int64(b[p + 9] & 0x0e) << 29) |
                                    (Int64(b[p + 10]) << 22) | (Int64(b[p + 11] & 0xfe) << 14) |
                                    (Int64(b[p + 12]) << 7) | Int64(b[p + 13] >> 1)
                                if let lastPTS, raw < lastPTS - (1 << 32) { wrap += 1 << 33 }
                                lastPTS = raw
                                anchors.append((stream.count, Double(raw + wrap) / 90_000))
                            }
                            p += 9 + Int(b[p + 8])
                            if p < start + 188 { stream.append(contentsOf: b[p..<(start + 188)]) }
                        }
                    } else if videoPID == pid && !payloadStart {
                        stream.append(contentsOf: b[p..<(start + 188)])
                    }
                }
                start += 188
            }
        }
        guard videoPID != nil else { throw MediaError.invalid("비디오 PES가 없습니다.") }
        return try ElementaryIndex(data: stream, codec: .h264, anchors: anchors)
    }
}

/// Serialize thumbnail work so opening a large gallery cannot spawn a decoder per visible cell.
actor CatalogImages {
    static let shared = CatalogImages()
    func image(_ url: URL) throws -> CGImage? {
        try Task.checkCancellation()
        let decoder = try MediaDecoder(url:url)
        defer {decoder.close()}
        guard decoder.count>0,let frame=try decoder.image(at:0) else {return nil}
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
    var count: Int { elementary?.count ?? container?.count ?? 0 }
    var presentationTimes: [Double?] { elementary?.presentationTimes ?? container?.presentationTimes ?? [] }
    var hardwareAccelerated: Bool? { elementary?.hardwareAccelerated }
    func close() { elementary?.close() }

    init(url: URL) throws {
        switch url.pathExtension.lowercased() {
        case "hevc", "h265", "h264", "ts":
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let ext = url.pathExtension.lowercased()
            let index = try ext == "ts" ? ElementaryIndex.transport(data) :
                ElementaryIndex(data: data, codec: ext == "h264" ? .h264 : .hevc)
            elementary = try ElementaryDecoder(index: index)
            container = nil
        default:
            container = try ContainerDecoder(url: url)
            elementary = nil
        }
    }

    func image(at ordinal: Int) throws -> CGImage? {
        if let elementary { return try elementary.image(at: ordinal) }
        return try container?.image(at: ordinal)
    }
}

private final class ContainerDecoder {
    private let generator: AVAssetImageGenerator
    private let timestamps: [CMTime]
    var count: Int { timestamps.count }
    var presentationTimes: [Double?] { timestamps.map { $0.seconds } }

    init(url: URL) throws {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { throw MediaError.invalid("비디오 트랙이 없습니다.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError.invalid("비디오 트랙을 읽을 수 없습니다.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? MediaError.invalid("영상 인덱스를 읽을 수 없습니다.") }
        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            let t = CMSampleBufferGetPresentationTimeStamp(sample)
            if t.isNumeric { times.append(t) }
        }
        guard reader.status == .completed, !times.isEmpty else {
            throw reader.error ?? MediaError.invalid("영상 샘플이 없습니다.")
        }
        timestamps = times.sorted { CMTimeCompare($0, $1) < 0 }
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
    }

    func image(at ordinal: Int) throws -> CGImage? {
        guard timestamps.indices.contains(ordinal) else { return nil }
        var actual = CMTime.invalid
        let image = try generator.copyCGImage(at: timestamps[ordinal], actualTime: &actual)
        guard abs(CMTimeSubtract(actual, timestamps[ordinal]).seconds) < 0.001 else {
            throw MediaError.invalid("요청한 프레임의 표시 시간이 일치하지 않습니다.")
        }
        return image
    }
}

private final class ElementaryDecoder {
    private let index: ElementaryIndex
    private let format: CMVideoFormatDescription
    private var session: VTDecompressionSession?
    private let cacheLock = NSLock()
    private var buffers: [Int: CVPixelBuffer] = [:]
    private var next = 0
    private static let context = CIContext(options: [.cacheIntermediates: false])
    var count: Int { index.units.count }
    var presentationTimes: [Double?] { index.pts }
    private(set) var hardwareAccelerated: Bool?

    init(index: ElementaryIndex) throws {
        self.index = index
        let params = index.parameters.map { $0 as NSData }
        let pointers = params.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = params.map(\.length)
        var result: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeBufferPointer { p in
            sizes.withUnsafeBufferPointer { s in
                if index.codec == .hevc {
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

    deinit { invalidateSession() }

    private func invalidateSession() {
        if let session {
            // The callback uses an unretained decoder reference. Drain pending work before
            // invalidating the session or allowing this decoder to be released.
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
                let ordinal = Int(bitPattern: frameRef) - 1
                decoder.store(image, at: ordinal)
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &session)
        guard status == noErr else { throw MediaError.decode(status) }
        if let session {
            var value: CFTypeRef?
            if VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                     allocator: kCFAllocatorDefault, valueOut: &value) == noErr {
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
        if buffers.count > 32, let oldest = buffers.keys.min() { buffers.removeValue(forKey: oldest) }
    }

    private func buffer(at ordinal: Int) -> CVPixelBuffer? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return buffers[ordinal]
    }

    private func restart(at ordinal: Int) throws {
        invalidateSession()
        cacheLock.lock()
        buffers.removeAll()
        cacheLock.unlock()
        var key = ordinal
        while key > 0 && !index.units[key].key { key -= 1 }
        guard index.units[key].key else { throw MediaError.invalid("키프레임이 없습니다.") }
        next = key
        try createSession()
    }

    private func submit(_ ordinal: Int) throws {
        guard let session else { throw MediaError.invalid("디코더가 없습니다.") }
        var bytes = Data()
        for nal in index.units[ordinal].nals {
            guard nal.count <= Int(UInt32.max) else { throw MediaError.invalid("잘못된 NAL 크기") }
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(index.data.subdata(in: nal))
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
        let ref = UnsafeMutableRawPointer(bitPattern: ordinal + 1)
        status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
            flags: [], frameRefcon: ref, infoFlagsOut: nil)
        guard status == noErr else { throw MediaError.decode(status) }
        let wait = VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard wait == noErr else { throw MediaError.decode(wait) }
    }

    func image(at ordinal: Int) throws -> CGImage? {
        guard index.units.indices.contains(ordinal) else { return nil }
        if buffer(at: ordinal) == nil {
            if ordinal < next || ordinal > next + 45 || session == nil { try restart(at: ordinal) }
            while next < count && buffer(at: ordinal) == nil {
                try Task.checkCancellation()
                try submit(next)
                next += 1
            }
            if buffer(at: ordinal) == nil, let session {
                VTDecompressionSessionFinishDelayedFrames(session)
                VTDecompressionSessionWaitForAsynchronousFrames(session)
            }
        }
        guard let pixel = buffer(at: ordinal) else { throw MediaError.invalid("요청한 프레임이 디코딩되지 않았습니다.") }
        let ci = CIImage(cvPixelBuffer: pixel)
        guard let image = Self.context.createCGImage(ci, from: ci.extent) else { throw MediaError.invalid("이미지 변환 실패") }
        return image
    }
}

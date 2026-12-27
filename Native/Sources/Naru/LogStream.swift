import Foundation
import CerealStream

/// The only values materialised are the channels requested by consumers.
/// Discovery visits actual payloads, independently of the sample selection.
struct StreamDemand: Sendable, Equatable {
    var paths: Set<String> = []
    var packets = false
    var model = false
    var browse = true
    var cameras = true
    var positions = true
    // Studio charts require an exact pre-roll even when seeking into a new
    // segment. This is a window requirement, not a different decoded column.
    var traceSeconds: Double = 0
    static let timing = StreamDemand(browse: false)
    static let bounds = StreamDemand(browse: false, cameras: false, positions: false)
    static let playback = StreamDemand(paths: ["carState.vEgo", "carState.aEgo"])
    // DBC paths use bus.message.signal. Numeric cereal packet fields such as
    // can.0.address must still be resolved through the schema.
    var busPaths: Set<String> { paths.filter {
        ($0.hasPrefix("can.") || $0.hasPrefix("sendcan.")) && $0.split(separator:".").count == 4
    }}
    func covers(_ other: Self) -> Bool {
        paths.isSuperset(of: other.paths) && (!other.packets || packets) && (!other.model || model) &&
        (!other.browse || browse) && (!other.cameras || cameras) && (!other.positions || positions)
    }
}

struct Capture: Sendable {
    let camera: Int, segment: Int, ordinal: Int, frameID: Int
    let published: Int64, sof: Int64, eof: Int64
    static let names = ["Road", "Wide", "Driver", "QCamera"]
    func stamp(origin: Int64) -> FrameStamp {
        FrameStamp(source: Self.names[camera], segment: segment, ordinal: ordinal,
                   t: Double((sof > 0 ? sof : published) - origin) * 1e-9, frameID: frameID,
                   captureNS:sof>0 ? sof:nil,publishedNS:published,endOfFrameNS:eof>0 ? eof:nil)
    }
}

struct ModelSample: Sendable {
    let ns: Int64
    var lines: [String: [Float]]
}

struct SegmentSlice: Sendable {
    let id: Int
    let demand: StreamDemand
    let origin: Int64
    let startNS: Int64
    let endNS: Int64
    let complete: Bool
    let info: [String: String]
    let units: [String: String]
    let samples: [String: [SamplePoint]]
    let captures: [Capture]
    let gps: [GPSPoint]
    let packets: [CANPacket]
    let models: [ModelSample]
    var start: Double { Double(startNS - origin) * 1e-9 }
    var end: Double { Double(endNS - origin) * 1e-9 }
}

/// Confined to one RoutePlan. No producer queue: the consumer pulls a bounded
/// batch, checks cancellation, then either publishes, continues or closes.
final class LogStream {
    private let id: Int
    private let demand: StreamDemand
    private let dbc: DBC?
    private let busPaths: Set<String>
    private var reference: Int64?
    private var reader: OpaquePointer?
    private var bounds = NaruBounds()
    private(set) var complete = false
    private var metadata = [String:String]()
    private var units = [String:String]()
    private var signals = [String:[(Int64, Double)]]()
    private var frames = [Capture]()
    private var fixes = [(Int64, Double, Double)]()
    private var packets = [(Int64, CANPacket)]()
    private var models = [ModelSample]()
    private var addresses = Set<UInt64>()
    private var selectedAddresses = Set<UInt64>()
    private var entries = 0
    private var overflow = false
    private static let limit = 2_000_000

    init(file: SourceFile, origin: Int64?, demand: StreamDemand, dbc: DBC?) throws {
        id = file.segment
        self.demand = demand
        reference = origin
        self.dbc = dbc
        busPaths = demand.busPaths
        var output = NaruOutput()
        output.context = Unmanaged.passUnretained(self).toOpaque()
        output.meta = { ctx, key, value in
            guard let key, let value else {return}
            let name = String(cString: key)
            let s = String(String(cString: value).prefix(200))
            if !s.isEmpty && s != "unknown" { LogStream.owner(ctx).metadata[name] = s }
        }
        if demand.cameras {
            output.frame = { ctx, stream, segment, ordinal, frameID, published, sof, eof in
                let streamData = LogStream.owner(ctx)
                guard streamData.frames.count < 100_000 else {streamData.overflow = true; return}
                streamData.frames.append(Capture(camera: Int(stream), segment: Int(segment), ordinal: Int(ordinal),
                    frameID: Int(frameID), published: published, sof: sof, eof: eof))
                if sof <= 0 {streamData.metadata["captureFallback"] = "1"}
            }
        }
        if demand.positions {
            output.position = { ctx, ts, lat, lon in
                let stream = LogStream.owner(ctx)
                guard stream.fixes.count < 100_000 else {stream.overflow = true; return}
                stream.fixes.append((ts,lat,lon))
            }
        }
        if demand.browse {
            output.path = { ctx, name in
                if let name {LogStream.owner(ctx).units[String(cString:name)] = ""}
            }
        }
        output.sample = { ctx, name, ts, number in
            if let name {LogStream.owner(ctx).append(String(cString:name), ts, number)}
        }
        if demand.packets || (dbc != nil && (demand.browse || !busPaths.isEmpty)) {
            output.packet = { ctx, ts, sent, bus, address, bytes, size in
                LogStream.owner(ctx).receive(ts, sent != 0, Int(bus), address, bytes, size)
            }
        }
        if demand.model {
            output.line = { ctx, time, group, line, values, count in
                let stream = LogStream.owner(ctx)
                guard stream.models.count < 12_000 else {stream.overflow = true; return}
                if stream.models.last?.ns != time {stream.models.append(ModelSample(ns:time, lines:[:]))}
                let key = ["position","laneLines","roadEdges"][Int(group)] + String(line)
                stream.models[stream.models.count-1].lines[key] = Array(UnsafeBufferPointer(start:values, count:count))
            }
        }
        var error = [CChar](repeating: 0, count: 512)
        let selection = demand.paths.subtracting(busPaths).sorted().joined(separator: "\n")
        reader = naru_open(file.url.path, selection, output, &error, 512)
        if reader == nil {throw DriveFailure(String(cString:error))}
    }

    deinit { if let reader {naru_close(reader)} }

    private static func owner(_ context: UnsafeMutableRawPointer?) -> LogStream {
        Unmanaged<LogStream>.fromOpaque(context!).takeUnretainedValue()
    }
    private func append(_ path: String, _ ts: Int64, _ value: Double) {
        guard entries < Self.limit else {overflow = true;return}
        entries += 1
        signals[path,default:[]].append((ts,value))
    }

    private func receive(_ ts:Int64, _ sent:Bool, _ bus:Int, _ address:UInt32, _ bytes:UnsafePointer<UInt8>?, _ size:Int) {
        let key = UInt64(address) | UInt64(bus) << 32 | (sent ? UInt64(1) << 40 : 0)
        if !demand.packets && addresses.contains(key) && !selectedAddresses.contains(key) {return}
        let packet = CANPacket(t:0,sent:sent,bus:bus,address:address,data:bytes.map {Data(bytes:$0,count:size)} ?? Data())
        if demand.packets {
            guard packets.count < 500_000 else {overflow = true;return}
            packets.append((ts,packet))
        }
        guard let dbc else {return}
        if !addresses.contains(key) {
            let descriptions = dbc.paths(for:packet)
            let selected = !busPaths.isDisjoint(with: descriptions.keys)
            if demand.browse {
                for (path,unit) in descriptions where units.count < 32_768 {units[path]=unit}
            }
            if addresses.count < 65_536 {
                addresses.insert(key)
                if selected {selectedAddresses.insert(key)}
            } else if selected {
                dbc.decode(packet,requested:busPaths) { path,value in append(path,ts,value) }
            }
        }
        if selectedAddresses.contains(key) {
            dbc.decode(packet,requested:busPaths) { path,value in append(path,ts,value) }
        }
    }

    /// Publish an early prefix as soon as the requested playhead has lookahead.
    /// The same decoder then advances from its current compressed offset.
    func read(through target: Double? = nil) throws -> SegmentSlice {
        guard let reader else {throw DriveFailure("로그 스트림이 닫혔습니다.")}
        var error = [CChar](repeating: 0, count: 512)
        while !complete {
            try Task.checkCancellation()
            let state = naru_read(reader, 512, &bounds, &error, 512)
            guard state >= 0 else {throw DriveFailure(String(cString:error))}
            if overflow {throw DriveFailure("현재 구간의 데이터 한도를 넘었습니다. 표시할 신호 수를 줄이세요.")}
            // Freeze the route origin at the first nonempty batch, identically
            // for prefixes, full scans, analysis and export. Subsequent late
            // events keep their original (possibly negative) relative times.
            if reference == nil && bounds.start > 0 { reference = bounds.start }
            complete = state == 0
            if let target, bounds.start > 0, Double(bounds.end - (reference ?? bounds.start)) * 1e-9 >= target {break}
        }
        try Task.checkCancellation()
        guard bounds.start > 0 else {throw DriveFailure("유효한 로그 시각이 없습니다.")}
        let base = reference ?? bounds.start
        guard bounds.end >= base else {throw DriveFailure("주행 중 기준 시계가 변경되었습니다.")}
        func seconds(_ time: Int64) -> Double { Double(time - base) * 1e-9 }
        var info = metadata
        info["originNS"] = String(base)
        info["eventCount"] = String(bounds.count)
        info["timestampRegressionCount"] = String(bounds.regressions)
        info["invalidTimestampCount"] = String(bounds.invalid)
        info["incompleteSegments"] = bounds.truncated == 0 ? "[]" : "[\(id)]"
        var series = [String:[SamplePoint]]()
        for (path,raw) in signals {
            var points = raw.map {SamplePoint(t:seconds($0.0),value:$0.1)}
            if bounds.regressions != 0 { points.sort { $0.t < $1.t } }
            series[path] = points
        }
        let orderedPackets=bounds.regressions == 0 ? packets : packets.sorted { $0.0 < $1.0 }
        return SegmentSlice(id:id,demand:demand,origin:base,startNS:bounds.start,endNS:bounds.end,
            complete:complete, info:info, units:units, samples:series, captures:frames,
            gps:fixes.map { GPSPoint(t:seconds($0.0),lat:$0.1,lon:$0.2) },
            packets:orderedPackets.map { time,p in CANPacket(t:seconds(time),sent:p.sent,bus:p.bus,address:p.address,data:p.data) },
            models:models.sorted { $0.ns < $1.ns })
    }
}

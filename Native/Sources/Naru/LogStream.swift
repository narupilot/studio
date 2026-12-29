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
    static let routeTrace = StreamDemand(browse:false,cameras:false,positions:true)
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
    var roadID, wideID: Int?
    var leads: [LeadPrediction] = []
    var laneProbabilities = [Float]()
    var edgeDeviations = [Float]()
    var accelerations = [Float]()
    var velocities = [Float]()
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
    var travel = [TravelSample]()
    var perception = PerceptionIndex()
    // Only overview slices carry a display resolution. They are never used as
    // original measurements, including when reusing an overlapping viewport.
    var overview: OverviewDetail? = nil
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
    private var fixes = [PositionReading]()
    private var travel = [TravelReading]()
    private var packets = [(Int64, CANPacket)]()
    private var models = [ModelSample]()
    private var perception = PerceptionIndex()
    private var perceptionPoints = 0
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
            output.position = { ctx, ts, kind, lat, lon in
                let stream = LogStream.owner(ctx)
                guard stream.fixes.count < 100_000 else {stream.overflow = true; return}
                guard let source=PositionSource(rawValue:Int(kind)) else {return}
                stream.fixes.append(PositionReading(ns:ts,source:source,lat:lat,lon:lon))
            }
            output.travel = { ctx, ts, east, north in
                let stream=LogStream.owner(ctx)
                guard stream.travel.count < 64_000 else {stream.overflow=true;return}
                stream.travel.append(TravelReading(ns:ts,velocity:SIMD2(east,north)))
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
            output.model = { ctx, ns, road, wide in
                let stream=LogStream.owner(ctx)
                guard stream.models.count < 12_000 else {stream.overflow=true; return}
                stream.models.append(ModelSample(ns:ns, lines:[:], roadID:road >= 0 ? Int(road) : nil,
                                                 wideID:wide >= 0 ? Int(wide) : nil))
            }
            output.profile = { ctx, channel, values, count in
                let stream=LogStream.owner(ctx)
                guard !stream.overflow, let i=stream.models.indices.last, count > 0 else {return}
                let samples=Array(UnsafeBufferPointer(start:values,count:count))
                switch channel {
                case 0: stream.models[i].laneProbabilities=samples
                case 1: stream.models[i].edgeDeviations=samples
                case 2: stream.models[i].accelerations=samples
                case 3: stream.models[i].velocities=samples
                default: break
                }
            }
            output.motion = { ctx, ns, velocity, acceleration, brake in
                let stream=LogStream.owner(ctx)
                guard stream.perception.motion.count < 64_000 else {stream.overflow=true; return}
                stream.perception.motion.append(EgoMotion(ns:ns,velocity:Double(velocity),
                    acceleration:Double(acceleration),braking:brake != 0))
            }
            output.spin = { ctx, ns, x, y, z in
                let stream=LogStream.owner(ctx)
                guard stream.perception.rotation.count < 64_000 else {stream.overflow=true;return}
                stream.perception.rotation.append(DeviceSpin(ns:ns,rate:SIMD3(Double(x),Double(y),Double(z))))
            }
            output.status = { ctx, ns, state, available in
                let stream=LogStream.owner(ctx)
                guard stream.perception.status.count < 64_000 else {stream.overflow=true; return}
                stream.perception.status.append(DrivingState(ns:ns,mode:DrivingMode(rawValue:Int(state)),
                    available:available != 0))
            }
            output.torque = { ctx, ns, value in
                let stream=LogStream.owner(ctx)
                guard stream.perception.steering.count < 64_000 else {stream.overflow=true; return}
                stream.perception.steering.append(SteeringSample(ns:ns,torque:Double(value)))
            }
            output.planning = { ctx, ns, value in
                let stream=LogStream.owner(ctx)
                guard stream.perception.planning.count < 12_000 else {stream.overflow=true; return}
                stream.perception.planning.append(PlanningSample(ns:ns,e2e:value == 1))
            }
            output.line = { ctx, time, group, line, values, count in
                let stream = LogStream.owner(ctx)
                guard !stream.overflow, stream.models.last?.ns == time, count > 0 else { return }
                stream.perceptionPoints += count/3
                guard stream.perceptionPoints <= LogStream.limit else { stream.overflow=true; return }
                let key = ["position","laneLines","roadEdges"][Int(group)] + String(line)
                stream.models[stream.models.count-1].lines[key] = Array(UnsafeBufferPointer(start:values, count:count))
            }
            output.lead = { ctx, slot, probability, offset, points, count in
                let stream=LogStream.owner(ctx)
                guard !stream.overflow, !stream.models.isEmpty, (0...1).contains(probability),
                      offset.isFinite, offset >= 0, let points, count > 0,
                      points[0].x.isFinite, points[0].x > 0, points[0].y.isFinite else { return }
                stream.perceptionPoints += count
                guard stream.perceptionPoints <= LogStream.limit else { stream.overflow=true; return }
                var path=[SIMD3<Float>]()
                var acceleration=[Float]()
                for point in UnsafeBufferPointer(start:points,count:count) {
                    guard point.x.isFinite, point.y.isFinite, point.x > 0 else { break }
                    if !path.isEmpty && !(point.time.isFinite && point.time > path.last!.z) { break }
                    path.append(SIMD3(point.x,point.y,point.time))
                    if acceleration.count+1 == path.count && point.acceleration.isFinite {acceleration.append(point.acceleration)}
                }
                let sigma=SIMD2(points[0].xStd,points[0].yStd)
                let known=sigma.x.isFinite && sigma.y.isFinite && sigma.x>=0 && sigma.y>=0
                let lead=LeadPrediction(slot:Int(slot), probability:probability, offset:offset,
                                        points:path,accelerations:acceleration,initialDeviation:known ? sigma:nil)
                stream.models[stream.models.count-1].leads.append(lead)
            }
            output.radar = { ctx, ns, modelNS, selected, targets, count in
                let stream=LogStream.owner(ctx)
                stream.perceptionPoints += count
                guard stream.perceptionPoints <= LogStream.limit,
                      stream.perception.selected.count + stream.perception.returns.count < 32_000 else {
                    stream.overflow=true; return
                }
                let values=UnsafeBufferPointer(start:targets,count:count).compactMap { entry -> RadarTarget? in
                    guard entry.distance.isFinite,entry.distance>0,entry.left.isFinite,entry.speed.isFinite else {return nil}
                    return RadarTarget(slot:Int(entry.slot), track:entry.tracked != 0 ? entry.track : nil,
                                       distance:entry.distance, left:entry.left, speed:entry.speed,
                                       velocity:entry.velocity.isFinite ? Double(entry.velocity):nil,
                                       acceleration:entry.acceleration.isFinite ? Double(entry.acceleration):nil)
                }
                let record=RadarSample(ns:ns,modelNS:modelNS,targets:values)
                if selected != 0 {stream.perception.selected.append(record)}
                else {stream.perception.returns.append(record)}
            }
            output.calibration = { ctx,ns,c in
                let stream=LogStream.owner(ctx)
                guard stream.perception.calibration.count < 12_000 else {stream.overflow=true;return}
                let wide=SIMD3(Double(c.wideRoll), Double(c.widePitch), Double(c.wideYaw))
                stream.perception.calibration.append(RoadCalibration(ns:ns,
                    rotation:SIMD3(Double(c.roll),Double(c.pitch),Double(c.yaw)),
                    wideRotation:c.hasWide != 0 && RoadCalibration.plausible(wide) ? wide:nil,
                    height:c.valid != 0 ? Double(c.height):0))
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
            // Only the position-only map scan may show complete messages
            // preceding a missing Zstd tail. Never promote this to a good
            // source, a media index, a chart, an analysis or an export.
            let partialTrace = state == NARU_MISSING_ZSTD_TAIL &&
                demand == .routeTrace && bounds.count > 0 && target == nil
            guard state >= 0 || partialTrace else {throw DriveFailure(String(cString:error))}
            if overflow {throw DriveFailure("현재 구간의 데이터 한도를 넘었습니다. 표시할 신호 수를 줄이세요.")}
            // Freeze the route origin at the first nonempty batch, identically
            // for prefixes, full scans, analysis and export. Subsequent late
            // events keep their original (possibly negative) relative times.
            if reference == nil && bounds.start > 0 { reference = bounds.start }
            complete = state == 0 || partialTrace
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
        let orderedModels = bounds.regressions == 0 ? models : models.sorted { $0.ns < $1.ns }
        var index = perception
        if demand.model { index.index(orderedModels) }
        return SegmentSlice(id:id,demand:demand,origin:base,startNS:bounds.start,endNS:bounds.end,
            complete:complete, info:info, units:units, samples:series, captures:frames,
            gps:PositionReading.route(fixes,origin:base),
            packets:orderedPackets.map { time,p in CANPacket(t:seconds(time),sent:p.sent,bus:p.bus,address:p.address,data:p.data) },
            models:orderedModels,travel:TravelReading.route(travel,origin:base),perception:index)
    }
}

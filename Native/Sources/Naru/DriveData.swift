import Foundation

struct SamplePoint: Sendable, Equatable {
    let t, value: Double
    var startsRun = false
}
struct GPSPoint: Sendable, Equatable { let t,lat,lon:Double }
struct DriveFailure: LocalizedError {
    let message:String
    init(_ message:String){self.message=message}
    var errorDescription:String? {message}
}

/// A read-only presentation window. Only requested scalar columns and camera
/// stamps live here. Values, cursors and overlays never open a file or issue SQL.
final class DriveData: Sendable {
    let plan: RoutePlan
    let slices: [SegmentSlice]
    let focus: Int?
    let activeRange: ClosedRange<Double>?
    let gap:ClosedRange<Double>?
    let readyTimes: Bool
    let exactEnd: Bool
    let hasLogs: Bool
    let pendingSignals: Bool
    let paths: [String]
    let directory:SignalDirectory
    var browserSignals:[BenchSignal] {directory.fields}
    let gps: [GPSPoint]
    let media: DriveMedia
    let overviewCoverage:[String:[ClosedRange<Double>]]?
    let duration: Double
    let metadata: [String:String]
    let units: [String:String]
    let comparison: DriveData?
    let canPackets: [CANPacket]
    private let seriesByPath: [String:[SamplePoint]]
    var hasCaptureMapping: Bool {media.synchronized && metadata["captureFallback"] == nil}
    var sourceURLs: [URL] {plan.files.map(\.url)}
    let partial: Bool
    var sliceCount: Int {slices.count}

    init(plan: RoutePlan, slices: [SegmentSlice] = [], focus: Int? = nil, gap:ClosedRange<Double>? = nil,
         durationHint: Double = 0, exact: Bool = false, sharing: DriveMedia? = nil,
         comparison: DriveData? = nil, mediaFiles: [SourceFile] = [], mediaOrigin: Int = 0,
         available: [String:String] = [:], overviewCoverage:[String:[ClosedRange<Double>]]?=nil,
         firstVideoFrameOnly: Bool = false, history: [String:[SamplePoint]] = [:]) throws {
        self.partial = firstVideoFrameOnly || slices.contains{!$0.complete}
        self.overviewCoverage=overviewCoverage;self.gap=gap
        self.plan=plan; self.focus=focus; self.comparison=comparison
        self.exactEnd=exact
        let ordered = slices.sorted {$0.id < $1.id}
        self.slices=ordered
        let active = ordered.first {$0.id==focus}
        readyTimes = focus != nil
        hasLogs = focus == nil || active != nil
        pendingSignals = focus == nil || (partial && active != nil)
        canPackets = active?.packets ?? []
        var info=[String:String](), fields=available, positions=[GPSPoint](), frames=[FrameStamp]()
        var columns=history
        var count=0
        for slice in ordered {
            try Task.checkCancellation()
            info.merge(slice.info) { first,_ in first }
            count += Int(slice.info["eventCount"] ?? "") ?? 0
            if slice.info["captureFallback"] != nil {info["captureFallback"]="1"}
            if slice.info["incompleteSegments"] != "[]" {info["incompleteSegments"]=slice.info["incompleteSegments"]}
            fields.merge(slice.units) { old,_ in old }
            positions += slice.gps
            frames += slice.captures.map { $0.stamp(origin:slice.origin) }
            for (path,points) in slice.samples {
                if fields[path] == nil {fields[path]=""}
                if let previous = columns[path]?.last, let first = points.first {
                    columns[path,default:[]].append(contentsOf:points)
                    if first.t < previous.t {columns[path]?.sort {$0.t < $1.t}}
                } else {columns[path] = points}
            }
        }
        info["eventCount"]=String(count)
        metadata=info; units=fields; paths=fields.keys.sorted()
        gps=positions.sorted {$0.t < $1.t}
        seriesByPath=columns
        // The first camera prefix is never published to the signal browser.
        // Do not build a second directory or mount a plot for a partial range.
        directory = partial ? .empty : SignalDirectory(BenchSignal.descriptors(paths,units:fields))
        media=try DriveMedia(files:mediaFiles,frames:frames,sharing:sharing,firstSegment:mediaOrigin,
                             allowEstimates:ordered.isEmpty && focus != nil,partialTiming:partial)
        duration=max(durationHint,media.duration,ordered.map(\.end).max() ?? 0)
        if !hasLogs, !partial, plan.files.count == 1, duration > 0, !media.times.isEmpty {
            // A standalone movie owns its whole timeline. There is no next
            // segment to request whenever the playhead crosses another minute.
            activeRange = 0...duration
        } else {
            activeRange = active.map {max(0,$0.start)...max(0,$0.end)}
        }
    }

    func model(at time:Double) -> [String:[[Double]]] {
        guard time.isFinite, time>=0, time<=duration else {return [:]}
        var latest: ModelSample?
        for slice in slices where !slice.models.isEmpty && slice.start<=time && slice.end>=time-0.15 {
            let models=slice.models
            var lo=0,hi=models.count
            while lo<hi {
                let mid=(lo+hi)/2
                if Double(models[mid].ns-slice.origin)*1e-9 <= time {lo=mid+1} else {hi=mid}
            }
            if lo>0 {
                let chosen=models[lo-1]
                if time-Double(chosen.ns-slice.origin)*1e-9 <= 0.15, chosen.ns > (latest?.ns ?? -1) {latest=chosen}
            }
        }
        return latest?.lines.mapValues { raw in
            stride(from:0,to:raw.count,by:3).map { i in [Double(raw[i]),Double(raw[i+1]),Double(raw[i+2])] }
        } ?? [:]
    }

    static func unit(_ path:String, fields:[String:String]) -> String {
        switch path {
        case "carState.vEgo","carState.vEgoRaw","carState.vEgoCluster":return "m/s"
        case "carState.aEgo":return "m/s²"
        case "carState.steeringAngleDeg":return "°"
        case "carState.steeringRateDeg":return "°/s"
        default:return fields[path] ?? ""
        }
    }
    func unit(_ path:String) -> String {Self.unit(path,fields:units)}

    private static func insertion(_ data:[SamplePoint], _ t:Double, after:Bool) -> Int {
        var lo=0,hi=data.count
        while lo<hi {
            let mid=(lo+hi)/2
            if data[mid].t<t || (after && data[mid].t==t) {lo=mid+1} else {hi=mid}
        }
        return lo
    }
    private func samples(_ path:String, in range:ClosedRange<Double>) -> ArraySlice<SamplePoint> {
        guard let column=seriesByPath[path],range.lowerBound.isFinite,range.upperBound.isFinite else {return []}
        return column[Self.insertion(column,range.lowerBound,after:false)..<Self.insertion(column,range.upperBound,after:true)]
    }
    func points(_ path:String,in range:ClosedRange<Double>) -> [SamplePoint] {Array(samples(path,in:range))}

    /// Each pixel bucket retains its endpoints and extrema in measurement order.
    /// Explicit run boundaries survive reduction even on a long viewport.
    func series(_ path:String,in range:ClosedRange<Double>,pixels:Int) -> [SamplePoint] {
        Self.reduce(samples(path,in:range),in:range,pixels:pixels)
    }
    static func reduce(_ data:ArraySlice<SamplePoint>,in range:ClosedRange<Double>,pixels:Int) -> [SamplePoint] {
        guard !data.isEmpty else {return []}
        let bins=max(1,min(8192,pixels))
        let factor=Double(bins)/max(1e-9,range.upperBound-range.lowerBound)
        var result=[SamplePoint]()
        var start=data.startIndex,low=start,high=start,bucket=0
        var gap=false
        func flush(_ last:Int) {
            var previous = -1
            for index in [start,min(low,high),max(low,high),last] where index != previous {
                var point=data[index]
                if index==start && gap {point.startsRun=true}
                result.append(point)
                previous=index
            }
        }
        for i in data.indices {
            let point=data[i]
            let bin=Int((point.t-range.lowerBound)*factor)
            let split=point.startsRun || (i>data.startIndex && point.t-data[i-1].t>0.5)
            if i==data.startIndex || bin != bucket || split {
                if i>data.startIndex {flush(i-1)}
                start=i; low=i; high=i; bucket=bin; gap=split
            } else if point.value<data[low].value {low=i}
            else if point.value>data[high].value {high=i}
        }
        flush(data.endIndex-1)
        return result
    }
    func value(_ path:String,at time:Double) -> Double? {
        guard time.isFinite,time>=0,time<=duration,let column=seriesByPath[path] else{return nil}
        let i=Self.insertion(column,time,after:true)
        guard i>0,time-column[i-1].t<=0.5 else{return nil}
        return column[i-1].value
    }
}

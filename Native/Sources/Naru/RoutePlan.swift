import Foundation
import CryptoKit

/// Small optional hints only. No sample, raw event, video, location or file
/// path is persisted. Source attributes and a format revision scope each entry.
private struct SourceBounds: Codable {
    let first, last, origin: Int64
    private static func location(_ file: SourceFile) throws -> URL {
        var dir = try FileManager.default.url(for:.cachesDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["NARU_CACHE_DIR"] {dir=URL(fileURLWithPath:path)}
        #endif
        dir=dir.appendingPathComponent("studio.narupilot/StreamBounds",isDirectory:true)
        let attrs=try FileManager.default.attributesOfItem(atPath:file.url.path)
        guard let size=attrs[.size] as? NSNumber, let modified=attrs[.modificationDate] as? Date,
              let inode=attrs[.systemFileNumber] as? NSNumber else {throw CocoaError(.fileReadUnknown)}
        let fingerprint="3:\(file.url.path):\(inode):\(size):\(modified.timeIntervalSince1970.bitPattern)"
        let key=SHA256.hash(data:Data(fingerprint.utf8)).map{String(format:"%02x",$0)}.joined()
        return dir.appendingPathComponent(key)
    }
    static func cached(_ file: SourceFile) -> Self? {
        guard let url=try? location(file), let data=try? Data(contentsOf:url), data.count<256,
              let entry=try? JSONDecoder().decode(Self.self,from:data),
              entry.origin>=0,entry.first>0,entry.first<=entry.last,entry.last>=entry.origin else {return nil}
        return entry
    }
    func store(_ file:SourceFile) {
        guard let url=try? Self.location(file),let data=try? JSONEncoder().encode(self) else {return}
        try? FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        try? data.write(to:url,options:.atomic)
    }
}

actor RoutePlan {
    nonisolated let files: [SourceFile]
    nonisolated let cameraWindows = CameraWindows()
    nonisolated let dbcURL: URL?
    private var dbc: DBC?
    private var groups=[Int:[SourceFile]]()
    private var logs=[Int:SourceFile]()
    private var ids=[Int]()
    private var cache=[Int:SegmentSlice]()
    private var recency=[Int]()
    private func touch(_ id:Int) {
        recency.removeAll{$0==id}
        recency.append(id)
        while recency.count>3 {cache.removeValue(forKey:recency.removeFirst())}
    }
    private var bounds=[Int:ClosedRange<Double>]()
    private var origin:Int64?
    private var standaloneEnd:Double?
    private var pool:DriveMedia?
    private var available=[String:String]()
    private(set) var reads=0
    private(set) var hits=0
    init(_ files:[SourceFile],dbc:URL?=nil){self.files=files;self.dbcURL=dbc}

    private func prepare() throws {
        guard ids.isEmpty else {return}
        try Task.checkCancellation()
        groups=Dictionary(grouping:files,by:\.segment)
        for (id,group) in groups {
            logs[id] = CatalogDisk.preferredLog(group)
        }
        let sorted=(logs.isEmpty ? Array(groups.keys) : Array(logs.keys)).sorted()
        guard let first=sorted.first,let last=sorted.last,first>=0,last<100_000_000 else {
            throw DriveFailure("유효한 주행 구간이 없습니다.")
        }
        if let dbcURL {dbc=try DBC(url:dbcURL)}
        ids=sorted
    }

    private func remember(_ slice:SegmentSlice,retain:Bool=true) throws {
        try Task.checkCancellation()
        guard slice.complete else {return}
        if slice.id == ids.first {origin=slice.origin}
        guard slice.origin==origin else {throw DriveFailure("주행의 기준 시각이 바뀌었습니다.")}
        let range=slice.start...slice.end
        if bounds[slice.id] != range,let file=logs[slice.id] {
            bounds[slice.id]=range
            SourceBounds(first:slice.startNS,last:slice.endNS,origin:slice.id==ids.first ? slice.origin:0).store(file)
        }
        guard retain else {return}
        available.merge(slice.units) { first,_ in first }
        cache[slice.id]=slice
        touch(slice.id)
    }

    private func open(_ id:Int,_ demand:StreamDemand) throws -> LogStream {
        try Task.checkCancellation()
        guard let file=logs[id] else {throw DriveFailure("구간의 원본 로그가 없습니다.")}
        reads += 1
        return try LogStream(file:file,origin:id==ids.first ? nil:origin,demand:demand,dbc:dbc)
    }
    private func read(_ id:Int,_ demand:StreamDemand) throws -> SegmentSlice {
        try Task.checkCancellation()
        if let hit=cache[id],hit.demand.covers(demand) {touch(id);hits+=1;return hit}
        let slice=try open(id,demand).read()
        try remember(slice)
        return slice
    }
    private func measure(_ id:Int) throws {
        guard bounds[id]==nil,let file=logs[id] else {return}
        if let hit=SourceBounds.cached(file),id != ids.first || hit.origin>0 {
            if id==ids.first {origin=hit.origin}
            if let origin,hit.last>=origin {
                bounds[id]=Double(hit.first-origin)*1e-9...Double(hit.last-origin)*1e-9
                return
            }
        }
        try remember(open(id,.bounds).read(),retain:false)
    }
    func visibleSegments(_ range:ClosedRange<Double>,origin:Int64) throws -> ClosedRange<Int> {
        try prepare()
        self.origin=origin
        let start=try locate(range.lowerBound,demand:.bounds)
        let end=try locate(range.upperBound,demand:.bounds)
        return max(ids[0],start-1)...min(ids.last!,max(start,end)+1)
    }
    func extent() async throws -> Double? {
        try prepare()
        if logs.isEmpty {
            if let standaloneEnd {return standaloneEnd}
            // Only the last original is needed to trim a partial last minute.
            // This runs after first presentation. No capture clock is inferred.
            let first=ids[0],last=ids.last!
            let tail=groups[last] ?? [], currentPool=pool
            let lastMedia=try await MediaWorkers.playback.run {
                try DriveMedia(files:tail,frames:[],sharing:currentPool,firstSegment:first)
            }
            try Task.checkCancellation()
            guard !lastMedia.times.isEmpty else{return nil}
            standaloneEnd=lastMedia.duration
            return standaloneEnd
        }
        try measure(ids.first!)
        try measure(ids.last!)
        return bounds[ids.last!]?.upperBound
    }

    /// The minute number is only a probe hint. Never assign sample times from it.
    private func locate(_ t:Double, demand:StreamDemand) throws -> Int {
        if let known=bounds.filter({$0.value.contains(t)}).keys.max() {return known}
        let estimate=ids[0]+Int(min(max(0,t/60),1e9))
        var lo=0,hi=ids.count-1
        var i=ids.firstIndex(of:estimate) ?? (lo+hi)/2
        while lo<=hi {
            let id=ids[i]
            if bounds[id]==nil {
                if id==estimate {_ = try read(id,demand)} else {try measure(id)}
            }
            guard let span=bounds[id] else {break}
            if span.contains(t) {return id}
            if t<span.lowerBound {hi=i-1} else {lo=i+1}
            i=(lo+hi)/2
        }
        return ids[max(0,min(hi,ids.count-1))]
    }

    /// Fetch the original trace samples before a Studio segment without
    /// retaining any preceding pictures, model arrays or CAN packet lists.
    private func trace(before current:SegmentSlice,for demand:StreamDemand,
                       excluding:Set<Int>) throws -> [String:[SamplePoint]] {
        guard demand.traceSeconds>0,current.start>0,!demand.paths.isEmpty else{return [:]}
        let lower=max(0,current.start-min(120,demand.traceSeconds)-0.5)
        let columns=StreamDemand(paths:demand.paths,browse:false,cameras:false,positions:false)
        var history=[String:[SamplePoint]](),count=0
        for id in ids.reversed() where id<current.id {
            try Task.checkCancellation()
            if let end=bounds[id]?.upperBound,end<lower {break}
            let part:SegmentSlice
            if let hit=cache[id],hit.demand.covers(columns) {part=hit}
            else {part=try open(id,columns).read();try remember(part,retain:false)}
            if !excluding.contains(id) {
                for path in demand.paths {
                    let data=part.samples[path] ?? []
                    let values=data.suffix(from:data.firstIndex{$0.t>=lower} ?? data.endIndex)
                    count+=values.count
                    guard count<=2_000_000 else {throw DriveFailure("그래프 구간을 줄이세요.")}
                    history[path,default:[]].insert(contentsOf:values,at:0)
                }
            }
            if part.start<=lower {break}
        }
        for path in history.keys {
            if let data=history[path],zip(data,data.dropFirst()).contains(where:{$0.t>$1.t}) {
                history[path]=data.sorted{$0.t<$1.t}
            }
        }
        return history
    }

    private func window(_ current:SegmentSlice,at t:Double,comparison:DriveData?,
                        demand:StreamDemand) throws -> DriveData {
        var pieces=[current]
        // A hole in the recording is not an end-of-route marker. The two
        // nearest available files retain their actual times and gap.
        let neighbors=[ids.last(where:{$0<current.id}),ids.first(where:{$0>current.id})]
        for neighbor in neighbors.compactMap({$0}) {
            if let slice=cache[neighbor],slice.origin==current.origin,slice.demand.covers(demand) {pieces.append(slice)}
        }
        let end=bounds[ids.last!]?.upperBound
        var gap:ClosedRange<Double>?
        if current.complete && t>current.end {
            // A real gap is a stable seek result, not a pending read. Wake at the
            // measured start of the next available segment, not a minute boundary.
            let next=bounds.values.map(\.lowerBound).filter{$0>t}.min()
            gap=current.end.nextUp...max(t,next?.nextDown ?? t)
        }
        let history=try trace(before:current,for:demand,excluding:Set(pieces.map(\.id)))
        let result=try DriveData(plan:self,slices:pieces,focus:current.id,gap:gap,
            durationHint:end ?? Double(ids.last!-ids[0]+1)*60,exact:end != nil,sharing:pool,
            comparison:comparison,mediaFiles:pieces.flatMap {groups[$0.id] ?? []},available:available,history:history)
        pool=result.media
        return result
    }

    nonisolated private static func prime(_ window:DriveData,cameras:[String]) async {
        guard let t=window.media.times.first,t<2 else{return}
        await withTaskGroup(of:Void.self) { tasks in
            for source in Set(cameras) {
                tasks.addTask { _=try? await window.media.pixelBuffer(source,at:t) }
            }
        }
    }

    typealias EarlyWindow = @MainActor @Sendable (DriveData) -> Void

    /// Serve an initial prefix and continue the same stream. Each invocation
    /// checks cancellation between message batches, including during speculation.
    func snapshot(at t:Double,demand:StreamDemand,neighbors:Bool=false,comparison:DriveData?=nil,
                  prime:[String]=[],early:EarlyWindow?=nil) async throws -> DriveData {
        try prepare()
        guard t.isFinite,t>=0 else {throw DriveFailure("주행 시각이 유효하지 않습니다.")}
        let first=ids[0],last=ids.last!
        if logs.isEmpty {
            let target=min(last,first+Int(min(t/60,1e9)))
            if t==0,let early {
                let opening=try DriveData(plan:self,focus:target,durationHint:Double(last-first+1)*60,
                    mediaFiles:groups[target] ?? [],mediaOrigin:first,firstVideoFrameOnly:true)
                await early(opening)
                try Task.checkCancellation()
            }
            let mediaFiles=[target,target+1].flatMap {groups[$0] ?? []}
            // A standalone file may need a compressed-sample reader for
            // compound edits. Never wait for it on the actor's executor.
            let knownEnd=standaloneEnd, currentPool=pool
            let drive=try await MediaWorkers.playback.run {
                try DriveData(plan:self,focus:target,durationHint:knownEnd ?? Double(last-first+(target<last ? 1:0))*60,
                    exact:knownEnd != nil || target>=last,sharing:currentPool,comparison:comparison,mediaFiles:mediaFiles,mediaOrigin:first)
            }
            try Task.checkCancellation()
            if target==last,!drive.media.times.isEmpty {standaloneEnd=drive.duration}
            pool=drive.media
            return drive
        }
        if t == 0, let early, cache[first]?.demand.covers(demand) != true {
            let stream=try open(first,demand)
            let prefix=try stream.read(through:2.5)
            if !prefix.complete {
                try Task.checkCancellation()
                let snapshot=try window(prefix,at:t,comparison:comparison,demand:demand)
                // Decode only the first requested camera samples in parallel
                // with native layout. Warm buffers stay in the leased decoder.
                async let warmed:Void=Self.prime(snapshot,cameras:prime)
                async let delivered:Void=early(snapshot)
                // Let disk I/O and parsing continue while the window commits
                // the first controls. Always deliver the prefix before the tail.
                try remember(stream.read())
                _=await (delivered,warmed)
            } else { try remember(prefix) }
        }
        if origin==nil {
            if t<1 {_ = try read(first,demand)} else {try measure(first)}
        }
        let id=try locate(t,demand:demand)
        let current=try read(id,demand)
        if neighbors || t>=current.end-(demand.model ? Self.modelTail:0.25), let next=ids.first(where:{$0>id}) {
            do {_ = try read(next,demand)} catch is CancellationError {throw CancellationError()}
            catch { /* A missing neighbor cannot invalidate the focused source. */ }
        }
        if t>0 && t<=current.start+(demand.model ? Self.modelHistory:0.25), let previous=ids.last(where:{$0<id}) {
            _ = try? read(previous,demand)
        }
        try Task.checkCancellation()
        return try window(current,at:t,comparison:comparison,demand:demand)
    }

    // A camera exposure can need two seconds of earlier calibration/filters
    // and a later model (500 ms) plus its associated radar message (150 ms).
    nonisolated static let modelHistory=2.5
    nonisolated static let modelTail=0.75

    /// Continue single-frame navigation past the in-memory window. Camera
    /// timing is resolved from a neighboring source rather than a nominal FPS.
    func nextFrame(after time:Double,forward:Bool,loaded:ClosedRange<Int>) async throws -> Double? {
        try prepare()
        let next=forward ? ids.first(where:{$0>loaded.upperBound}):ids.last(where:{$0<loaded.lowerBound})
        guard let id=next else{return nil}
        let data:DriveData
        if logs.isEmpty {
            data=try await snapshot(at:Double(id-ids[0])*60,demand:.timing)
        } else {
            if origin==nil {try measure(ids[0])}
            let piece=try read(id,.timing)
            data=try window(piece,at:piece.start,comparison:nil,demand:.timing)
        }
        return forward ? data.media.times.first(where:{$0>time+0.000001})
                       : data.media.times.last(where:{$0<time-0.000001})
    }

    /// Analysis streams only the selected scalar columns. It has its own reader
    /// and never evicts the decoder or working set of an interactive session.
    func analyze(_ paths:Set<String>,in interval:ClosedRange<Double>) throws -> DriveData {
        try prepare()
        guard !logs.isEmpty else {throw DriveFailure("분석할 로그가 없습니다.")}
        let demand=StreamDemand(paths:paths,browse:false,cameras:false,positions:false)
        if interval.lowerBound<=0.5 {_ = try read(ids.first!,demand)} else {try measure(ids.first!)}
        let start=try locate(max(0,interval.lowerBound-0.5),demand:demand)
        var pieces=[SegmentSlice](), count=0
        for id in ids where id>=start {
            try Task.checkCancellation()
            let piece=try read(id,demand)
            if piece.start>interval.upperBound {break}
            count+=piece.samples.values.reduce(0){$0+$1.count}
            guard count<=4_000_000 else {throw DriveFailure("분석 범위가 너무 큽니다. 더 짧은 구간을 선택하세요.")}
            pieces.append(piece)
            if piece.end>=interval.upperBound {break}
        }
        return try DriveData(plan:self,slices:pieces,focus:start,durationHint:interval.upperBound)
    }
}

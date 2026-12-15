import Foundation
import SQLite3
import CryptoKit
import Observation

struct SamplePoint: Sendable, Equatable { let t,value:Double }
struct GPSPoint: Sendable, Equatable { let t,lat,lon:Double }
struct DriveFailure: LocalizedError {
    let message:String
    init(_ message:String){self.message=message}
    var errorDescription:String? {message}
}

final class ReadIndex {
    var db:OpaquePointer?
    init(_ url:URL) throws {
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil)==SQLITE_OK else {
            sqlite3_close(db); throw DriveFailure("주행 신호를 열 수 없습니다.")
        }
    }
    deinit {sqlite3_close(db)}
    func scan(_ sql:String,_ bindings:[String]=[],row:(OpaquePointer)->Void) throws {
        var ptr:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&ptr,nil)==SQLITE_OK,let ptr else {
            throw DriveFailure(String(cString:sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(ptr) }
        for (i,arg) in bindings.enumerated(){
            sqlite3_bind_text(ptr,Int32(i+1),arg,-1,unsafeBitCast(-1,to:sqlite3_destructor_type.self))
        }
        var count=0
        while true {
            let code=sqlite3_step(ptr)
            if code==SQLITE_DONE {return}
            guard code==SQLITE_ROW else {throw DriveFailure(String(cString:sqlite3_errmsg(db)))}
            if count % 4096 == 0 {try Task.checkCancellation()}
            row(ptr); count+=1
        }
    }
}
func stringColumn(_ row:OpaquePointer,_ index:Int32)->String {
    sqlite3_column_text(row,index).map{String(cString:$0)} ?? ""
}

@Observable final class DriveData: @unchecked Sendable {
    @ObservationIgnored @MainActor lazy var browserSignals=BenchSignal.descriptors(self)
    let plan:RoutePlan
    let indexes:[URL]
    private let windows:[(URL,ClosedRange<Double>)]
    let pendingSignals:Bool
    let activeRange:ClosedRange<Double>?
    let hasLogs:Bool
    let focus:Int?
    let readyTimes:Bool
    let exactEnd:Bool
    let issue:String?
    var sourceURLs:[URL]{plan.files.map(\.url)}
    func prepared(in range:ClosedRange<Double>) async throws ->DriveData {
        let other=try await comparison?.prepared(in:range)
        return try await plan.complete(range:range,comparison:other)
    }
    let paths:[String]
    let gps:[GPSPoint]
    let media:DriveMedia
    var hasCaptureMapping:Bool {media.synchronized && metadata["captureFallback"] == nil}
    let duration:Double
    let metadata:[String:String]
    let units:[String:String]
    let comparison:DriveData?
    let index:URL?
    private(set) var revision=0
    @ObservationIgnored private let lock=NSLock()
    @ObservationIgnored private var pending=Set<String>()
    @ObservationIgnored private var cache=[String:[SamplePoint]]()
    @ObservationIgnored private let queue=DispatchQueue(label:"studio.naru.samples",qos:.userInitiated)
    init(plan:RoutePlan, slices:[SegmentSlice]=[], focus:Int?=nil, durationHint:Double=0,
         exact:Bool=false, sharing:DriveMedia?=nil, comparison:DriveData?=nil,
         mediaFiles:[SourceFile]=[], mediaOrigin:Int=0, issue:String?=nil) throws {
        self.plan=plan;self.focus=focus;self.issue=issue
        self.exactEnd=exact;self.comparison=comparison
        let ordered=slices.sorted{$0.id<$1.id}
        let active=ordered.first{$0.id==focus}
        activeRange=active.map{max(0,$0.start)...max(0,$0.end)}
        hasLogs=mediaFiles.isEmpty && (focus == nil || active != nil)
        index=active?.full == true ? active?.db : nil
        windows=ordered.filter(\.full).map{($0.db,$0.start...$0.end)}
        indexes=windows.map{$0.0}
        readyTimes=focus != nil
        pendingSignals=issue==nil && hasLogs && (focus == nil || active?.full != true)
        var info=[String:String](),fields=[String:String](),positions=[GPSPoint](),frames=[FrameStamp]()
        var count=0
        for slice in ordered {
            try Task.checkCancellation()
            info.merge(slice.info){old,_ in old}
            count+=Int(slice.info["eventCount"] ?? "") ?? 0
            if slice.info["captureFallback"] != nil {info["captureFallback"]="1"}
            if slice.info["incompleteSegments"] != "[]" {info["incompleteSegments"]=slice.info["incompleteSegments"]}
            fields.merge(slice.units){old,_ in old}
            positions+=slice.gps;frames+=slice.frames
        }
        info["eventCount"]=String(count)
        metadata=info;units=fields;paths=fields.keys.sorted();gps=positions.sorted{$0.t<$1.t}
        media=try DriveMedia(files:mediaFiles.isEmpty ? ordered.flatMap(\.files) : mediaFiles,
            frames:frames,sharing:sharing,firstSegment:mediaOrigin,allowEstimates:!mediaFiles.isEmpty)
        duration=max(durationHint,media.duration,ordered.map(\.end).max() ?? 0)
    }
    func model(at time:Double)->[String:[[Double]]] {
        guard !indexes.isEmpty,let ns=Int64(metadata["originNS"] ?? ""),time.isFinite,time>=0,time<=duration,
              time<9e9 else{return [:]}
        let end=ns.addingReportingOverflow(Int64(time*1e9))
        guard !end.overflow else{return [:]}
        var result=[String:[[Double]]]()
        do {
            for (index,span) in windows.reversed() where span.overlaps((time-0.15)...time) {
            let db=try ReadIndex(index)
            try db.scan("SELECT lines FROM geometry WHERE ts BETWEEN ? AND ? ORDER BY ts DESC LIMIT 1",
                        [String(end.partialValue-150_000_000),String(end.partialValue)]){r in
                result=(try? JSONDecoder().decode([String:[[Double]]].self,from:Data(stringColumn(r,0).utf8))) ?? [:]
            }
            if !result.isEmpty {break}
            }
        } catch {return [:]}
        return result
    }
    func unit(_ path:String)->String {
        switch path {
        case "carState.vEgo","carState.vEgoRaw","carState.vEgoCluster":return "m/s"
        case "carState.aEgo":return "m/s²"
        case "carState.steeringAngleDeg":return "°"
        case "carState.steeringRateDeg":return "°/s"
        default:return units[path] ?? ""
        }
    }
    private func fetch(_ path:String,_ range:ClosedRange<Double>,bins:Int?=nil)->[SamplePoint] {
        guard !indexes.isEmpty,range.lowerBound.isFinite,range.upperBound.isFinite else {return []}
        var result=[SamplePoint]()
        var bucket = -1,low:SamplePoint?,high:SamplePoint?,last:SamplePoint?
        func flush(){
            guard let l=low,let h=high else{return}
            if l != h {result += l.t<h.t ? [l,h] : [h,l]} else {result.append(l)}
        }
        do {
            for (index,span) in windows where span.overlaps(range) {
            try Task.checkCancellation()
            let db=try ReadIndex(index)
            try db.scan("SELECT t,value FROM samples WHERE path=? AND t>=? AND t<=? ORDER BY t",[path,String(range.lowerBound),String(range.upperBound)]) {row in
                let point=SamplePoint(t:sqlite3_column_double(row,0),value:sqlite3_column_double(row,1))
                guard point.value.isFinite && point.t.isFinite else {return}
                guard let bins else {result.append(point);return}
                let k=Int((point.t-range.lowerBound)/max(1e-9,range.upperBound-range.lowerBound)*Double(bins))
                if k != bucket || point.t-(last?.t ?? point.t)>0.5 {
                    flush();bucket=k;low=point;high=point
                } else {
                    if point.value < (low?.value ?? .infinity){low=point}
                    if point.value > (high?.value ?? -.infinity){high=point}
                }
                last=point
            }
            }
            flush()
            return result
        } catch {return []}
    }
    func points(_ path:String,in range:ClosedRange<Double>)->[SamplePoint] {fetch(path,range)}
    private func cached(_ key:String,load:@escaping @Sendable ()->[SamplePoint])->[SamplePoint] {
        lock.lock()
        if let value=cache[key]{lock.unlock();return value}
        if !Thread.isMainThread {
            lock.unlock()
            let value=load()
            store(value,key)
            return value
        }
        let inserted=pending.count<32 && pending.insert(key).inserted
        lock.unlock()
        if inserted {
            queue.async { [weak self] in
                guard let self else{return}
                self.store(load(),key)
                DispatchQueue.main.async { self.revision &+= 1 }
            }
        }
        return []
    }
    private func store(_ points:[SamplePoint],_ key:String){
        lock.lock();defer{lock.unlock()}
        pending.remove(key)
        if cache.count>=32, let first=cache.keys.first {cache.removeValue(forKey:first)}
        cache[key]=points
    }
    func series(_ path:String,in range:ClosedRange<Double>,pixels:Int)->[SamplePoint] {
        let bins=max(1,min(8192,pixels))
        return cached("s:\(path):\(range):\(bins)"){self.fetch(path,range,bins:bins)}
    }
    func value(_ path:String,at time:Double)->Double? {
        guard time.isFinite,time>=0,time<=duration else {return nil}
        let start=floor(time/5)*5
        let samples=cached("v:\(path):\(start)"){self.fetch(path,(start-0.5)...(start+5))}
        var a=0,b=samples.count
        while a<b {let m=(a+b)/2; if samples[m].t<=time {a=m+1}else{b=m}}
        guard a>0,time-samples[a-1].t<=0.5 else{return nil}
        return samples[a-1].value
    }
}

enum DriveLoader {
    static func load(_ files:[SourceFile],dbc:URL?=nil,comparison:DriveData?=nil) async throws ->DriveData {
        try await RoutePlan(files,dbc:dbc).complete(range:nil,comparison:comparison)
    }
    static func database(_ file:SourceFile,dbc:URL?,origin:Int64?,timing:Bool) async throws ->URL {
            try Task.checkCancellation()
            let logs=[file]
            let fm=FileManager.default
            var dir=try fm.url(for:.cachesDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("studio.narupilot/Indexes")
            #if DEBUG
            if let override=ProcessInfo.processInfo.environment["NARU_CACHE_DIR"] {dir=URL(fileURLWithPath:override)}
            #endif
            try fm.createDirectory(at:dir,withIntermediateDirectories:true)
            let manifest=try JSONSerialization.data(withJSONObject:logs.map{["path":$0.url.path,"segment":$0.segment] as [String:Any]},options:.sortedKeys)
            var hash=SHA256()
            hash.update(data:Data("segment-1-\(timing)-\(origin ?? -1)".utf8))
            hash.update(data:manifest)
            for url in logs.map(\.url)+[dbc].compactMap({$0}){
                let v=try url.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey])
                hash.update(data:Data("\(v.fileSize ?? -1):\(v.contentModificationDate?.timeIntervalSince1970 ?? 0):\(url.path)".utf8))
            }
            let name=hash.finalize().map{String(format:"%02x",$0)}.joined()
            let final=dir.appendingPathComponent(name+".sqlite")
            if !fm.fileExists(atPath:final.path){
                let scratch=dir.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at:scratch,withIntermediateDirectories:true)
                defer {try? fm.removeItem(at:scratch)}
                let input=scratch.appendingPathComponent("files.json"),out=scratch.appendingPathComponent("out.sqlite")
                try manifest.write(to:input)
                let process=Process()
                process.executableURL=Bundle.main.resourceURL?.appendingPathComponent("naru-decoder")
                var args=[input.path,out.path]
                #if DEBUG
                if let exe=ProcessInfo.processInfo.environment["NARU_DECODER"] {process.executableURL=URL(fileURLWithPath:exe)}
                #endif
                if let dbc {args.append(dbc.path)}
                if timing {args.append("--timing")}
                if let origin {args+=["--origin-ns",String(origin)]}
                process.arguments=args
                let log=scratch.appendingPathComponent("log")
                fm.createFile(atPath:log.path,contents:nil)
                let file=try FileHandle(forWritingTo:log)
                defer {try? file.close()}
                process.standardError=file;process.standardOutput=file
                try process.run()
                do {
                    while process.isRunning {try await Task.sleep(for:.milliseconds(30))}
                    try Task.checkCancellation()
                } catch {
                    if process.isRunning {process.terminate()}
                    process.waitUntilExit();throw error
                }
                guard process.terminationStatus==0 else {
                    let reason=(try? String(contentsOf:log,encoding:.utf8))?.suffix(500) ?? ""
                    throw DriveFailure("주행 신호 읽기 실패 · \(reason)")
                }
                do {try fm.moveItem(at:out,to:final)}
                catch {if !fm.fileExists(atPath:final.path){throw error}}
            }
            return final
    }
}

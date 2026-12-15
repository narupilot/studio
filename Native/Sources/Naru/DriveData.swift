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

private final class ReadIndex {
    var db:OpaquePointer?
    init(_ url:URL) throws {
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READONLY,nil)==SQLITE_OK else {
            sqlite3_close(db); throw DriveFailure("로그 색인을 열 수 없습니다.")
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
private func stringColumn(_ row:OpaquePointer,_ index:Int32)->String {
    sqlite3_column_text(row,index).map{String(cString:$0)} ?? ""
}

@Observable final class DriveData: @unchecked Sendable {
    @ObservationIgnored @MainActor lazy var browserSignals=BenchSignal.descriptors(self)
    let sourceURLs:[URL]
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
    init(index:URL?,files:[SourceFile],comparison:DriveData?=nil) throws {
        self.index=index;self.sourceURLs=files.map(\.url)
        self.comparison=comparison
        var units=[String:String]()
        var fields=[String](),positions=[GPSPoint](),frames=[FrameStamp](),info=[String:String]()
        if let index {
            let reader=try ReadIndex(index)
            try reader.scan("SELECT key,value FROM meta"){info[stringColumn($0,0)]=stringColumn($0,1)}
            try reader.scan("SELECT path,unit FROM signals ORDER BY path"){let name=stringColumn($0,0);fields.append(name);units[name]=stringColumn($0,1)}
            try reader.scan("SELECT t,lat,lon FROM gps ORDER BY t"){ r in
                let p=GPSPoint(t:sqlite3_column_double(r,0),lat:sqlite3_column_double(r,1),lon:sqlite3_column_double(r,2))
                if (-90...90).contains(p.lat) && (-180...180).contains(p.lon){positions.append(p)}
            }
            try reader.scan("SELECT source,segment,ordinal,t,frameID FROM frames ORDER BY t"){r in
                frames.append(FrameStamp(source:stringColumn(r,0),segment:Int(sqlite3_column_int64(r,1)),ordinal:Int(sqlite3_column_int64(r,2)),t:sqlite3_column_double(r,3),frameID:Int(sqlite3_column_int64(r,4))))
            }
        }
        self.units=units;paths=fields; gps=positions;metadata=info
        media=try DriveMedia(files:files,frames:frames)
        duration=max(media.duration,Double(info["duration"] ?? "") ?? 0)
        guard duration.isFinite,duration>0 else {throw DriveFailure("유효한 영상 또는 시간 정보가 없습니다.")}
    }
    func model(at time:Double)->[String:[[Double]]] {
        guard let index,let ns=Int64(metadata["originNS"] ?? ""),time.isFinite,time>=0,time<=duration,
              time<9e9 else{return [:]}
        let end=ns.addingReportingOverflow(Int64(time*1e9))
        guard !end.overflow else{return [:]}
        var result=[String:[[Double]]]()
        do {
            let db=try ReadIndex(index)
            try db.scan("SELECT lines FROM geometry WHERE ts BETWEEN ? AND ? ORDER BY ts DESC LIMIT 1",
                        [String(end.partialValue-150_000_000),String(end.partialValue)]){r in
                result=(try? JSONDecoder().decode([String:[[Double]]].self,from:Data(stringColumn(r,0).utf8))) ?? [:]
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
        guard let index,range.lowerBound.isFinite,range.upperBound.isFinite else {return []}
        var result=[SamplePoint]()
        var bucket = -1,low:SamplePoint?,high:SamplePoint?,last:SamplePoint?
        func flush(){
            guard let l=low,let h=high else{return}
            if l != h {result += l.t<h.t ? [l,h] : [h,l]} else {result.append(l)}
        }
        do {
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
        if cache.count>=96, let first=cache.keys.first {cache.removeValue(forKey:first)}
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
        try Task.checkCancellation()
        let available=files.filter{let n=$0.name.lowercased();return n.contains("rlog") || n.contains("qlog")}
        let logs=Dictionary(grouping:available,by:\.segment).sorted{$0.key<$1.key}.compactMap { _,items in
            items.first{$0.name.lowercased().contains("rlog")} ?? items.first
        }
        var db:URL?
        if !logs.isEmpty {
            let fm=FileManager.default
            let dir=try fm.url(for:.cachesDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("studio.narupilot/Indexes")
            try fm.createDirectory(at:dir,withIntermediateDirectories:true)
            let manifest=try JSONSerialization.data(withJSONObject:logs.map{["path":$0.url.path,"segment":$0.segment] as [String:Any]},options:.sortedKeys)
            var hash=SHA256()
            hash.update(data:Data("index-6".utf8))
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
                process.arguments=args
                let log=scratch.appendingPathComponent("log")
                fm.createFile(atPath:log.path,contents:nil)
                let file=try FileHandle(forWritingTo:log)
                defer {try? file.close()}
                process.standardError=file;process.standardOutput=file
                try process.run()
                do {
                    while process.isRunning {try await Task.sleep(for:.milliseconds(150))}
                    try Task.checkCancellation()
                } catch {
                    if process.isRunning {process.terminate()}
                    process.waitUntilExit();throw error
                }
                guard process.terminationStatus==0 else {
                    let reason=(try? String(contentsOf:log,encoding:.utf8))?.suffix(500) ?? ""
                    throw DriveFailure("로그 색인 실패 · \(reason)")
                }
                do {try fm.moveItem(at:out,to:final)}
                catch {if !fm.fileExists(atPath:final.path){throw error}}
            }
            db=final
        }
        return try DriveData(index:db,files:files,comparison:comparison)
    }
}

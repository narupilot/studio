import Foundation
import SQLite3

/// Immutable, independently disposable segment. SQL t always references the route origin.
struct SegmentSlice:Sendable {
    let id:Int, db:URL, files:[SourceFile], full:Bool
    var info=[String:String](),units=[String:String](),gps=[GPSPoint](),frames=[FrameStamp]()
    var origin:Int64 {Int64(info["originNS"]!)!}
    var start:Double {Double(Int64(info["segmentStartNS"]!)!-origin)/1e9}
    var end:Double {Double(Int64(info["endNS"]!)!-origin)/1e9}
    init(_ file:SourceFile, files:[SourceFile], db:URL, full:Bool) throws {
        id=file.segment;self.files=files;self.db=db;self.full=full
        let reader=try ReadIndex(db)
        try reader.scan("SELECT key,value FROM meta"){info[stringColumn($0,0)]=stringColumn($0,1)}
        guard ["originNS","segmentStartNS","endNS"].allSatisfy({(Int64(info[$0] ?? "") ?? -1)>=0}),
              info["timingOnly"] == (full ? "0":"1") else {throw DriveFailure("시간 정보 오류")}
        try reader.scan("SELECT path,unit FROM signals"){units[stringColumn($0,0)]=stringColumn($0,1)}
        try reader.scan("SELECT t,lat,lon FROM gps ORDER BY t"){r in
            let p=GPSPoint(t:sqlite3_column_double(r,0),lat:sqlite3_column_double(r,1),lon:sqlite3_column_double(r,2))
            if (-90...90).contains(p.lat) && (-180...180).contains(p.lon){gps.append(p)}
        }
        try reader.scan("SELECT source,segment,ordinal,t,frameID FROM frames ORDER BY t"){r in
            frames.append(FrameStamp(source:stringColumn(r,0),segment:Int(sqlite3_column_int64(r,1)),
                ordinal:Int(sqlite3_column_int64(r,2)),t:sqlite3_column_double(r,3),frameID:Int(sqlite3_column_int64(r,4))))
        }
    }
}

actor RoutePlan {
    nonisolated let files:[SourceFile]
    let dbc:URL?
    private var groups=[Int:[SourceFile]]()
    private var logs=[Int:SourceFile]()
    private var ids=[Int]()
    private var cache=[Int:SegmentSlice]()
    private var bounds=[Int:ClosedRange<Double>]()
    private var origin:Int64?
    private var pool:DriveMedia?
    init(_ files:[SourceFile],dbc:URL?=nil){self.files=files;self.dbc=dbc}

    private func prepare() throws {
        guard ids.isEmpty else{return}
        groups=Dictionary(grouping:files,by:\.segment)
        for (id,group) in groups {
            logs[id]=group.first{$0.name.lowercased().contains("rlog")} ?? group.first{$0.name.lowercased().contains("qlog")}
        }
        ids=(logs.isEmpty ? Array(groups.keys):Array(logs.keys)).sorted()
        guard !ids.isEmpty,ids.first!>=0,ids.last!<Int.max/100 else {
            ids.removeAll()
            throw DriveFailure("유효한 주행 구간이 없습니다.")
        }
    }

    private func read(_ id:Int, full:Bool) async throws ->SegmentSlice {
        try Task.checkCancellation()
        if let hit=cache[id],hit.full || !full {return hit}
        guard let file=logs[id] else {throw DriveFailure("구간에 로그가 없습니다.")}
        let base=id==ids.first ? nil : origin
        let db=try await DriveLoader.database(file,dbc:full ? dbc:nil,origin:base,timing:!full)
        try Task.checkCancellation()
        let piece=try SegmentSlice(file,files:groups[id] ?? [],db:db,full:full)
        if id==ids.first {origin=piece.origin}
        guard piece.origin==origin,piece.end>=0,piece.start<=piece.end else {throw DriveFailure("주행 중 기준 시계가 변경되었습니다.")}
        bounds[id]=piece.start...piece.end
        if let active=cache[id],active.full && !full {return active}
        if cache[id]==nil,cache.count>=5,let victim=cache.keys.max(by:{abs($0-id)<abs($1-id)}) {cache.removeValue(forKey:victim)}
        cache[id]=piece
        return piece
    }

    // Segment numbers only guide the first probe. Use measured bounds for actual selection.
    private func locate(_ t:Double) async throws ->Int {
        if let known=bounds.filter({$0.value.contains(t)}).keys.max() {return known}
        let estimate=ids.first!+Int(min(max(0,t/60),1e10))
        var lo=0,hi=ids.count-1
        var i=ids.firstIndex(of:estimate) ?? (lo+hi)/2
        while lo<=hi {
            let id=ids[i]
            if bounds[id]==nil {_ = try await read(id,full:false)}
            guard let r=bounds[id] else {break}
            if r.contains(t){return id}
            if t<r.lowerBound {hi=i-1}else{lo=i+1}
            i=(lo+hi)/2
        }
        return ids[max(0,min(hi,ids.count-1))]
    }

    enum Stage {case timing, signals, prefetch, neighborSignals}
    func snapshot(at time:Double,stage:Stage,comparison:DriveData?=nil) async throws ->DriveData {
        try prepare()
        let first=ids.first!,last=ids.last!
        if logs.isEmpty {
            let target=min(last,first+Int(min(max(time,0)/60,1e10)))
            let mediaFiles=[target,target+1].flatMap{groups[$0] ?? []}
            let drive=try DriveData(plan:self,focus:target,durationHint:Double(last-first+(target<last ? 1:0))*60,exact:target>=last,
                sharing:pool,comparison:comparison,mediaFiles:mediaFiles,mediaOrigin:first)
            pool=drive.media
            return drive
        }
        if origin==nil {_ = try await read(first,full:false)}
        let id=try await locate(time)
        let current=try await read(id,full:stage == .signals || stage == .neighborSignals)
        let next=id+1
        if stage == .prefetch || stage == .neighborSignals {
            if logs[next] != nil {_ = try await read(next,full:stage == .neighborSignals)}
            if bounds[last]==nil {_ = try? await read(last,full:false)}
        }
        try Task.checkCancellation()
        var pieces=[current]
        for neighbor in [id-1,next] {
            if let piece=cache[neighbor] {pieces.append(piece)}
        }
        let hint=bounds[last]?.upperBound ?? Double(last-first+1)*60
        let result=try DriveData(plan:self,slices:pieces,focus:id,durationHint:hint,exact:bounds[last] != nil,
                                 sharing:pool,comparison:comparison)
        pool=result.media
        return result
    }

    /// Explicit analysis/export requests can span the route, independently of the viewport.
    func complete(range:ClosedRange<Double>?,comparison:DriveData?) async throws ->DriveData {
        try prepare()
        if logs.isEmpty {
            return try DriveData(plan:self,focus:ids.first,exact:true,sharing:pool,comparison:comparison,
                                 mediaFiles:files,mediaOrigin:ids.first!)
        }
        if origin==nil {_ = try await read(ids.first!,full:range==nil)}
        var pieces=[SegmentSlice]()
        let start=try await locate(max(0,(range?.lowerBound ?? 0)-0.5))
        for id in ids where id>=start {
            try Task.checkCancellation()
            if let range,id != start,bounds[id]==nil,let end=pieces.last?.end,range.upperBound-end<65 {_ = try await read(id,full:false)}
            if let range,let r=bounds[id],r.lowerBound>range.upperBound+0.5 {break}
            let piece=try await read(id,full:true)
            if let range,piece.start>range.upperBound+0.5 {break}
            pieces.append(piece)
            if let range,piece.end>=range.upperBound+0.5 {break}
        }
        return try DriveData(plan:self,slices:pieces,focus:start,exact:true,sharing:pool,comparison:comparison)
    }
}

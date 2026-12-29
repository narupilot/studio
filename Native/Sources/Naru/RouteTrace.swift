import Foundation
import Observation

/// Display snapshots only. A measured geographic trace and local travel
/// legs deliberately cannot be stitched into a single map or source signal.
struct RouteTrace: Sendable {
    let measured:GPSProjection
    let legs:[GPSProjection]
    let read,total:Int
    let incomplete:Int
    let problem:String?

    init(_ primary:[TracePiece],other:[TracePiece]=[],read:Int,total:Int,failures:Int=0,problem:String?=nil) {
        measured=GPSProjection(primary:TracePiece.fixes(primary),comparison:TracePiece.fixes(other))
        legs=TracePiece.legs(primary).map {GPSProjection(local:$0)}
        self.read=read;self.total=total
        incomplete=failures+primary.filter(\.incomplete).count+other.filter(\.incomplete).count
        self.problem=problem
    }

    var hasGPS:Bool {!measured.primary.isEmpty}
    func leg(at t:Double) -> GPSProjection? {
        guard !legs.isEmpty else {return nil}
        var lo=0,hi=legs.count
        while lo<hi {
            let m=(lo+hi)/2
            if (legs[m].primary.last?.t ?? 0)<t {lo=m+1} else {hi=m}
        }
        if lo==0 {return legs.first}
        if lo==legs.count {return legs.last}
        let left=t-(legs[lo-1].primary.last?.t ?? 0)
        let right=(legs[lo].primary.first?.t ?? 0)-t
        return left<right ? legs[lo-1]:legs[lo]
    }
}

struct TraceReader:Sendable {
    let seed:DriveData

    /// Scan only the position and pose channels. Reuse complete interactive
    /// windows, respect the shared epoch, and never keep their camera buffers.
    func scan(focus:@Sendable () async -> SegmentSlice? = {nil},
              publish:@Sendable (RouteTrace) async -> Void) async throws {
        let drives=[seed,seed.comparison].compactMap{$0}
        let logs=drives.map {Dictionary(grouping:$0.plan.files,by:\.segment).compactMapValues(CatalogDisk.preferredLog)}
        let total=logs.reduce(0){$0+$1.count}
        guard total>0 else {throw DriveFailure("카메라만 있는 주행입니다. 경로를 보려면 주행 로그도 가져오세요.")}
        var pieces=[[Int:TracePiece](),[Int:TracePiece]()]
        var read=0,failures=0,cost=0
        var issue:String?
        var delivery=ContinuousClock.now
        let demand=StreamDemand.routeTrace
        func snapshot() -> RouteTrace {
            RouteTrace(pieces[0].values.sorted{$0.segment<$1.segment},
                other:pieces[1].values.sorted{$0.segment<$1.segment},
                read:read,total:total,failures:failures,problem:issue)
        }
        for (side,drive) in drives.enumerated() {
            guard let origin=drive.slices.first?.origin else {
                let skipped=logs[side].count
                if skipped>0 {
                    failures+=skipped;read+=skipped
                    issue=side==0 ? "경로를 계산할 기준 시각이 없습니다.":"비교 주행의 기준 시각이 없습니다."
                    await publish(snapshot())
                }
                continue
            }
            let files=logs[side]
            let center=drive.focus ?? 0
            var remaining=Set(files.keys)
            let order=files.keys.sorted {
                let a=abs($0-center),b=abs($1-center)
                return a==b ? $0>$1:a<b
            }
            var cursor=0
            while !remaining.isEmpty {
                try Task.checkCancellation()
                let front=side==0 ? await focus():nil
                let id:Int
                if let front,remaining.contains(front.id),front.origin==origin {id=front.id}
                else {
                    while cursor<order.count && !remaining.contains(order[cursor]) {cursor+=1}
                    guard cursor<order.count else {break}
                    id=order[cursor]
                }
                remaining.remove(id)
                guard let file=files[id] else {continue}
                do {
                    let piece:TracePiece
                    if let current=front?.id==id ? front : drive.slices.first(where:{$0.id==id}),
                       current.complete,current.origin==origin,current.demand.positions {
                        piece=TracePiece(current)
                    } else {
                        piece=try TracePiece(LogStream(file:file,origin:origin,demand:demand,dbc:nil).read())
                    }
                    cost+=piece.gps.count+piece.travel.count
                    guard cost<=1_000_000 else {
                        issue="경로 표시 한도에 도달했습니다. 읽은 범위만 표시합니다."
                        await publish(snapshot())
                        return
                    }
                    pieces[side][id]=piece
                } catch is CancellationError {throw CancellationError()}
                catch {failures+=1;issue=error.localizedDescription}
                read+=1
                try Task.checkCancellation()
                if read==total || read==1 || (side==0 && remaining.isEmpty) || delivery.duration(to:.now) > .milliseconds(400) {
                    await publish(snapshot())
                    delivery = .now
                }
                await Task.yield()
            }
        }
        if read==0 {throw DriveFailure("경로를 계산할 기준 시각이 없습니다.")}
    }
}

/// A map spans a route even when the linked charts cover a few seconds.
/// Panning a chart must not discard a trace or restart its background read.
@MainActor @Observable final class RouteTraceStore {
    private(set) var value:RouteTrace?
    private(set) var busy=false
    private(set) var failure:String?
    @ObservationIgnored private var task:Task<Void,Never>?
    @ObservationIgnored private var generation=UUID()
    @ObservationIgnored private weak var plan:RoutePlan?
    @ObservationIgnored private weak var other:RoutePlan?
    @ObservationIgnored private var focus:SegmentSlice?
    @ObservationIgnored var received:((RoutePlan,Bool,Bool)->Void)?
    deinit {task?.cancel()}

    func reset() {
        generation=UUID();task?.cancel();task=nil
        plan=nil;other=nil;focus=nil;value=nil;failure=nil;busy=false
    }

    func prioritize(_ data:DriveData) {
        guard busy,plan === data.plan,!data.partial else {return}
        focus=data.slices.first{$0.id==data.focus}
    }

    func request(_ seed:DriveData,force:Bool=false) {
        guard seed.readyTimes,!seed.partial else {return}
        let same=plan === seed.plan && other === seed.comparison?.plan
        if same && !force {prioritize(seed);return}
        reset()
        plan=seed.plan;other=seed.comparison?.plan
        failure=nil;busy=true;prioritize(seed)
        let key=UUID()
        generation=key
        task=Task.detached(priority:.utility) { [weak self] in
            do {
                try await TraceReader(seed:seed).scan(focus:{ [weak self] in await self?.focus }) { [weak self] snapshot in
                    guard !Task.isCancelled else {return}
                    await self?.accept(snapshot,key:key)
                }
                await self?.finish(nil,key:key)
            } catch is CancellationError {return}
            catch {await self?.finish(error.localizedDescription,key:key)}
        }
    }
    private func accept(_ trace:RouteTrace,key:UUID) {
        guard generation==key,!Task.isCancelled else {return}
        let firstFix=trace.hasGPS && value?.hasGPS != true
        value=trace
        if let plan,firstFix {received?(plan,true,false)}
    }
    private func finish(_ problem:String?,key:UUID) {
        guard generation==key,!Task.isCancelled else {return}
        task=nil;busy=false;focus=nil;failure=problem
        if let plan,let value,problem==nil,value.read==value.total,value.incomplete==0 {
            received?(plan,value.hasGPS,true)
        }
    }
}

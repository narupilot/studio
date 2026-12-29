import Foundation
import Observation

/// Presentation only. Numerical analysis and Studio always pull original samples
/// independently. A viewport pass cannot evict the interactive working set.
struct OverviewSelection: Equatable, Sendable {
    var paths=Set<String>()
    var positions=false
    var cameras=false
    // Only piggyback camera timing on a requested viewport scan. A video
    // panel by itself must never start a full route read.
    var visibleCamera=false
    var empty:Bool {paths.isEmpty && !positions && !cameras}
}

struct OverviewDetail: Sendable {
    let bins: Int
    let coverage: [String: [ClosedRange<Double>]]
    let showsCoverage: Bool
    let cost: Int
}

@Observable @MainActor final class RouteOverview {
    private(set) var primary:DriveData?
    private(set) var secondary:DriveData?
    private(set) var busy=false
    private(set) var problem:String?
    @ObservationIgnored private var pending:Task<Void,Never>?
    @ObservationIgnored private var key:Key?
    private struct Key:Equatable {
        let plan:ObjectIdentifier
        let other:ObjectIdentifier?
        let selection:OverviewSelection
        let viewport:ClosedRange<Double>
    }
    deinit {pending?.cancel()}

    func reset(){
        pending?.cancel();pending=nil;key=nil
        primary=nil;secondary=nil;busy=false;problem=nil
    }
    func request(_ selection:OverviewSelection,at viewport:ClosedRange<Double>,seed:DriveData) {
        guard !selection.empty else { reset(); return }
        guard seed.readyTimes, !seed.partial, seed.hasLogs else {
            if key?.plan != ObjectIdentifier(seed.plan) { reset() }
            return
        }
        let new=Key(plan:ObjectIdentifier(seed.plan),other:seed.comparison.map{ObjectIdentifier($0.plan)},
                    selection:selection,viewport:viewport)
        guard key != new || problem != nil else{return}
        if key?.plan != new.plan { primary=nil; secondary=nil }
        if key?.other != new.other { secondary=nil }
        let prior = primary, otherPrior = secondary
        pending?.cancel()
        key=new
        problem=nil
        busy=true
        pending=Task.detached(priority:.utility){ [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(100))
                for data in [seed,seed.comparison].compactMap({$0}) {
                    let secondary=data !== seed
                    let reader=OverviewReader(data,selection:selection,viewport:viewport,
                                              previous:secondary ? otherPrior : prior)
                    try await reader.scan { [weak self] summary in
                        guard !Task.isCancelled else{return}
                        await self?.publish(summary,other:secondary,for:new)
                    }
                }
                await self?.complete(nil,for:new)
            } catch is CancellationError {return}
            catch {await self?.complete(error.localizedDescription,for:new)}
        }
    }
    func retry(seed:DriveData) {
        guard let key, key.plan==ObjectIdentifier(seed.plan),problem != nil else {return}
        request(key.selection,at:key.viewport,seed:seed)
    }
    private func publish(_ summary:DriveData,other:Bool,for expected:Key) {
        guard key==expected,!Task.isCancelled else{return}
        if other {secondary=summary} else {primary=summary}
    }
    private func complete(_ error:String?,for expected:Key) {
        guard key==expected,!Task.isCancelled else{return}
        busy=false;problem=error;pending=nil
    }
}

struct OverviewReader:Sendable {
    let seed:DriveData
    let selection:OverviewSelection
    let viewport:ClosedRange<Double>
    let previous: DriveData?
    init(_ seed:DriveData,selection:OverviewSelection,viewport:ClosedRange<Double>,previous:DriveData?=nil) {
        self.seed=seed;self.selection=selection;self.viewport=viewport
        self.previous = previous?.plan === seed.plan ? previous : nil
    }

    func scan(publish:@Sendable (DriveData) async -> Void) async throws {
        guard let origin=seed.slices.first?.origin else{return}
        let files=Dictionary(grouping:seed.plan.files,by:\.segment)
        let logs = files.compactMapValues(CatalogDisk.preferredLog)
        guard logs.count>1,let first=logs.keys.min(),let last=logs.keys.max() else{return}
        let range=viewport
        let timing = selection.cameras || selection.visibleCamera
        let demand=StreamDemand(paths:selection.paths,browse:false,cameras:timing,positions:selection.positions)
        let dbc=try demand.busPaths.isEmpty ? nil : seed.plan.dbcURL.map{try DBC(url:$0)}
        // Actual first/last mono time, never minute arithmetic, selects the viewport.
        let resolver=RoutePlan(seed.plan.files)
        let span:ClosedRange<Int>
        if selection.positions || (range.lowerBound==0 && range.upperBound>=seed.duration-0.001) {
            span=first...last
        } else {
            span=try await resolver.visibleSegments(range,origin:origin)
        }
        let focus=seed.focus ?? first
        let order=logs.keys.filter(span.contains).sorted{
            let a=abs($0-focus),b=abs($1-focus)
            return a==b ? $0>$1 : a<b
        }
        let bins=max(4,min(4096,6144/max(1,order.count)))
        // Carry over already drawn intervals. A scan replaces exactly one
        // segment at a time. Rebuilding from an empty array on every pan used
        // to erase the part behind the playhead as soon as the next tile arrived.
        var parts = [Int: SegmentSlice]()
        var pointCount = 0
        let budget = 1_000_000
        var pruned = false
        if let previous {
            for part in previous.slices where span.contains(part.id) && part.origin == origin {
                guard let detail = part.overview else { continue }
                // Removing a signal must not reread hours of compressed logs.
                // A subset is immediately available at the original precision.
                if part.demand.covers(demand), part.demand != demand || selection.cameras != detail.showsCoverage {
                    let kept=part.samples.filter {selection.paths.contains($0.key)}
                    let fixes=selection.positions ? part.gps:[]
                    let cost=kept.values.reduce(fixes.count){$0+$1.count}
                    let updated=OverviewDetail(bins:detail.bins,coverage:timing ? detail.coverage:[:],
                                                showsCoverage:selection.cameras,cost:cost)
                    parts[part.id]=SegmentSlice(id:part.id,demand:demand,origin:origin,startNS:part.startNS,endNS:part.endNS,
                        complete:true,info:part.info,units:part.units.filter{selection.paths.contains($0.key)},samples:kept,
                        captures:[],gps:fixes,packets:[],models:[],overview:updated)
                    pointCount += cost
                    pruned = true
                } else {
                    parts[part.id] = part
                    pointCount += detail.cost
                }
            }
        }
        func snapshot() throws -> DriveData {
            let slices = parts.values.sorted { $0.id < $1.id }
            var coverage = [String: [ClosedRange<Double>]]()
            if selection.cameras {
                for part in slices {
                    for (name, ranges) in part.overview?.coverage ?? [:] { coverage[name,default:[]] += ranges }
                }
            }
            return try DriveData(plan:seed.plan,slices:slices,focus:focus,durationHint:seed.duration,
                                 overviewCoverage:coverage)
        }

        // During a scan, keep all intersecting prior traces, including ones
        // that are about to be refined or have a newly requested companion.
        var lastDelivery = ContinuousClock.now
        var failure: Error?
        var changed = false
        let work = order.filter { id in
            guard let part = parts[id], let detail = part.overview else { return true }
            return detail.bins < bins || part.demand != demand ||
                selection.cameras != detail.showsCoverage
        }
        if work.isEmpty, !pruned, previous?.slices.count == parts.count { return }
        for id in work {
            try Task.checkCancellation()
            guard let file=logs[id] else { continue }
            do {
                let piece: SegmentSlice
                if let local=seed.slices.first(where:{$0.id==id && $0.complete && $0.demand.covers(demand)}) {
                    piece=local
                } else {
                    piece=try LogStream(file:file,origin:origin,demand:demand,dbc:dbc).read()
                }
                try Task.checkCancellation()
                if timing, let sources = files[id] {
                    seed.plan.cameraWindows.observe(piece, files: sources, sharing: seed.media)
                }
                var reduced=[String:[SamplePoint]]()
                var cost=0
                for (key,column) in piece.samples where selection.paths.contains(key) {
                    let data=column[...]
                    if let a=data.first?.t,let b=data.last?.t,a<=b {
                        let target = max(1,Int(Double(bins)*min(1,max(0.01,(b-a)/60))))
                        let points=DriveData.reduce(data,in:a...b,pixels:target)
                        cost+=points.count
                        reduced[key]=points
                    }
                }
                let fixes=selection.positions ? piece.gps:[]
                cost+=fixes.count
                let total=pointCount - (parts[id]?.overview?.cost ?? 0) + cost
                if total > budget {
                    failure=DriveFailure("표시할 신호 또는 시간 범위를 줄이세요.")
                    break
                }
                var coverage = [String:[ClosedRange<Double>]]()
                if timing {
                    let actual=Set(files[id]?.compactMap{mediaSource($0.name)} ?? [])
                    for (camera,stamps) in Dictionary(grouping:piece.captures,by:\.camera) {
                        let source=Capture.names[camera]
                        guard actual.contains(source) else{continue}
                        let times=stamps.filter{$0.sof>0 && $0.segment==id}.map{$0.stamp(origin:origin).t}.sorted()
                        coverage[source]=DriveMedia.intervals(times)
                    }
                }
                pointCount=total
                parts[id]=SegmentSlice(id:id,demand:demand,origin:origin,startNS:piece.startNS,endNS:piece.endNS,
                    complete:true,info:piece.info,units:piece.units.filter{selection.paths.contains($0.key)},samples:reduced,
                    captures:[],gps:fixes,packets:[],models:[],
                    overview:OverviewDetail(bins:bins,coverage:coverage,showsCoverage:selection.cameras,cost:cost))
                changed = true
            } catch is CancellationError { throw CancellationError() }
            catch { failure=error }
            try Task.checkCancellation()
            if changed && lastDelivery.duration(to:.now) > .milliseconds(250) {
                await publish(try snapshot())
                lastDelivery = .now
                changed = false
            }
            await Task.yield()
        }
        if changed || work.isEmpty { await publish(try snapshot()) }
        if let failure { throw failure }
    }
}

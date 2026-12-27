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
        guard !selection.empty,seed.hasLogs,seed.readyTimes else{reset();return}
        let new=Key(plan:ObjectIdentifier(seed.plan),other:seed.comparison.map{ObjectIdentifier($0.plan)},
                    selection:selection,viewport:viewport)
        guard key != new else{return}
        if key?.plan != new.plan || key?.selection != selection { primary=nil;secondary=nil }
        pending?.cancel()
        key=new
        problem=nil
        busy=true
        pending=Task.detached(priority:.utility){ [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(100))
                for data in [seed,seed.comparison].compactMap({$0}) {
                    let secondary=data !== seed
                    let reader=OverviewReader(data,selection:selection,viewport:viewport)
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
    init(_ seed:DriveData,selection:OverviewSelection,viewport:ClosedRange<Double>) {
        self.seed=seed;self.selection=selection;self.viewport=viewport
    }

    func scan(publish:@Sendable (DriveData) async -> Void) async throws {
        guard let origin=seed.slices.first?.origin else{return}
        let files=Dictionary(grouping:seed.plan.files,by:\.segment)
        let logs=files.compactMapValues { group in
            group.first{$0.name.lowercased().contains("rlog")} ?? group.first{$0.name.lowercased().contains("qlog")}
        }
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
        let order=logs.keys.filter(span.contains).sorted{abs($0-focus)<abs($1-focus)}
        let bins=max(4,min(4096,6144/max(1,order.count)))
        var parts=[SegmentSlice](),coverage=[String:[ClosedRange<Double>]]()
        var lastDelivery=ContinuousClock.now
        var failure:Error?
        var pointCount=0
        for (index,id) in order.enumerated() {
            try Task.checkCancellation()
            guard let file=logs[id] else{continue}
            do {
                let piece:SegmentSlice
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
                for (key,column) in piece.samples where selection.paths.contains(key) {
                    let data=column[...]
                    if let a=data.first?.t,let b=data.last?.t,a<=b {
                        let target = max(1,Int(Double(bins)*min(1,max(0.01,(b-a)/60))))
                        reduced[key]=DriveData.reduce(data,in:a...b,pixels:target)
                        pointCount+=reduced[key]!.count
                    }
                }
                let fixes=selection.positions ? piece.gps:[]
                pointCount+=fixes.count
                guard pointCount<1_000_000 else{throw DriveFailure("표시할 신호 또는 시간 범위를 줄이세요.")}
                if selection.cameras {
                    let actual=Set(files[id]?.compactMap{mediaSource($0.name)} ?? [])
                    for (camera,stamps) in Dictionary(grouping:piece.captures,by:\.camera) {
                        let source=Capture.names[camera]
                        guard actual.contains(source) else{continue}
                        let times=stamps.filter{$0.sof>0 && $0.segment==id}.map{$0.stamp(origin:origin).t}.sorted()
                        coverage[source,default:[]]+=DriveMedia.intervals(times)
                    }
                }
                parts.append(SegmentSlice(id:id,demand:demand,origin:origin,startNS:piece.startNS,endNS:piece.endNS,
                    complete:true,info:piece.info,units:[:],samples:reduced,captures:[],gps:fixes,packets:[],models:[]))
            } catch is CancellationError {throw CancellationError()}
            catch {failure=error}
            try Task.checkCancellation()
            if index==order.count-1 || lastDelivery.duration(to:.now) > .milliseconds(330) {
                let view=try DriveData(plan:seed.plan,slices:parts,focus:focus,durationHint:seed.duration,
                                       overviewCoverage:coverage)
                await publish(view)
                lastDelivery = .now
            }
            if pointCount>=1_000_000 {break}
            await Task.yield()
        }
        if let failure {throw failure}
    }
}

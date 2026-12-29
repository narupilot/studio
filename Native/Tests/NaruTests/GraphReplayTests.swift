import Foundation
import Testing
@testable import Naru

// Opt-in original RLOGs for all 16 segments of the public replay.
// Keep only the most recent presentation and check each progressive update.
struct GraphReplayTests {
    private actor Capture {
        var latest:DriveData?
        var updates=0
        var disappeared=false
        func consume(_ view:DriveData) {
            if let last=latest {
                let now=Set(view.slices.map(\.id))
                if !now.isSuperset(of:last.slices.map(\.id)) {disappeared=true}
                if last.slices.contains(where:{$0.id==0}) && view.points("carState.vEgo",in:2...4).isEmpty {
                    disappeared=true
                }
            }
            latest=view;updates+=1
        }
    }

    @Test(.enabled(if:ProcessInfo.processInfo.environment["NARU_GRAPH_REPLAY"] != nil))
    func progressiveOverviewRetainsVisibleIntervals() async throws {
        let root=URL(fileURLWithPath:try #require(ProcessInfo.processInfo.environment["NARU_GRAPH_REPLAY"]))
        let files=(0...15).map { n in
            SourceFile(url:root.appendingPathComponent("0000010a--a51155e496--\(n)/rlog.zst"),segment:n,name:"rlog.zst")
        }
        let plan=RoutePlan(files)
        let paths:Set<String>=["carState.vEgo","carState.vEgoRaw","carState.steeringAngleDeg"]
        let seed=try await plan.snapshot(at:0,demand:StreamDemand(paths:paths))
        let end=try #require(try await plan.extent())
        #expect(end>924 && end<926)
        let readsBeforeOverview=await plan.reads // Cold extent also reads the last log.
        let all=Capture()
        let request=OverviewSelection(paths:paths)
        let started=ContinuousClock.now
        try await OverviewReader(seed,selection:request,viewport:0...end).scan { await all.consume($0) }
        let summary=try #require(await all.latest)
        let gone=await all.disappeared
        #expect(!gone)
        #expect(summary.slices.count==16 && seed.sliceCount==1)
        #expect(await plan.reads==readsBeforeOverview)
        let series=summary.series("carState.vEgo",in:0...end,pixels:830)
        #expect(series.count>1000)
        #expect(series.first?.t==seed.points("carState.vEgo",in:0...60).first?.t)
        for part in summary.slices {
            #expect(part.overview != nil)
            for path in paths {#expect(part.samples[path]?.isEmpty==false)}
        }
        let elapsed=started.duration(to:.now)
        print("GRAPH replay seconds",end,"updates",await all.updates,"elapsed",elapsed,
              "samples",series.count,"breaks",series.filter(\.startsRun).count)
        let detail=Capture()
        try await OverviewReader(seed,selection:request,viewport:52...67,previous:summary)
            .scan{await detail.consume($0)}
        let zoomed=try #require(await detail.latest)
        let original=try await RoutePlan(files).analyze(paths,in:52...67)
        for path in paths {
            let a=original.points(path,in:52...67).map(\.value)
            let b=zoomed.series(path,in:52...67,pixels:950).map(\.value)
            #expect(a.min()==b.min() && a.max()==b.max())
        }
        let reduced=Capture()
        let before=ContinuousClock.now
        try await OverviewReader(seed,selection:OverviewSelection(paths:["carState.vEgo"]),
                                 viewport:0...end,previous:summary).scan {await reduced.consume($0)}
        let remaining=try #require(await reduced.latest)
        #expect(remaining.series("carState.vEgo",in:0...end,pixels:830)==series)
        print("GRAPH remove",before.duration(to:.now),"segments",remaining.slices.count)
    }
}

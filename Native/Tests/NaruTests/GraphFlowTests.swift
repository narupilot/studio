import Foundation
import Testing
@testable import Naru

@Suite @MainActor struct GraphFlowTests {
    @Test func graphRoutesUnitsAndKeepsAnEmptyPanelEditable() throws {
        let fields = [
            BenchSignal(path: "speed", title: "Speed", unit: "m/s", group: "test"),
            BenchSignal(path: "target", title: "Target", unit: "m/s", group: "test"),
            BenchSignal(path: "angle", title: "Angle", unit: "°", group: "test"),
            BenchSignal(path: "accel", title: "Acceleration", unit: "m/s²", group: "test")
        ]
        let directory = SignalDirectory(fields)
        let model = BenchModel()
        model.preset(2)
        let first = try #require(model.root.ids.first)
        model.panels[first]?.paths = []
        let originalCount = model.panels.count

        model.addSignal("speed", to: first, directory: directory)
        model.addSignal("target", to: first, directory: directory)
        model.addSignal("angle", to: first, directory: directory)
        #expect(model.panels[first]?.paths == ["speed", "target", "angle"])
        #expect(model.panels.count == originalCount)

        model.addSignal("accel", to: first, directory: directory)
        let split = try #require(model.selected)
        #expect(split != first)
        #expect(model.panels[split]?.paths == ["accel"])
        #expect(model.panels[split]?.kind == .graph)
        #expect(model.panels.count == originalCount + 1)
        #expect(model.root.ids.contains(split))

        for path in ["speed", "target", "angle"] { model.removeSignal(path, from: first) }
        #expect(model.panels[first]?.kind == .graph)
        #expect(model.panels[first]?.paths == [])
        model.addSignal("speed", to: first, directory: directory)
        #expect(model.panels[first]?.paths == ["speed"])
        model.addSignal("speed", to: first, directory: directory)
        #expect(model.panels[first]?.paths == ["speed"])
    }

    @Test func linkedViewportFollowsPlaybackAndSeekUntilPanned() {
        let clock = RouteClock()
        clock.reset(480)
        clock.viewport = 0...60
        #expect(clock.followPlayhead)
        clock.toggle()
        defer { clock.pause() }
        clock.advanceFrame(elapsed: 55)
        #expect(clock.time == 55)
        #expect(clock.viewport.contains(clock.time))
        #expect(clock.viewport.lowerBound > 0)
        let afterPlayback = clock.viewport
        clock.seek(180)
        #expect(clock.viewport != afterPlayback)
        #expect(clock.viewport.contains(180))
        clock.pause()
        clock.pan(-20)
        #expect(!clock.followPlayhead)
        let panned = clock.viewport
        clock.seek(300)
        #expect(clock.viewport == panned)
        clock.followPlayhead = true
        #expect(clock.viewport.contains(300))
        #expect(clock.viewport != panned)
    }

    private func fixture(_ segment: Int) -> SourceFile {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/\(segment).zst")
        return SourceFile(url: url, segment: segment, name: "rlog.zst")
    }

    @Test func pausedSessionPrefetchesAdjacentSegmentWithoutMoving() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<5 {
            let folder = root.appendingPathComponent("trip--\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fixture(index).url, to: folder.appendingPathComponent("rlog.zst"))
        }
        let catalog = CatalogModel(live: true, storageURL: root.appendingPathComponent("store"))
        let ids = try await catalog.ingest(root, copy: false)
        try #require(ids.count == 1)
        let session = Session(catalog: catalog)
        session.open(ids)
        defer { session.space = .library }
        await session.preparation?.value
        let initial = try #require(session.clock.drive)
        let time = session.clock.time
        let viewport = session.clock.viewport
        #expect(!session.clock.playing)
        #expect(initial.focus == 0)
        let prefetch = try #require(session.idlePrefetch)
        await prefetch.value
        let warmed = try #require(session.clock.drive)
        #expect(warmed.plan === initial.plan)
        #expect(warmed.focus == initial.focus)
        #expect(warmed.slices.contains { $0.id == 1 })
        #expect(session.clock.time == time)
        #expect(session.clock.viewport == viewport)
        #expect(session.clock.panelError == nil)
    }

    @Test func pausedScrubDoesNotRelocateViewportUnderPointer() {
        let clock=RouteClock()
        clock.reset(90)
        clock.viewport=10...20
        clock.seek(19.99)
        #expect(clock.viewport==10...20)
        clock.seek(25)
        #expect(clock.viewport.contains(25))
        #expect(abs(clock.viewport.upperBound-clock.viewport.lowerBound-10)<1e-10)
    }

    @Test func nonConsecutiveSourceNumbersKeepGapAndPrefetch() async throws {
        let plan=RoutePlan([fixture(0),fixture(2),fixture(4)])
        let view=try await plan.snapshot(at:0.02,demand:.playback,neighbors:true)
        #expect(view.focus==0 && view.slices.map(\.id)==[0,2])
        #expect(view.value("carState.vEgo",at:61)==nil)
        #expect(view.value("carState.vEgo",at:120.021)==14)
        let gap=try await plan.snapshot(at:60,demand:.playback)
        #expect(gap.gap?.contains(60)==true && gap.gap?.contains(120.001)==false)
        let next=try await plan.snapshot(at:120.021,demand:.playback,neighbors:true)
        #expect(next.focus==2 && next.slices.map(\.id)==[0,2,4])
    }

    @Test func removalKeepsExistingTilesEvenWhenOriginalGoesOffline() async throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:folder)}
        let files=try (0...2).map { index in
            let url=folder.appendingPathComponent("\(index).zst")
            try FileManager.default.copyItem(at:fixture(index).url,to:url)
            return SourceFile(url:url,segment:index,name:"rlog.zst")
        }
        let plan=RoutePlan(files)
        let seed=try await plan.snapshot(at:0.1,demand:.playback)
        let view=RouteOverview()
        var wanted=OverviewSelection(paths:["carState.vEgo","carState.aEgo"])
        func waitForReader() async throws {
            let deadline=ContinuousClock.now.advanced(by:.seconds(6))
            while view.busy && ContinuousClock.now<deadline {try await Task.sleep(for:.milliseconds(10))}
            try #require(!view.busy)
        }
        view.request(wanted,at:0...180,seed:seed)
        try await waitForReader()
        let first=try #require(view.primary)
        #expect(first.slices.map(\.id)==[0,1,2])
        let original=first.points("carState.vEgo",in:0...180)
        #expect(original.count==15)
        // Remove only a disposable copy. Access to the original data is not
        // required when removing a previously materialized graph column.
        try FileManager.default.removeItem(at:files[1].url)
        wanted.paths.remove("carState.aEgo")
        view.request(wanted,at:0...180,seed:seed)
        #expect(view.primary === first)
        try await waitForReader()
        #expect(view.problem==nil)
        #expect(view.primary?.points("carState.vEgo",in:0...180)==original)
        #expect(view.primary?.points("carState.aEgo",in:0...180).isEmpty==true)
        #expect(view.primary?.series("carState.vEgo",in:0...180,pixels:10).filter(\.startsRun).count==2)
        wanted.paths.insert("carState.cruiseState.speed")
        view.request(wanted,at:0...180,seed:seed)
        try await waitForReader()
        #expect(view.problem != nil)
        #expect(view.primary?.points("carState.vEgo",in:0...180)==original)
        try FileManager.default.copyItem(at:fixture(1).url,to:files[1].url)
        view.retry(seed:seed)
        try await waitForReader()
        #expect(view.problem==nil)
        #expect(view.primary?.value("carState.cruiseState.speed",at:60.02) != nil)
    }

    @Test func narrowOverviewPreservesOriginalPlaybackWindow() async throws {
        let plan = RoutePlan((0..<5).map(fixture))
        let seed = try await plan.snapshot(at: 0, demand: .playback)
        actor Output {
            var latest: DriveData?
            func publish(_ data: DriveData) { latest = data }
        }
        let output = Output()
        try await OverviewReader(seed, selection: OverviewSelection(paths: ["carState.vEgo"]), viewport: 120...181)
            .scan { data in await output.publish(data) }
        let latest = await output.latest
        let overview = try #require(latest)
        #expect(overview.points("carState.vEgo", in: 120...181).contains { $0.value == 14 })
        #expect(seed.focus == 0 && seed.sliceCount == 1)
        #expect(seed.value("carState.vEgo", at: 0.021) == 2)
    }
}

import Foundation
import Testing
@testable import Naru

struct StreamTests {
    private func file(_ n:Int=0,as name:String?=nil) -> SourceFile {
        let path=name ?? "\(n).zst"
        return SourceFile(url:Bundle.module.resourceURL!.appendingPathComponent("Fixtures/"+path),segment:n,
                          name:path.hasSuffix("bz2") ? "qlog.bz2":"rlog.zst")
    }

    @Test(arguments:["0.zst","qlog.bz2","raw"])
    func pullOriginal(_ name:String) throws {
        let demand=StreamDemand(paths:["carState.vEgo","carState.brakePressed","carState.cruiseState.speed"],packets:true)
        let part=try LogStream(file:file(as:name),origin:nil,demand:demand,dbc:nil).read()
        #expect(part.complete && part.info["eventCount"]=="9")
        #expect(part.startNS==10_000_000_000 && part.endNS==11_000_000_000)
        #expect(part.samples["carState.vEgo"]?.map(\.value)==[0,1,2,4,5])
        #expect(part.samples["carState.brakePressed"]?.map(\.value)==[0,0,0,1,0])
        #expect(part.samples["carState.cruiseState.speed"]?.first?.value==17.5)
        #expect(part.samples["carState.aEgo"]==nil)
        #expect(part.units["carState.aEgo"] != nil)
        let first=try #require(part.captures.first)
        #expect(first.frameID==101 && first.ordinal==0 && first.segment==0)
        #expect(first.published==10_051_000_000 && first.sof==10_028_000_000 && first.eof==10_031_000_000)
        #expect(abs(first.stamp(origin:part.origin).t-0.028)<1e-9)
        let packet=try #require(part.packets.first)
        #expect(packet.bus==2 && packet.address==1234 && packet.data==Data([67,17]))
    }
    @Test func firstBatchPinsClockAndSortsLatePackets() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:url) }
        var input=Data()
        let normal=try Data(contentsOf:file(1).url)
        for _ in 0..<60 { input.append(normal) }
        input.append(try Data(contentsOf:file(0).url))
        try input.write(to:url)
        let source=SourceFile(url:url,segment:0,name:"rlog.zst")
        let demand=StreamDemand(paths:["carState.vEgo","can.0.address"],packets:true)
        let reader=try LogStream(file:source,origin:nil,demand:demand,dbc:nil)
        let prefix=try reader.read(through:0.1)
        #expect(!prefix.complete && prefix.origin==70_000_000_000)
        let rest=try reader.read()
        #expect(rest.origin==prefix.origin && rest.startNS==10_000_000_000)
        let packet=try #require(rest.packets.first)
        #expect(Int64((packet.t*1e9).rounded()) == -59_000_000_000)
        #expect(rest.samples["can.0.address"]?.last?.value==1234)
        let plan=RoutePlan([source])
        let uncached=try await plan.snapshot(at:0,demand:demand)
        let cached=try await RoutePlan([source]).extent()
        #expect(uncached.slices.first?.origin==prefix.origin && cached==1)
    }

    @MainActor @Test func sessionReactsToVisiblePanelsWithoutAViewCallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("trip--0")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: file().url, to: dir.appendingPathComponent("rlog.zst"))
        let catalog = CatalogModel(live: true, storageURL: root.appendingPathComponent("store"))
        let ids = try await catalog.ingest(dir, copy: false)
        let s = Session(catalog: catalog)
        s.open(ids)
        await s.preparation?.value
        let first = try #require(s.clock.drive)
        #expect(!first.partial && first.canPackets.isEmpty && s.clock.panelError == nil)
        let before = s.requestID
        s.bench.add(.can)
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while s.requestID == before && ContinuousClock.now < end { await Task.yield() }
        #expect(s.requestID != before)
        await s.preparation?.value
        #expect(s.clock.drive?.canPackets.count == 1)
        #expect(s.clock.drive?.plan === first.plan)
        s.clock.seek(0.25)
        s.space = .library
        let inactive = s.requestID
        s.bench.preset(2)
        await Task.yield()
        await Task.yield()
        #expect(s.requestID == inactive && !s.clock.playing)
        s.open(ids)
        await s.preparation?.value
        #expect(s.requestID != inactive && s.clock.time == 0.25)
        #expect(s.clock.drive?.plan === first.plan && s.clock.panelError == nil)
        s.space = .library
    }

    @MainActor @Test func replacingAComparisonSourceInvalidatesOnlyTheOldRouteSet() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CatalogModel(live: true, storageURL: root.appendingPathComponent("store"))
        for folder in ["first", "second"] {
            let dir = root.appendingPathComponent("drive/" + folder + "--0")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: file().url, to: dir.appendingPathComponent("rlog.zst"))
        }
        let ids = try await model.ingest(root.appendingPathComponent("drive"), copy: false)
        try #require(ids.count == 2)
        let session = Session(catalog: model)
        session.open(ids)
        await session.preparation?.value
        let old = try #require(session.otherPlan)
        session.space = .library
        model.records[ids[0]]?.customName = "Primary"
        session.open(ids)
        #expect(session.otherPlan === old && session.title.hasPrefix("Primary"))
        session.space = .library
        let copy = root.appendingPathComponent("relocated.zst")
        try FileManager.default.copyItem(at: file().url, to: copy)
        model.records[ids[1]]?.sources = [SourceFile(url: copy, segment: 0, name: "rlog.zst")]
        session.open(ids)
        await session.preparation?.value
        #expect(session.otherPlan !== old)
        #expect(session.clock.drive?.comparison?.plan.files.first?.url == copy)
        session.space = .library
    }

    @Test func combinedAddressAndDBC() throws {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:url)}
        try "invalid".write(to:url,atomically:true,encoding:.utf8)
        #expect(throws:DriveFailure.self) {try DBC(url:url)}
        try """
        BO_ 1234 Cruise: 2 ECU
         SG_ Speed : 0|8@1+ (0.5,0) [0|100] "km/h" ECU
        """.write(to:url,atomically:true,encoding:.utf8)
        let dbc=try DBC(url:url)
        let demand=StreamDemand(paths:["can.2.Cruise.Speed","can.0.address"])
        let one=try LogStream(file:file(0),origin:nil,demand:demand,dbc:dbc).read()
        #expect(one.units["can.2.Cruise.Speed"]=="km/h")
        #expect(one.samples["can.2.Cruise.Speed"]?.first?.value==33.5)
        #expect(one.samples["can.0.address"]?.first?.value==1234)
        #expect(one.packets.isEmpty)
    }

    @Test func concatenatedBZip2() throws {
        let data=try LogStream(file:file(as:"joined.bz2"),origin:nil,demand:.playback,dbc:nil).read()
        #expect(data.samples["carState.vEgo"]?.count==10)
        #expect(data.info["eventCount"]=="18")
    }

    @Test func truncatedZstdOnlyExposesCompleteEventsToMap() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:dir)}
        let data=try Data(contentsOf:file().url)
        let source=SourceFile(url:dir.appendingPathComponent("rlog.zst"),segment:1,name:"rlog.zst")
        func read(_ demand:StreamDemand) throws -> SegmentSlice {
            try LogStream(file:source,origin:nil,demand:demand,dbc:nil).read()
        }
        try (data+data.prefix(8)).write(to:source.url)
        let trace=try read(.routeTrace)
        #expect(trace.info["eventCount"]=="9" && TracePiece(trace).incomplete)
        #expect(trace.captures.isEmpty && trace.samples.isEmpty)
        #expect(throws:DriveFailure.self) {try read(.bounds)}
        #expect(throws:DriveFailure.self) {try read(.playback)}
        try data.prefix(8).write(to:source.url)
        #expect(throws:DriveFailure.self) {try read(.routeTrace)}
        try (data+Data(repeating:0xff,count:16)).write(to:source.url)
        #expect(throws:DriveFailure.self) {try read(.routeTrace)}
    }

    @Test func compressedFailureAndPartialMessage() throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:dir)}
        for name in ["raw","0.zst","qlog.bz2"] {
            let broken=SourceFile(url:dir.appendingPathComponent(name),segment:0,name:name)
            let original=try Data(contentsOf:file(as:name).url)
            try original.dropLast(4).write(to:broken.url)
            func read() throws -> SegmentSlice {
                try LogStream(file:broken,origin:nil,demand:.playback,dbc:nil).read()
            }
            if name=="raw" {
                let prefix=try read()
                #expect(prefix.info["incompleteSegments"]=="[0]")
                #expect(prefix.info["eventCount"]=="8")
            } else {
                #expect(throws:DriveFailure.self) {try read()}
            }
            try Data(repeating:0xff,count:16).write(to:broken.url)
            #expect(throws:DriveFailure.self) {try read()}
        }
    }

    @Test func graphHasPrerollAfterIndependentSeek() async throws {
        let files=(0...4).map{file($0)}
        let demand=StreamDemand(paths:["carState.vEgo"],browse:false,traceSeconds:120)
        let interactive=try await RoutePlan(files).snapshot(at:180.01,demand:demand)
        let exported=try await RoutePlan(files).snapshot(at:180,demand:demand,neighbors:true)
        #expect(interactive.value("carState.vEgo",at:60.021)==8)
        #expect(exported.value("carState.vEgo",at:60.021)==8)
        #expect(exported.value("carState.vEgo",at:100)==nil)
        #expect(interactive.points("carState.vEgo",in:60.01...180.01)==exported.points("carState.vEgo",in:60.01...180.01))
        #expect(interactive.sliceCount<=3 && exported.sliceCount<=3)
    }

    @MainActor @Test func hoverInspectsOriginalValuesWithoutMovingPlayback() async throws {
        let plan=RoutePlan((0...4).map{file($0)})
        let live=try await plan.snapshot(at:0,demand:.playback)
        let clock=RouteClock()
        clock.drive=live
        clock.reset(241)
        clock.cursorPaths=["carState.vEgo"]
        clock.seek(0.02)
        clock.hover=60.021
        let stale=clock.cursor.task
        clock.hover=180.021
        #expect(stale?.isCancelled==true)
        await clock.cursor.task?.value
        #expect(clock.time==0.02 && clock.drive===live)
        #expect(plotValue("carState.vEgo",clock:clock,at:180.021)==20)
        #expect(plotValue("carState.vEgo",clock:clock,at:180.031)==20)
        #expect(await plan.reads==1)
        clock.hover=180.011
        #expect(clock.cursor.task==nil && plotValue("carState.vEgo",clock:clock,at:180.011)==19)
        clock.hover=nil
        #expect(!clock.cursor.pending && clock.time==0.02)
    }

    @Test func frameSteppingUsesAdjacentCaptureTimes() async throws {
        let mock=URL(fileURLWithPath:"/no-video-io/fcamera.hevc")
        let files=(0...3).flatMap{[file($0), SourceFile(url:mock,segment:$0,name:"fcamera.hevc")]}
        let plan=RoutePlan(files)
        let first=try await plan.snapshot(at:0,demand:.playback)
        let range=try #require(first.media.segmentRange)
        let after=try #require(try await plan.nextFrame(after:0.028,forward:true,loaded:range))
        #expect(abs(after-60.028)<1e-8)
        let previous=try #require(try await plan.nextFrame(after:120.028,forward:false,loaded:2...2))
        #expect(previous==after)
        #expect(try await plan.nextFrame(after:0.028,forward:false,loaded:range)==nil)
    }

    @Test func boundedWorkingSetAndRepeatedLogHeaders() async throws {
        let files=(0...4).map{file($0)}
        let plan=RoutePlan(files)
        let first=try await plan.snapshot(at:0,demand:.playback)
        #expect(await plan.reads==1)
        #expect(first.focus==0 && first.sliceCount==1 && first.metadata["version"]=="test")
        _=try await plan.extent()
        let same=try await plan.snapshot(at:0.02,demand:.playback)
        #expect(same.focus==0 && same.value("carState.vEgo",at:0.021)==2)
        for i in [4,2,1,3,4,0] {
            let t=Double(i)*60+0.021
            let view=try await plan.snapshot(at:t,demand:.playback,neighbors:true)
            #expect(view.focus==i && view.sliceCount<=3)
            #expect(view.value("carState.vEgo",at:t)==Double(6*i+2))
            #expect(view.value("carState.vEgo",at:t+5)==nil)
        }
        let gap=try await plan.snapshot(at:49,demand:.playback)
        #expect(gap.gap?.contains(49)==true && gap.gap?.contains(60.001)==false)
        #expect(gap.value("carState.vEgo",at:49)==nil)
        let widened=try await plan.snapshot(at:0,demand:StreamDemand(paths:["carState.cruiseState.speed"]))
        #expect(widened.value("carState.cruiseState.speed",at:0)==17.5)
        #expect(first.value("carState.cruiseState.speed",at:0)==nil)
        #expect(first.value("carState.vEgo",at:0)==0)
        let detail=try await RoutePlan(files).analyze(["carState.vEgo"],in:0...241)
        #expect(detail.points("carState.vEgo",in:0...241).count==25)
        #expect(detail.series("carState.vEgo",in:0...241,pixels:1).filter(\.startsRun).count==4)
    }

    @Test func reductionPreservesExtremaAndGaps() {
        var points=[SamplePoint]()
        for i in 0..<1000 {
            let t=Double(i)*0.001+(i<500 ? 0.0:2.0)
            let value:Double=i==123 ? 9:(i==612 ? -19:1)
            points.append(SamplePoint(t:t,value:value))
        }
        let reduced=DriveData.reduce(points[...],in:0...3,pixels:1)
        #expect(reduced.count<=8)
        #expect(reduced.map(\.value).max()==9 && reduced.map(\.value).min() == -19)
        #expect(reduced.first(where:\.startsRun)?.t==2.5)
        #expect(reduced.first?.t==0 && reduced.last?.t==points.last?.t)
    }

    @Test func scrubWindowsUseKnownTimesAndEvictByFrameCost() async throws {
        let files = (0...4).flatMap { n -> [SourceFile] in
            let url = URL(fileURLWithPath: "/no-movie-io/trip--\(n)/fcamera.hevc")
            return [file(n), SourceFile(url: url, segment: n, name: "fcamera.hevc")]
        }
        let plan = RoutePlan(files)
        let seed = try await plan.snapshot(at: 0, demand: .playback)
        #expect(OverviewSelection(visibleCamera: true).empty)
        let request = OverviewSelection(paths: ["carState.vEgo"], visibleCamera: true)
        try await OverviewReader(seed, selection: request, viewport: 0...241).scan { _ in }
        let index = plan.cameraWindows
        #expect(await plan.reads == 1)
        #expect(index.lookup(41) == nil)
        let media = try #require(index.lookup(180.028))
        let time = try #require(media.times.first)
        #expect(abs(time - 180.028) < 1e-9)
        #expect(media.nearestStamp("Road", at: time)?.frameID == 104)
        #expect(media.nearestStamp("Road", at: 180.5) == nil)
        #expect(media.nearestStamp("Wide", at: time) == nil)
        let small = CameraWindows(limit: 2)
        for segment in 0...2 {
            let data = try await RoutePlan(files).snapshot(at: Double(segment) * 60 + 0.1, demand: .playback)
            let slice = try #require(data.slices.first { $0.id == segment })
            small.observe(slice, files: files.filter { $0.segment == segment }, sharing: seed.media)
            if segment == 1 { #expect(small.lookup(0.1) != nil) }
        }
        #expect(small.lookup(0.1) != nil)
        #expect(small.lookup(60.1) == nil)
        #expect(small.lookup(120.1) != nil)
    }

    @Test func viewportCannotEvictPlayback() async throws {
        let plan=RoutePlan((0...4).map{file($0)})
        let seed=try await plan.snapshot(at:0,demand:.playback)
        let request=OverviewSelection(paths:["carState.vEgo"])
        actor Output {
            var latest:DriveData?
            func publish(_ view:DriveData) {latest=view}
        }
        let output=Output()
        try await OverviewReader(seed,selection:request,viewport:0...241).scan {view in await output.publish(view)}
        let result=await output.latest
        #expect(result?.points("carState.vEgo",in:0...241).count==25)
        #expect(result?.points("carState.aEgo",in:0...241).isEmpty==true)
        #expect(await plan.reads==1)
        #expect(seed.sliceCount==1)
    }
}

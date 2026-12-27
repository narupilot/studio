import Testing
import Foundation
@testable import Naru

@MainActor struct SessionTests {
    @Test func openBeforeReadingLogsAndSupersedeSeek() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let catalog=CatalogModel(live:true,storageURL:root.appendingPathComponent("library"))
        let input=root.appendingPathComponent("drive")
        for n in [0,1,1000] {
            let dir=input.appendingPathComponent("trip--\(n)")
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
            try Data("not a log".utf8).write(to:dir.appendingPathComponent("rlog.zst"))
        }
        let ids=try await catalog.ingest(input,copy:false)
        let s=Session(catalog:catalog)
        s.open(ids)
        #expect(s.space == .bench)
        #expect(s.clock.drive?.readyTimes == false)
        #expect(s.clock.drive?.slices.isEmpty == true)
        #expect(s.clock.duration>=60000)
        let initial=s.preparation
        s.clock.seek(90)
        let obsolete=s.preparation
        s.clock.seek(60005)
        #expect(initial?.isCancelled == true)
        #expect(obsolete?.isCancelled == true)
        #expect(s.clock.time==60005)
        s.space = .library
        s.refresh()
        await s.preparation?.value
        #expect(s.clock.panelError == nil && s.error == nil)
    }

    @Test func logRecognitionUsesCompleteSuffixes() {
        let url = URL(fileURLWithPath: "/naru-synthetic-input")
        let video = SourceFile(url: url, segment: 2, name: "rlog-clip.mov")
        let qlog = SourceFile(url: url, segment: 2, name: "2026--2--QLOG.zst")
        let rlog = SourceFile(url: url, segment: 2, name: "full.rlog.bz2")
        #expect(CatalogDisk.preferredLog([video]) == nil)
        #expect(CatalogDisk.preferredLog([video, qlog]) == qlog)
        #expect(CatalogDisk.preferredLog([qlog, rlog]) == rlog)
        #expect(CatalogDisk.logKind("rlog") == .rlog)
        #expect(CatalogDisk.logKind("test.rlog") == .rlog)
        #expect(CatalogDisk.logKind("drive.qlog.mp4") == nil)
        #expect(!CatalogDisk.supported("rlog.zst.partial"))
    }

    @Test func movieStartsFocusedAndRespectsChosenLayout() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixtures = Bundle.module.resourceURL!.appendingPathComponent("Fixtures")
        let input = dir.appendingPathComponent("rlog-dcamera.mp4")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("reordered.mp4"), to: input)
        let catalog = CatalogModel(live: true, storageURL: dir.appendingPathComponent("library"))
        let movie = try await catalog.ingest(input, copy: false)
        let log = dir.appendingPathComponent("trip--0/rlog.zst")
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("0.zst"), to: log)
        let trip = try await catalog.ingest(log, copy: false)
        let session = Session(catalog: catalog)
        session.open(movie)
        #expect(session.singleVideo && !session.showsSidebar)
        #expect(session.bench.root.ids.count == 1)
        let id = try #require(session.bench.root.ids.first)
        #expect(session.bench.panels[id]?.source == "Driver")
        await session.preparation?.value
        #expect(session.clock.drive?.media.unconfirmedCapture == ["Driver"])
        session.open(trip)
        #expect(!session.singleVideo && session.showsSidebar)
        #expect(session.bench.presetIndex == 3)
        session.bench.preset(4)
        let custom = session.bench.root
        session.open(movie)
        #expect(session.bench.root == custom)
        session.toggleSidebar()
        #expect(session.showsSidebar)
        session.bench.add(.map)
        let edited = session.bench.root
        session.open(trip + movie)
        #expect(session.clock.comparison && session.bench.root == edited && session.bench.dirty)
        session.space = .library
        await session.preparation?.value
    }

    @Test func switchAndRecover() {
        let s=Session(catalog:CatalogModel(live:false))
        s.open([2])
        s.clock.seek(3500)
        s.clock.setRange(.output,100...110)
        s.clock.analysis=300...400
        s.space = .studio
        s.bench.preset(4)
        s.space = .library
        s.open([2])
        #expect(s.clock.time==3500)
        #expect(s.clock.output==100...110)
        #expect(s.clock.analysis==300...400)
        s.open([11])
        #expect(s.opened==[2] && s.error != nil)
        s.open([19])
        #expect(s.clock.videoIssue != nil)
        s.open([3])
        #expect(s.clock.videoIssue == nil && s.clock.gpsMissing)
        s.open([1,2])
        #expect(s.clock.comparison && !s.clock.gpsMissing)
        #expect(sample("carState.vEgo",at:235)==nil)
        #expect(sample("carState.steeringAngleDeg",at:235) != nil)
    }
    @Test func templateSafety() throws {
        let editor=StudioModel()
        let original=editor.items
        let item=StudioItem(name:"Example",path:"carState.vEgo")
        let encode=JSONEncoder()
        let duplicate=try encode.encode(StudioDocument(items:[item,item]))
        #expect(throws:DriveFailure.self){try editor.applyTemplate(duplicate)}
        #expect(editor.items==original)
        try editor.applyTemplate(encode.encode(StudioDocument(items:[item])))
        #expect(editor.items==[item])
        editor.undo()
        #expect(editor.items==original)
    }
    @Test func cancelAndRetry() async {
        var results=0
        var attempts=0
        let trial=StudioJob("fixture"){ _ in
            attempts+=1
            if attempts==1 {throw CocoaError(.fileWriteNoPermission)}
            results+=1
        }
        trial.run()
        trial.task?.cancel()
        await trial.task?.value
        #expect(results==0 && trial.state=="취소됨")
        trial.run()
        await trial.task?.value
        #expect(results==0 && trial.state.contains("실패"))
        trial.run()
        trial.run()
        await trial.task?.value
        #expect(results==1 && trial.state=="완료")
    }
}

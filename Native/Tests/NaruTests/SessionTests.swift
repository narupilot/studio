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

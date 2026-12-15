import Testing
import Foundation
@testable import Naru

@MainActor struct SessionTests {
    @Test func switchAndRecover() {
        let s=Session()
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

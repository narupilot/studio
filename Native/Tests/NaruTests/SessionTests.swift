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
    @Test func cancelAndRetry() async {
        var results=0
        let trial=Trial("fixture","result"){results+=1}
        trial.run(fail:false)
        trial.task?.cancel()
        await trial.task?.value
        #expect(results==0 && trial.state=="취소됨")
        trial.run(fail:true)
        await trial.task?.value
        #expect(results==0 && trial.state.contains("실패"))
        trial.run(fail:false)
        trial.run(fail:false)
        await trial.task?.value
        #expect(results==1 && trial.state=="완료")
    }
}

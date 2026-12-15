import Testing
import Foundation
@testable import Naru
struct UpdaterTests {
    @Test func releasePolicy() {
        let url=URL(string:"https://github.com/narupilot/studio/releases/download/v0.2.1/naru-studio-0.2.1-arm64.zip")
        #expect(ProductVersion.permits(current:"0.2.0",next:"0.2.1",build:"1.2.1",url:url))
        for installed in ["0.2.1","0.2.2","0.10.1","1.0.0"] {
            #expect(!ProductVersion.permits(current:installed,next:"0.2.1",build:"1.2.1",url:url))
        }
        #expect(!ProductVersion.permits(current:"0.2.0",next:"0.2.1",build:"1.2.2",url:url))
        #expect(!ProductVersion.permits(current:"0.2.0",next:"0.2.1",build:"1.2.1",url:URL(string:"https://example.com")))
        for bad in ["0.2","v0.2.0","0.2.1-preview","0.02.1","0.2.-1"] {#expect(ProductVersion(bad)==nil)}
    }
    @Test @MainActor func preservesWork() async {
        let session=Session()
        #expect(!UpdateCenter.protected(session))
        session.studio.checkpoint()
        #expect(UpdateCenter.protected(session))
        session.studio.saved=true
        session.bench.add(.graph)
        #expect(UpdateCenter.protected(session))
        session.bench.markClean()
        let job=session.jobs.submit("test"){_ in try await Task.sleep(for:.seconds(1))}
        #expect(UpdateCenter.protected(session))
        job.task?.cancel()
        await job.task?.value
        #expect(!UpdateCenter.protected(session))
    }
}

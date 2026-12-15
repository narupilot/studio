#if DEBUG
import SwiftUI
@MainActor enum RouteReview {
    static var started=false
    static func start(_ s:Session,_ window:NSWindow){
        guard !started,let path=ProcessInfo.processInfo.environment["NARU_ROUTE"] else{return}
        started=true
        Task {
            do {
                NSApp.setActivationPolicy(.regular)
                window.makeKeyAndOrderFront(nil)
                let ids=try await s.catalog.ingest(URL(fileURLWithPath:path),copy:false)
                guard s.catalog.isLive,let first=ids.first else {throw DriveFailure("import")}
                s.open([first])
                await s.loading?.task?.value
                guard s.space == .bench, let drive=s.clock.drive else {throw DriveFailure(s.loading?.state ?? "open")}
                s.clock.seek(drive.duration/2)
                for (i,size) in [NSSize(width:1024,height:640),NSSize(width:1280,height:800)].enumerated() {
                    window.setContentSize(size)
                    window.appearance=NSAppearance(named:i==0 ? .aqua : .darkAqua)
                    s.bench.preset(i==0 ? 1 : 4)
                    s.bench.useDrive(drive)
                    s.clock.toggle()
                    try await Task.sleep(for:.seconds(2))
                    s.clock.pause()
                    print("Native playback",window.frame.size,window.backingScaleFactor,s.clock.time)
                    guard s.clock.time>drive.duration/2 else{throw DriveFailure("playback")}
                }
                let t=s.clock.time
                s.space = .studio
                try await Task.sleep(for:.seconds(1))
                s.preview()
                try await Task.sleep(for:.seconds(1))
                s.preview()
                s.space = .library
                try await Task.sleep(for:.milliseconds(400))
                s.open([first])
                guard s.clock.time==t, s.clock.drive === drive else {throw DriveFailure("restore")}
                print("Native route review PASS")
                fflush(stdout);exit(0)
            } catch {print("Route review failed",error.localizedDescription);fflush(stdout);exit(1)}
        }
    }
}
#endif

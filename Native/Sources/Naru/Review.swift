#if DEBUG
import SwiftUI
@MainActor enum Review {
    static var started=false
    static func run(_ s:Session,_ w:NSWindow,_ jobs:Jobs) {
        guard !started else {return}
        started=true
        Task { @MainActor in do {
            let folder=URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent(CommandLine.arguments.contains("--gestures") ? "Review/Gestures" : "Review/Run")
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps:true)
            w.makeKeyAndOrderFront(nil)
            var number=0
            @MainActor func shot(_ name:String) async throws {
                try await Task.sleep(for:.milliseconds(570))
                w.displayIfNeeded()
                let url=folder.appendingPathComponent(String(format:"%02d-",number)+name+".png")
                number+=1
                for attempt in 1...4 {
                let p=Process()
                p.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
                p.arguments=["-x","-o","-l",String(w.windowNumber),url.path]
                try p.run(); p.waitUntilExit()
                print(name,w.frame.size,w.backingScaleFactor,p.terminationStatus)
                fflush(stdout)
                if p.terminationStatus == 0 {break}
                if attempt == 4 {exit(2)}
                w.makeKeyAndOrderFront(nil)
                try await Task.sleep(for:.milliseconds(400))
                }
            }
            @MainActor func size(_ x:Int,_ y:Int) {
                w.setFrame(NSRect(x:0,y:0,width:x,height:y),display:true)
                w.setFrameOrigin(NSPoint(x:0,y:(w.screen?.visibleFrame.maxY ?? 800)-CGFloat(y)))
            }
            @MainActor func key(_ chars:String,_ code:UInt16) {
                guard let e=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,characters:chars,charactersIgnoringModifiers:chars,isARepeat:false,keyCode:code) else {fatalError()}
                NSApp.postEvent(e,atStart:true)
            }
            NSApp.appearance=NSAppearance(named:.aqua)
            size(1280,800)
            if CommandLine.arguments.contains("--gestures") {
                NSApp.appearance=NSAppearance(named:.darkAqua)
                size(1280,789)
                s.open([1]); s.space = .studio
                s.studio.addSignal("carState.aEgo")
                s.clock.seek(251)
                try await Task.sleep(for:.seconds(1))
                try await shot("initial")
                @MainActor func drag(_ name:String, _ x:Int,_ y:Int,_ dx:Int,_ dy:Int) async throws {
                    for k in 0...5 {
                        let kind:NSEvent.EventType = k==0 ? .leftMouseDown : k==5 ? .leftMouseUp : .leftMouseDragged
                        let point=NSPoint(x:x+min(k,4)*dx/4,y:y+min(k,4)*dy/4)
                        let event=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:100*number+k,clickCount:1,pressure:1)!
                        NSApp.postEvent(event,atStart:false)
                        try await Task.sleep(for:.milliseconds(180))
                        if k>0 && k<5 {try await shot(name)}
                    }
                    print(name,s.studio.selected?.x ?? -1,s.studio.selected?.width ?? -1,s.studio.selected?.rotation ?? -1)
                    fflush(stdout)
                }
                try await Task.sleep(for:.milliseconds(350))
                try await drag("move",605,481,60,0)
                try await Task.sleep(for:.milliseconds(350))
                try await drag("resize",755,481,44,0)
                try await Task.sleep(for:.milliseconds(350))
                try await drag("rotate",719,533,45,-20)
                try await shot("result")
                guard let item=s.studio.selected,item.x>960,item.width>300,abs(item.rotation)>1 else {exit(3)}
                s.studio.clean=true
                try await shot("preview")
                print("PASS");fflush(stdout);exit(0)
            }
            let start=ProcessInfo.processInfo.systemUptime
            s.catalog.load(1200)
            print("1200",s.catalog.visible.count,"model seconds",ProcessInfo.processInfo.systemUptime-start)
            try await shot("library")
            s.catalog.gallery=true
            try await shot("gallery")
            s.catalog.query="no-results-99999"
            try await shot("search")
            s.catalog.query=""
            s.catalog.load(0)
            try await shot("empty")
            s.catalog.load(100)
            s.open([1]); s.clock.seek(210)
            NSApp.appearance=NSAppearance(named:.darkAqua)
            size(1440,900)
            for i in [0,1,2,3,4] {
                s.bench.preset(i)
                try await shot("bench\(i)")
                precondition(s.clock.time==210)
            }
            for _ in 0..<3 {
                NSApp.activate(ignoringOtherApps:true)
                w.makeKeyAndOrderFront(nil)
                w.makeFirstResponder(nil)
                try await Task.sleep(for:.milliseconds(250))
                guard w.isKeyWindow else {continue}
                key("m",46)
                try await Task.sleep(for:.milliseconds(350))
                if s.clock.markers.contains(where:{$0.time==210}) {break}
            }
            let marked=s.clock.markers.contains{$0.time==210}
            print("marker key",marked,"key window",w.isKeyWindow)
            fflush(stdout)
            s.clock.toggle()
            try await Task.sleep(for:.seconds(2))
            s.clock.pause()
            print("clock after 2s",s.clock.time)
            precondition(s.clock.time>210)
            s.bench.maximize()
            try await shot("maximize")
            s.bench.maximize()
            s.clock.seek(235)
            try await shot("gap")
            size(1024,640)
            try await shot("compact")
            s.space = .studio
            try await Task.sleep(for:.milliseconds(350))
            s.studio.addSignal("carState.aEgo")
            s.clock.seek(251)
            try await shot("small-editor")
            size(1280,800)
            if let item=s.studio.items.last {
                s.studio.select(item.id)
                try await shot("studio")
                for (k,kind) in [NSEvent.EventType.leftMouseDown,.leftMouseDragged,.leftMouseDragged,.leftMouseUp].enumerated() {
                    let point=NSPoint(x:605+min(k,2)*30,y:465)
                    if let event=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:w.windowNumber,context:nil,eventNumber:100*number+k,clickCount:1,pressure:1) {
                        NSApp.postEvent(event,atStart:false)
                        try await Task.sleep(for:.milliseconds(180))
                    }
                }
                print("mouse drag",item.x,s.studio.selected?.x ?? -1)
                try await shot("drag")
                s.studio.update(item.id){ $0.width=320; $0.rotation=18; $0.x=1200; $0.y=540 }
                try await shot("transform")
                precondition(s.studio.selected?.width==320)
                s.studio.undo()
                precondition(s.studio.selected?.width==item.width)
                s.studio.redo()
                precondition(s.studio.selected?.rotation==18)
            }
            s.studio.clean=true
            try await shot("preview")
            s.studio.clean=false
            s.space = .bench
            precondition(s.clock.time==251)
            size(1728,1117)
            try await shot("large")
            size(1920,1080)
            try await shot("desktop")
            size(1280,800)
            s.open([19])
            s.bench.preset(3)
            try await shot("sync")
            s.open([1,2])
            s.clock.seek(225)
            try await shot("comparison")
            s.space = .library
            try await Task.sleep(for:.seconds(1))
            jobs.failNext=true
            jobs.start("가져오기","성공")
            try await Task.sleep(for:.milliseconds(450))
            try await Task.sleep(for:.seconds(2))
            print("job",jobs.list[0].state)
            precondition(jobs.list[0].state.contains("실패"))
            guard marked else { print("FAIL marker keyboard input");exit(4) }
            print("PASS"); fflush(stdout)
            exit(0)
        } catch { print(error); exit(1) }
        }
    }
}
#endif

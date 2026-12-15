import SwiftUI
import UniformTypeIdentifiers

enum Space: String, CaseIterable, Identifiable {
    case library = "Library", bench = "Workbench", studio = "Studio"
    var id: Self { self }
}
@Observable @MainActor final class Session {
    var space = Space.library
    let clock = RouteClock()
    let bench = BenchModel()
    let studio = StudioModel()
    let catalog:CatalogModel
    var jobs=Jobs()
    var devices=false
    var dbc:URL?
    var loading:StudioJob?
    var requestID=UUID()
    var opened: [Int] = []
    var title = ""
    var error: String?
    var focus = false
    var side: [Space: NavigationSplitViewVisibility] = [:]
    var inspectors: [Space: Bool] = [:]
    var compact=false
    var inspector:Bool { get { inspectors[space] ?? (space != .bench && !compact) } set { inspectors[space] = newValue } }
    var presentation = false
    var exportSheet = false
    var failSave = false
    var monitor: Any?
    var clean: Bool { space == .studio && studio.clean }
    init(catalog:CatalogModel?=nil) {
        self.catalog=catalog ?? CatalogModel()
        bench.preset(3)
    }
    func choose(copy:Bool){
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=true
        panel.allowsMultipleSelection=true
        if panel.runModal() == .OK {
            for url in panel.urls { ingest(url,copy:copy) }
        }
    }
    func ingest(_ url:URL,copy:Bool){
        let catalog=catalog
        jobs.submit("가져오기 · "+url.lastPathComponent){ _ in
            let ids=try await catalog.ingest(url,copy:copy)
            catalog.selected=Set(ids)
        }
    }
    func selectDBC(){
        let p=NSOpenPanel()
        p.allowedContentTypes=[UTType(filenameExtension:"dbc") ?? .data]
        if p.runModal() == .OK,let url=p.url {dbc=url; if !opened.isEmpty {load(opened)} }
    }
    private func load(_ ids:[Int]){
        guard ids.count<=2,let first=ids.first else {error="비교할 주행 두 개를 선택하세요.";return}
        loading?.task?.cancel()
        let requested=UUID()
        requestID=requested
        let files=catalog.files(first)
        let other=ids.count==2 ? catalog.files(ids[1]) : []
        let dbc=dbc
        let label=ids.map{catalog.name($0)}.joined(separator:" ↔ ")
        loading=jobs.submit("주행 준비 · "+label){[weak self] _ in
            guard let self,self.requestID==requested else {throw CancellationError()}
            let second=other.isEmpty ? nil : try await DriveLoader.load(other,dbc:dbc)
            let drive=try await DriveLoader.load(files,dbc:dbc,comparison:second)
            try Task.checkCancellation()
            guard self.requestID==requested,self.catalog.files(first)==files else {throw CancellationError()}
            self.clock.pause()
            self.clock.drive=drive
            self.clock.reset(drive.duration)
            self.clock.setRange(.output,0...drive.duration)
            self.clock.analysis=0...drive.duration
            self.clock.comparison=second != nil
            self.clock.videoIssue=drive.media.coverage.isEmpty ? "영상 없음" : nil
            self.clock.gpsMissing=drive.gps.isEmpty
            self.catalog.setDuration(drive.duration,for:first)
            self.catalog.update([first]){r in
                r.indexed=true;r.gps = !drive.gps.isEmpty;r.video = !drive.media.coverage.isEmpty
                r.sync=drive.hasCaptureMapping ? .synced : .pending
                r.logDetails=drive.metadata.filter { ["deviceType","version","gitCommit","gitBranch","carFingerprint"].contains($0.key) }
                if (drive.metadata["incompleteSegments"] ?? "[]") != "[]" {r.completeness = .partial}
            }
            self.opened=ids;self.title=label
            if second != nil {self.bench.preset(2)}
            self.bench.useDrive(drive)
            self.bench.markClean()
            self.space = .bench
        }
    }
    func open(_ ids:[Int]) {
        guard let first = ids.first else { return }
        guard !ids.contains(where:{catalog.records[$0]?.integrity == .damaged && catalog.isLive}) else {error="무결성 검사 실패 · 원본 위치를 확인하세요.";return}
        guard ids.allSatisfy({catalog.records[$0]?.connected == true}) else {
            error="원본 연결이 끊겼습니다. Library에서 위치를 다시 지정하세요. 기존 세션은 유지됩니다."
            return
        }
        if catalog.isLive {
            if opened==ids && clock.drive?.sourceURLs == catalog.files(first).map(\.url) {space = .bench} else {load(ids)}
            return
        }
        if let r=catalog.records[first] {
            clock.gpsMissing = !r.gps
            clock.videoIssue = !r.video ? "영상 누락" : r.integrity == .damaged ? "영상 손상" : r.sync != .synced ? "미동기화" : nil
        }
        if opened != ids {
            opened = ids
            title = ids.map { catalog.name($0) }.joined(separator:" ↔ ")
            clock.reset(catalog.duration(first))
            clock.setRange(.output,0...clock.duration)
            if clock.duration < 275 { clock.analysis = 0...clock.duration }
            clock.comparison = ids.count > 1
            if clock.comparison { bench.preset(2) }
        }
        space = .bench
    }
    func save(asFile:Bool = false) {
        do {
            if failSave {
                failSave = false
                throw CocoaError(.fileWriteNoPermission)
            }
            if asFile {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.json]
                panel.nameFieldStringValue = space.rawValue + ".json"
                let data = try space == .studio ?
                    JSONEncoder().encode(StudioDocument(items:studio.items)) :
                    JSONEncoder().encode(BenchSnapshot(root:bench.root,panels:bench.panels))
                if panel.runModal() == .OK, let url = panel.url { try data.write(to:url,options:.withoutOverwriting) }
            } else if space == .studio { studio.save(); error=studio.saveError } else { bench.save() }
        } catch { self.error = space.rawValue + " 저장 실패 · " + error.localizedDescription + " 편집 내용은 유지됩니다. 다른 이름으로 저장하세요." }
    }
    func preview(full: Bool = false) {
        guard space == .studio, !opened.isEmpty else { return }
        studio.clean.toggle()
        if presentation || (full && NSApp.keyWindow?.styleMask.contains(.fullScreen) == false) {
            NSApp.keyWindow?.toggleFullScreen(nil)
            presentation = !presentation
        }
    }
    func bindKeys(window:NSWindow) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self,weak window] e in
            guard let self, let window, window.isKeyWindow, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView), !self.opened.isEmpty, self.space != .library else {return e}
            let cmd = e.modifierFlags.contains(.command)
            if e.keyCode == 53 && self.clean { self.preview(); return nil }
            if cmd && self.space == .studio && !self.clean {
                switch e.charactersIgnoringModifiers?.lowercased() {
                case "z": e.modifierFlags.contains(.shift) ? self.studio.redo() : self.studio.undo()
                case "d": self.studio.duplicate()
                case "a": self.studio.selection = Set(self.studio.items.map(\.id))
                case "c":
                    let chosen = self.studio.items.filter { self.studio.selection.contains($0.id) }
                    guard !chosen.isEmpty, let data = try? JSONEncoder().encode(chosen) else {return e}
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(data,forType:.init("studio.naru.layers"))
                case "v":
                    guard let data = NSPasteboard.general.data(forType:.init("studio.naru.layers")),
                          data.count < 1_000_000, var items = try? JSONDecoder().decode([StudioItem].self,from:data),
                          items.allSatisfy({$0.width > 0 && $0.height > 0 && $0.width < 20000 && $0.height < 20000}) else {return e}
                    self.studio.checkpoint()
                    for i in items.indices { items[i].id = UUID(); items[i].group = nil; items[i].x += 20; items[i].y += 20 }
                    self.studio.items += items
                    self.studio.selection = Set(items.map(\.id))
                default: return e
                }
                return nil
            }
            guard e.modifierFlags.intersection([.command,.option,.control]).isEmpty else {return e}
            switch e.keyCode {
            case 49: self.clock.toggle()
            case 46: self.clock.mark()
            case 123,124:
                if self.space == .studio && !self.studio.selection.isEmpty && !self.clean {return e}
                self.clock.step(e.keyCode == 123 ? -1 : 1)
            default: return e
            }
            return nil
        }
    }
}
struct WindowReader: NSViewRepresentable {
    let ready:(NSWindow)->Void
    func makeNSView(context:Context)->NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { ready(window) } }
        return view
    }
    func updateNSView(_ view:NSView,context:Context) {}
}

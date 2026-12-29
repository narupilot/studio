import SwiftUI
import UniformTypeIdentifiers

enum Space: String, CaseIterable, Identifiable {
    case library = "Library", bench = "Workbench", studio = "Studio"
    var id: Self { self }
}
@Observable @MainActor final class Session {
    @ObservationIgnored var didChangeSpace: (() -> Void)?
    var space = Space.library {
        didSet {
            guard oldValue != space else{return}
            clock.hover=nil
            if space != .studio {studio.clean=false}
            if space == .library {
                clock.pause()
                refresh()
                clock.overview.reset()
                clock.trace.reset()
                clock.cursor.reset()
            }
            didChangeSpace?()
        }
    }
    let clock = RouteClock()
    let bench = BenchModel()
    let studio = StudioModel()
    let catalog:CatalogModel
    var jobs=Jobs()
    var devices=false
    var dbc:URL?
    @ObservationIgnored private var loadingDBC:Task<Void,Never>?
    @ObservationIgnored var preparation:Task<Void,Never>?
    @ObservationIgnored private var stepping:Task<Void,Never>?
    @ObservationIgnored private(set) var idlePrefetch:Task<Void,Never>?
    @ObservationIgnored var window:Range<Double> = 0..<0
    @ObservationIgnored var otherPlan:RoutePlan?
    @ObservationIgnored var requestID=UUID()
    @ObservationIgnored private var currentDemand:StreamDemand?
    @ObservationIgnored private var predicted=false
    @ObservationIgnored private var lastInteractiveRead: ContinuousClock.Instant?
    var opened: [Int] = []
    var title = ""
    var error: String?
    var focus = false
    var side: [Space: NavigationSplitViewVisibility] = [:]
    var inspectors: [Space: Bool] = [:]
    var compact=false
    private(set) var singleVideo = false
    var inspector:Bool { get { inspectors[space] ?? (space != .bench && !compact) } set { inspectors[space] = newValue } }
    func toggleSidebar() {
        let show = !showsSidebar
        side[space] = show ? .all : .detailOnly
        if show && compact {inspector=false}
    }
    var presentation = false
    var exportSheet = false
    var failSave = false
    var monitor: Any?
    var clean: Bool { studio.clean && space == .studio }
    var showsSidebar:Bool {
        guard !clean, !(compact && inspector) else { return false }
        if let choice = side[space] { return choice != .detailOnly }
        return space != .bench || !singleVideo
    }
    var showsInspector:Bool {!clean && inspector}
    init(catalog:CatalogModel?=nil) {
        self.catalog=catalog ?? CatalogModel()
        bench.suggest(camera: nil)
        clock.trace.received = { [weak self] plan,hasFix,complete in
            self?.recordPosition(plan,hasFix:hasFix,complete:complete)
        }
        observeRequests()
    }

    /// Session ownership makes panel subscriptions independent of the render
    /// life cycle. Re-arm once per change burst and skip pure layout changes.
    private struct Inputs:Equatable {
        let space:Space
        let demand:StreamDemand
        let overview:OverviewSelection
        let trace:Bool
        let range:ClosedRange<Double>
        let playing:Bool
    }
    @ObservationIgnored private var inputs:Inputs?
    private func observeRequests() {
        let next=withObservationTracking {
            Inputs(space:space,demand:demand,overview:overviewSelection,trace:needsTrace,range:clock.viewport,playing:clock.playing)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeRequests() }
        }
        let old=inputs
        inputs=next
        guard let old,old != next,space != .library else{return}
        if old.space != space || old.demand != next.demand {refresh()}
        if old.space != space || old.range != next.range || old.overview != next.overview || old.trace != next.trace {updateOverview()}
        if !old.playing && next.playing { idlePrefetch?.cancel(); idlePrefetch=nil }
        if old.playing && !next.playing { scheduleIdleRead() }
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
            _=try await catalog.ingest(url,copy:copy)
        }
    }
    func selectDBC(){
        let p=NSOpenPanel()
        p.allowedContentTypes=[UTType(filenameExtension:"dbc") ?? .data]
        if p.runModal() == .OK,let url=p.url {applyDBC(url)}
    }
    func applyDBC(_ url:URL) {
        guard let active=clock.drive else{error="먼저 주행을 여세요.";return}
        loadingDBC?.cancel()
        let other=otherPlan,t=clock.time,selection=demand
        loadingDBC=Task.detached(priority:.userInitiated) { [weak self] in
            do {
                let replacement=RoutePlan(active.plan.files,dbc:url)
                let loaded=try await replacement.snapshot(at:t,demand:selection)
                try Task.checkCancellation()
                await self?.installDBC(url,loaded:loaded,replacing:active.plan,other:other,issue:nil)
            } catch {
                guard !Task.isCancelled else{return}
                await self?.installDBC(url,loaded:nil,replacing:active.plan,other:other,issue:error.localizedDescription)
            }
        }
    }
    private func installDBC(_ url:URL,loaded:DriveData?,replacing previous:RoutePlan,other:RoutePlan?,issue:String?) {
        guard !Task.isCancelled,clock.drive?.plan === previous,space == .bench else{return}
        guard let loaded else {error="DBC를 적용하지 못했습니다. " + (issue ?? "") + " 기존 데이터는 유지됩니다.";return}
        dbc=url
        otherPlan=other.map{RoutePlan($0.files,dbc:url)}
        clock.overview.reset()
        clock.trace.reset()
        clock.drive=loaded
        refresh(force:true)
    }
    private func load(_ ids:[Int]){
        guard ids.count<=2,let first=ids.first else {error="비교할 주행 두 개를 선택하세요.";return}
        preparation?.cancel();currentDemand=nil;lastInteractiveRead=nil
        loadingDBC?.cancel();stepping?.cancel()
        clock.moved=nil
        let files=catalog.files(first)
        let plan=RoutePlan(files,dbc:dbc)
        otherPlan=ids.count==2 ? RoutePlan(catalog.files(ids[1]),dbc:dbc) : nil
        let a=files.first?.segment ?? 0,b=files.last?.segment ?? a
        let estimate=Double(max(1,min(b,10000000)-max(0,a)+1))*60
        let hint=max(catalog.duration(first),estimate)
        do {
            clock.drive=try DriveData(plan:plan,durationHint:hint)
        } catch {self.error=error.localizedDescription;return}
        clock.mount.open(catalog,route:first)
        clock.reset(hint)
        clock.setRange(.output,0...hint)
        clock.analysis=0...hint
        clock.comparison=otherPlan != nil
        clock.videoIssue=nil;clock.gpsMissing=false
        opened=ids;title=ids.map{catalog.name($0)}.joined(separator:" ↔ ")
        let movie = files.count == 1 && ids.count == 1 ? files.first : nil
        singleVideo = movie.map { CatalogDisk.videos.contains($0.url.pathExtension.lowercased()) } ?? false
        if singleVideo, let movie {
            bench.suggest(camera: mediaSource(movie.name) ?? mediaSource(movie.url.lastPathComponent) ?? "Road")
        } else {bench.suggest(camera: nil, comparing: otherPlan != nil)}
        var transaction=Transaction(animation:nil)
        transaction.disablesAnimations=true
        withTransaction(transaction){space = .bench}
        clock.stepBeyondWindow={ [weak self] forward in self?.stepBeyond(forward) }
        clock.moved={ [weak self] t in
            guard let self, self.space != .library else{return}
            if self.stepping != nil {self.stepping?.cancel();self.stepping=nil}
            if !self.window.contains(t) {
                self.refresh(force:true,interactive:!self.clock.playing)
            } else if !self.predicted && self.clock.playing && t>=self.window.upperBound-8 {
                self.refresh(force:true,predict:true)
            }
        }
        refresh()
    }

    private func stepBeyond(_ forward:Bool) {
        guard let drive=clock.drive,let loaded=drive.media.segmentRange,!drive.partial else{return}
        stepping?.cancel()
        let time=clock.time
        stepping=Task { [weak self] in
            do {
                let next=try await drive.plan.nextFrame(after:time,forward:forward,loaded:loaded)
                guard !Task.isCancelled,let self,self.space != .library,self.clock.drive?.plan === drive.plan,
                      self.clock.time==time,!self.clock.playing,let next else{return}
                self.clock.seek(next)
            } catch {
                if !Task.isCancelled {self?.clock.panelError=error.localizedDescription}
            }
        }
    }

    var overviewSelection:OverviewSelection {
        var view=OverviewSelection()
        if space == .bench {
            for p in bench.panels.values where bench.maximized==nil || bench.maximized==p.id {
                if p.kind == .camera || (p.kind == .prediction && p.inferenceSettings.source != .diagram) {
                    view.visibleCamera=true
                }
                if p.kind == .graph {view.paths.formUnion(p.paths)}
            }
        }
        if space != .library && clock.tracksExpanded {
            let tracks=Set(clock.tracks).subtracting(clock.hiddenTracks).subtracting(clock.collapsedTracks)
            if tracks.contains(.speed) {view.paths.insert("carState.vEgo")}
            if tracks.contains(.motion) {view.paths.insert("carState.aEgo")}
            view.cameras=tracks.contains(.video)
        }
        return view
    }
    var needsTrace:Bool {
        if space == .bench && bench.panels.values.contains(where:{
            $0.kind == .map && (bench.maximized == nil || bench.maximized == $0.id)
        }) {return true}
        return space != .library && clock.tracksExpanded && clock.tracks.contains(.position) &&
            !clock.hiddenTracks.contains(.position) && !clock.collapsedTracks.contains(.position)
    }
    private func recordPosition(_ plan:RoutePlan,hasFix:Bool,complete:Bool) {
        guard plan === clock.drive?.plan,let id=opened.first,let record=catalog.records[id],
              (hasFix && !record.gps) || (complete && (record.positionChecked != true || record.gps != hasFix))
        else {return}
        catalog.recordDetails(id,for:plan.files) {record in
            record.gps=hasFix
            if complete {record.positionChecked=true}
        }
    }
    func updateOverview() {
        if !needsTrace {clock.trace.reset()}
        else if let seed=clock.drive,otherPlan==nil || seed.comparison != nil {clock.trace.request(seed)}
        let selection=overviewSelection
        clock.cursorPaths=space == .bench ? selection.paths:[]
        clock.cursor.inspect(clock.hover,source:clock.drive,paths:clock.cursorPaths)
        guard !selection.empty else {clock.overview.reset();return}
        guard let seed=clock.drive,!seed.partial,seed.readyTimes,clock.durationKnown else{return}
        clock.overview.request(selection,at:clock.viewport,seed:seed)
    }
    var demand:StreamDemand {
        guard space != .library else {return .bounds}
        var result=StreamDemand.playback
        if space == .studio {
            result.paths.formUnion(StudioScene.channels(studio.items))
            result.model=StudioScene.needsModels(studio.items)
            result.traceSeconds=StudioScene.traceLength(studio.items)
            return result
        }
        for panel in bench.panels.values where bench.maximized==nil || bench.maximized==panel.id {
            switch panel.kind {
            case .camera:
                if panel.showsInference || panel.activeOverlay != nil {result.model=true}
                if !panel.showsInference && panel.statusHUD == true {
                    result.paths.formUnion(["selfdriveState.active","selfdriveState.enabled","controlsState.active",
                        "controlsState.enabled","carState.steeringAngleDeg","carControl.latActive","carControl.longActive",
                        "carState.leftBlinker","carState.rightBlinker","carState.brakePressed","carState.gasPressed"])
                }
            case .graph: result.paths.formUnion(panel.paths)
            case .can: result.packets=true
            case .prediction: result.model=true
            case .map: break
            }
        }
        return result
    }

    private func accept(_ data:DriveData, at requested:Double, token:UUID) {
        guard requestID==token, space != .library, !Task.isCancelled else{return}
        let first = clock.drive?.readyTimes != true
        if !data.partial, let slice = data.slices.first(where: { $0.id == data.focus }) {
            data.plan.cameraWindows.record(slice, media: data.media)
        }
        clock.drive=data
        #if DEBUG
        LoadMetrics.ready(data)
        #endif
        clock.gpsMissing=data.gps.isEmpty
        if first && requested==0 && clock.time==0 && !clock.playing,
           let start=data.media.times.first,start>0,start<2 {clock.seek(start)}
        guard !data.partial else {return}
        if !data.gps.isEmpty {recordPosition(data.plan,hasFix:true,complete:false)}
        if needsTrace,otherPlan==nil || data.comparison != nil {clock.trace.request(data)}
        if (otherPlan == nil || data.hasLogs), let interval=data.gap ?? data.activeRange,interval.contains(requested) {
            var lower=interval.lowerBound,upper=interval.upperBound.nextUp
            // A reverse scrub into the very start of a loaded log needs the
            // previous calibration. Fetch adjacent data only on that demand.
            if let focus=data.focus,data.gap==nil,
               data.slices.contains(where:{$0.id==focus && $0.demand.model}) {
                if requested>lower+RoutePlan.modelHistory,
                   !data.slices.contains(where:{$0.id<focus}),data.plan.files.contains(where:{$0.segment<focus}) {
                    lower+=RoutePlan.modelHistory
                }
                if requested<interval.upperBound-RoutePlan.modelTail,
                   !data.slices.contains(where:{$0.id>focus}),data.plan.files.contains(where:{$0.segment>focus}) {
                    upper=interval.upperBound-RoutePlan.modelTail
                }
            }
            window=lower..<upper
            if !window.contains(clock.time),clock.time != requested {refresh(force:true);return}
        }
        if data.exactEnd {clock.refineDuration(data.duration)}
        if otherPlan == nil || data.comparison != nil {scheduleIdleRead()}
    }

    func refresh(force:Bool=false,predict:Bool=false,interactive:Bool=false) {
        guard catalog.isLive,let initial=clock.drive else{return}
        if space == .library {
            idlePrefetch?.cancel()
            preparation?.cancel();stepping?.cancel();loadingDBC?.cancel()
            currentDemand=nil
            return
        }
        let request=demand
        // A normal click starts immediately. During a continuous drag across
        // files, coalesce the heavy log work for one display interval. Cameras
        // can use previously observed capture times without waiting for this.
        let now = ContinuousClock.now
        let burst = interactive && lastInteractiveRead.map { $0.duration(to: now) < .milliseconds(42) } == true
        lastInteractiveRead = interactive ? now : nil
        if !force,currentDemand==request {return}
        currentDemand=request
        idlePrefetch?.cancel();idlePrefetch=nil
        predicted=predict
        preparation?.cancel()
        let token=UUID()
        requestID=token
        let t=clock.time,plan=initial.plan,other=otherPlan
        if !predict && (initial.readyTimes==false || !window.contains(t)) {
            let estimate=floor(t/60)*60
            window=estimate..<(estimate+60)
        }
        clock.panelError=nil
        let opening = !initial.readyTimes && t==0
        let early:RoutePlan.EarlyWindow?
        let cameras=bench.root.ids.compactMap { id -> String? in
            guard bench.maximized==nil || id==bench.maximized,
                  let panel=bench.panels[id],panel.kind == .camera else{return nil}
            if panel.showsInference { return panel.inferenceSettings.source == .wide ? "Wide":"Road" }
            return panel.source
        }
        if opening {
            early = { [weak self] data in
                self?.accept(data,at:t,token:token)
            }
        } else { early=nil }
        preparation=Task.detached(priority:predict ? .utility : .userInitiated) { [weak self] in
            do {
                try Task.checkCancellation()
                if burst { try await Task.sleep(for: .milliseconds(22)) }
                let data=try await plan.snapshot(at:t,demand:request,neighbors:predict,prime:opening ? cameras : [],early:early)
                try Task.checkCancellation()
                await self?.accept(data,at:t,token:token)
                if let other {
                    let secondary=try await other.snapshot(at:t,demand:request,neighbors:predict)
                    let paired=try await plan.snapshot(at:t,demand:request,comparison:secondary)
                    try Task.checkCancellation()
                    await self?.accept(paired,at:t,token:token)
                }
                let end = try? await plan.extent()
                try Task.checkCancellation()
                await self?.finish(data,end:end,token:token)
            } catch is CancellationError {return}
            catch {
                guard !Task.isCancelled else{return}
                await self?.failed(error.localizedDescription,token:token)
            }
        }
    }

    // While paused, fill one adjacent source window after a short quiet
    // period. Never compete with initial presentation or a new seek. The
    // current window, viewport and primary source remain unchanged on failure.
    private func scheduleIdleRead() {
        idlePrefetch?.cancel()
        guard space == .bench, !clock.playing, let request=currentDemand,
              let seed=clock.drive, let focus=seed.focus, seed.hasLogs, !seed.partial,
              seed.activeRange?.contains(clock.time)==true,
              !seed.slices.contains(where: { $0.id > focus }),
              seed.plan.files.contains(where: { $0.segment > focus }) else { return }
        let token=requestID
        idlePrefetch = Task(priority:.utility) { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(220))
                guard let time=self?.clock.time, self?.requestID==token, self?.space == .bench,
                      self?.clock.playing==false, seed.activeRange?.contains(time)==true else { return }
                let other = try await seed.comparison?.plan.snapshot(at:time,demand:request,neighbors:true)
                let next = try await seed.plan.snapshot(at:time,demand:request,neighbors:true,comparison:other)
                try Task.checkCancellation()
                guard let self, self.requestID==token, self.space == .bench, !self.clock.playing,
                      self.clock.drive?.plan === seed.plan, self.clock.drive?.focus == focus,
                      next.focus == focus, next.activeRange?.contains(self.clock.time)==true,
                      let neighbor=next.slices.first(where:{ $0.id > focus }) else { return }
                next.plan.cameraWindows.record(neighbor, media:next.media)
                self.clock.drive=next
                self.predicted=true
            } catch { /* Speculation is optional. A requested read reports its own error. */ }
        }
    }

    private func failed(_ message:String,token:UUID) {
        guard requestID==token,space != .library else{return}
        clock.panelError=message
        currentDemand=nil
    }

    private func finish(_ data:DriveData,end:Double?,token:UUID) {
        guard requestID==token,space != .library else{return}
        if let end,end>0 {clock.refineDuration(end)}
        updateOverview()
        guard let first = opened.first, let existing = catalog.records[first] else { return }
        if !data.hasLogs {
            guard let end, end > 0, existing.seconds != end || existing.estimatedSeconds != true else { return }
            catalog.recordDetails(first, for: data.plan.files) {
                $0.seconds = end
                $0.estimatedSeconds = true
            }
            return
        }
        guard data.focus == data.plan.files.first?.segment else { return }
        let details=data.metadata.filter {["deviceType","version","gitCommit","gitBranch","carFingerprint","initWallTimeNS","initMonoTimeNS"].contains($0.key)}
        if let end, existing.seconds == end, existing.estimatedSeconds != true,
           existing.logDetails == details, existing.gps || data.gps.isEmpty { return }
        catalog.recordDetails(first,for:data.plan.files){r in
            if let end {r.seconds=end;r.estimatedSeconds=false}
            r.gps = r.gps || !data.gps.isEmpty
            r.logDetails=details
            if data.metadata["incompleteSegments"] != "[]" {r.completeness = .partial}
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
            // A comparison can be relinked independently of the primary route.
            // Never carry a decoder or a cache across a changed source list.
            if opened == ids, clock.drive?.plan.files == catalog.files(first),
               otherPlan?.files == ids.dropFirst().first.map(catalog.files) {
                title = ids.map { catalog.name($0) }.joined(separator: " ↔ ")
                space = .bench
                refresh()
            } else {
                load(ids)
            }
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
            bench.suggest(camera: nil, comparing: clock.comparison)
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
        clock.bind(window)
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

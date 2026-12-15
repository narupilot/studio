import SwiftUI
import UniformTypeIdentifiers

extension FocusedValues {
    @Entry var session:Session?
}
@main struct NaruApp:App {
    @State var jobs=Jobs()
    @AppStorage("copyImport") var copyImport=false
    @State var catalog=CatalogModel(live:!Self.review,storageURL:Self.reviewStorage)
    static var reviewStorage:URL? {
        #if DEBUG
        if (CommandLine.arguments.contains("--check-route") || CommandLine.arguments.contains("--measure-open")){
            return FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        }
        #endif
        return nil
    }
    static var review:Bool {
        #if DEBUG
        return CommandLine.arguments.contains("--review")
        #else
        return false
        #endif
    }
    var body:some Scene {
        WindowGroup("naru studio") { Shell(catalog:catalog).environment(jobs) }
            .defaultSize(width:1240,height:800)
            .commands { StudioCommands() }
        Settings {
            Form {
                Toggle("기본 가져오기 시 원본 복사",isOn:$copyImport)
                UpdateSettings()
                Text("ZIP은 관리 폴더에 추출합니다. 원본은 변경하지 않습니다.").foregroundStyle(.secondary)
            }.padding().frame(width:340)
        }
    }
}
struct StudioCommands:Commands {
    @ObservedObject private var updates=UpdateCenter.shared
    @FocusedValue(\.session) var s
    var body:some Commands {
        CommandGroup(after:.appInfo) {
            Button(updates.actionTitle){updates.check()}.disabled(!updates.actionable)
        }
        CommandGroup(after:.newItem) {
            Button("주행 가져오기…"){s?.choose(copy:UserDefaults.standard.bool(forKey:"copyImport"))}.keyboardShortcut("i")
            Button("선택한 주행 열기"){if let s {s.open(s.catalog.selected.sorted())}}
                .keyboardShortcut("o").disabled(s?.space != .library || s?.catalog.selected.isEmpty != false)
            Group {
                Button("Studio 템플릿 열기…"){
                    let panel=NSOpenPanel()
                    panel.allowedContentTypes=[.json]
                    guard panel.runModal() == .OK,let url=panel.url else{return}
                    do {
                        guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=4_194_304 else {
                            throw DriveFailure("템플릿은 최대 4 MB까지 열 수 있습니다.")
                        }
                        try s?.studio.applyTemplate(Data(contentsOf:url))
                    } catch {s?.error="템플릿 열기 실패 · "+error.localizedDescription}
                }.disabled(s?.space != .studio)
                Button("저장"){s?.save()}.keyboardShortcut("s")
                Button("다른 이름으로 저장…"){s?.save(asFile:true)}.keyboardShortcut("s",modifiers:[.command,.shift])
            }.disabled(s?.space == .library || s?.opened.isEmpty != false)
        }
        SidebarCommands()
        CommandMenu("작업공간") {
            ForEach(Array(Space.allCases.enumerated()),id:\.offset){ i,space in
                Button(space.rawValue){s?.space=space}.keyboardShortcut(KeyEquivalent(Character(String(i+1))))
            }
            Divider()
            Button("속성 패널 전환"){s?.inspector.toggle()}.keyboardShortcut("i",modifiers:[.command,.option])
            Button("패널 최대화 / 복원"){s?.bench.maximize()}.keyboardShortcut(.return).disabled(s?.space != .bench || s?.opened.isEmpty != false)
            Button("전체 화면 미리보기"){s?.preview(full:true)}.disabled(s?.space != .studio || s?.opened.isEmpty != false)
        }
    }
}
struct Shell:View {
    @State var s:Session
    init(catalog:CatalogModel){_s=State(initialValue:Session(catalog:catalog))}
    private var narrow:Bool { s.compact }
    @Environment(Jobs.self) var jobs
    var body:some View {
        Group {
            if s.clean {
                StudioCanvas(model:s.studio,clock:s.clock)
                    .ignoresSafeArea().toolbarVisibility(.hidden,for:.windowToolbar)
                    .onTapGesture(count:2){s.preview()}
            } else { chrome }
        }
        .frame(minWidth:800,minHeight:520)
        .onGeometryChange(for:Bool.self){$0.size.width < 1160} action:{ s.compact=$0 }
        .focusedSceneValue(\.session,s)
        .background(WindowReader { window in
            s.jobs=jobs; s.bindKeys(window:window)
            if s.catalog.isLive {UpdateCenter.shared.register(s)}
            #if DEBUG
            if CommandLine.arguments.contains("--review"){ Review.run(s,window,jobs) }
            if (CommandLine.arguments.contains("--check-route") || CommandLine.arguments.contains("--measure-open")){ RouteReview.start(s,window) }
            #endif
        })
        .alert("naru studio",isPresented:Binding(get:{s.error != nil},set:{if !$0{s.error=nil}})){
            Button("확인"){s.error=nil}
        } message:{Text(s.error ?? "")}
        .onChange(of:s.wantsSignals){_,_ in s.refresh()}
        .onChange(of:s.space){_,next in
            s.refresh()
            if next == .library {s.clock.pause()}
            if next != .studio {s.studio.clean=false}
        }
        .onDisappear { if let m=s.monitor { NSEvent.removeMonitor(m) }; s.clock.pause() }
        .sheet(isPresented:$s.devices){ DeviceSheet {url in s.ingest(url,copy:false)} }
        .sheet(isPresented:$s.exportSheet){
            ExportSheet(model:s.studio,clock:s.clock){ name,work in
                jobs.submit(name){report in try await work(report)}
            }
        }
    }
    var chrome:some View {
        let active=s.space
        return NavigationSplitView(columnVisibility:Binding(get:{(narrow && s.inspectors[active] == true) ? .detailOnly : (s.side[active] ?? .all)},set:{s.side[active]=$0; if narrow && $0 != .detailOnly {s.inspectors[active]=false}})){
            Group {
                switch active {
                case .library: CatalogSidebar(model:s.catalog)
                case .bench: BenchSidebar(model:s.bench,clock:s.clock){path in s.studio.addSignal(path);s.space = .studio}
                case .studio: StudioLayers(model:s.studio,clock:s.clock)
                }
            }.navigationSplitViewColumnWidth(min:180,ideal:225,max:380)
        } detail:{
            detail
                .safeAreaInset(edge:.top,spacing:0) {
                    UpdateNotice()
                    if let message=s.catalog.storageError {
                        Label(message,systemImage:"exclamationmark.triangle").foregroundStyle(.orange).padding(6)
                    }
                }
                .navigationTitle("naru studio")
                .navigationSubtitle(active == .library ? "Library" : s.title)
                .inspector(isPresented:Binding(get:{s.inspectors[active] ?? (active != .bench && !narrow)},set:{s.inspectors[active]=$0})){
                    Group {
                        switch active {
                        case .library: CatalogInspector(model:s.catalog)
                        case .bench: BenchInspector(model:s.bench,clock:s.clock)
                        case .studio: StudioInspector(model:s.studio,clock:s.clock)
                        }
                    }.inspectorColumnWidth(min:230,ideal:270,max:420)
                }
                .toolbar {
                    ToolbarItem(placement:.principal){
                        Picker("작업공간",selection:$s.space){
                            ForEach(Space.allCases){p in Text(p.rawValue).tag(p)}
                        }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("spaces")
                    }
                    ToolbarItemGroup(placement:.primaryAction) {
                        if active == .bench && !s.opened.isEmpty {
                            Menu("배치",systemImage:"rectangle.split.3x1"){
                                ForEach(Array(["카메라","다중 카메라","다중 그래프","영상과 그래프","주행 개요","저장한 배치"].enumerated()),id:\.offset){i,name in
                                    Button(name){s.bench.preset(i)}
                                }
                            }
                            Menu("패널 추가",systemImage:"plus"){
                                ForEach(BenchKind.allCases,id:\.rawValue){kind in Button(kind.title,systemImage:kind.icon){s.bench.add(kind)}}
                            }
                        }
                        if active == .studio && !s.opened.isEmpty {
                            Button("미리보기",systemImage:"eye"){s.preview()}.help("미리보기 · Esc로 편집 복귀")
                            Button("영상 내보내기",systemImage:"square.and.arrow.up"){s.exportSheet=true}
                        }
                        if active == .library {
                            Menu("가져오기",systemImage:"plus"){
                                Button("폴더 또는 파일 참조…"){s.choose(copy:false)}
                                Button("라이브러리로 복사…"){s.choose(copy:true)}
                                Button("기기에서 가져오기…"){s.devices=true}
                            }
                        } else if active == .bench {
                            Menu("데이터",systemImage:"externaldrive"){
                                Button("DBC 불러오기…"){s.selectDBC()}
                                if let drive=s.clock.drive {
                                    Text(drive.hasCaptureMapping ? "인코딩 인덱스 연결" : "동기화 미확인")
                                    ForEach(drive.media.issues,id:\.self){issue in Text(issue)}
                                    ForEach(drive.metadata.keys.sorted(),id:\.self){key in
                                        Text(key+" · "+(drive.metadata[key] ?? ""))
                                    }
                                }
                            }
                        }
                        JobMenu()
                        Button("속성",systemImage:"sidebar.right"){s.inspector.toggle()}
                    }
                }
        }
    }
    @ViewBuilder var detail:some View {
        if s.space == .library {
            CatalogView(model:s.catalog,open:s.open,index:{ ids in
                let catalog=s.catalog
                jobs.submit("무결성 검사 · \(ids.count)개"){ _ in try await catalog.verify(ids)}
            }).searchable(text:Binding(get:{s.catalog.query},set:{s.catalog.query=$0}),prompt:"주행 검색")
        } else if s.opened.isEmpty {
            ContentUnavailableView {
                Label("주행을 선택하세요",systemImage:"film.stack")
            } actions:{
                Button("Library 열기"){s.space = .library}.buttonStyle(.glassProminent)
            }
        } else {
            VStack(spacing:0){
                if s.space == .bench {BenchView(model:s.bench,clock:s.clock)}
                else { StudioCanvas(model:s.studio,clock:s.clock) }
                Divider()
                if s.clock.drive?.readyTimes == false && s.clock.panelError == nil {
                    OpeningTimeline(clock:s.clock)
                } else {
                    RouteTimeline(clock:s.clock,studio:s.space == .studio)
                }
            }
        }
    }
}

private struct OpeningTimeline:View {
    let clock:RouteClock
    var body:some View {
        HStack {
            Button(clock.playing ? "일시 정지":"재생",systemImage:clock.playing ? "pause.fill":"play.fill"){clock.toggle()}
                .labelStyle(.iconOnly)
            Text(clock.time,format:.number.precision(.fractionLength(2))).monospacedDigit()
            Slider(value:Binding(get:{clock.time},set:{clock.seek($0)}),in:0...max(1,clock.duration))
                .accessibilityLabel("주행 위치")
            Text("약 \(Int(clock.duration))초").foregroundStyle(.secondary)
        }.padding(12)
    }
}

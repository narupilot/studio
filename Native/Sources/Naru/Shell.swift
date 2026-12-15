import SwiftUI

extension FocusedValues {
    @Entry var session:Session?
}
@main struct NaruApp:App {
    @State var jobs=Jobs()
    @AppStorage("nightFixture") var night=false
    var body:some Scene {
        WindowGroup("naru studio") { Shell().environment(jobs) }
            .defaultSize(width:1240,height:800)
            .commands { StudioCommands() }
        Settings {
            Form {
                Toggle("야간 합성 영상",isOn:$night)
                Text("M1 · 모든 주행 및 작업은 합성 테스트입니다.").foregroundStyle(.secondary)
            }.padding().frame(width:340)
        }
    }
}
struct StudioCommands:Commands {
    @FocusedValue(\.session) var s
    var body:some Commands {
        CommandGroup(after:.newItem) {
            Button("선택한 주행 열기"){if let s {s.open(s.catalog.selected.sorted())}}
                .keyboardShortcut("o").disabled(s?.space != .library || s?.catalog.selected.isEmpty != false)
            Group {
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
    @State var s=Session()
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
            s.bindKeys(window:window)
            #if DEBUG
            if CommandLine.arguments.contains("--review"){ Review.run(s,window,jobs) }
            #endif
        })
        .alert("naru studio",isPresented:Binding(get:{s.error != nil},set:{if !$0{s.error=nil}})){
            Button("확인"){s.error=nil}
        } message:{Text(s.error ?? "")}
        .onChange(of:s.space){_,next in
            if next == .library {s.clock.pause()}
            if next != .studio {s.studio.clean=false}
        }
        .onDisappear { if let m=s.monitor { NSEvent.removeMonitor(m) }; s.clock.pause() }
        .sheet(isPresented:$s.exportSheet){
            VStack(alignment:.leading,spacing:16){
                Text("내보내기 테스트").font(.title2)
                Text(summary).monospacedDigit()
                Text("합성 작업의 진행, 취소, 복구를 확인합니다. 영상 파일은 생성되지 않습니다.")
                HStack {
                    Spacer()
                    Button("닫기"){s.exportSheet=false}.keyboardShortcut(.cancelAction)
                    Button("시뮬레이션 시작"){jobs.start("내보내기 · "+s.title,summary);s.exportSheet=false}.keyboardShortcut(.defaultAction)
                }
            }.padding(24)
        }
    }
    var summary:String {
        let range=s.clock.output
        return "1920 × 1080 · \(s.studio.items.count)개 레이어 · \(range.lowerBound.formatted())–\(range.upperBound.formatted())초"
    }
    var chrome:some View {
        let active=s.space
        return NavigationSplitView(columnVisibility:Binding(get:{(narrow && s.inspectors[active] == true) ? .detailOnly : (s.side[active] ?? .all)},set:{s.side[active]=$0; if narrow && $0 != .detailOnly {s.inspectors[active]=false}})){
            Group {
                switch active {
                case .library: CatalogSidebar(model:s.catalog)
                case .bench: BenchSidebar(model:s.bench){path in s.studio.addSignal(path);s.space = .studio}
                case .studio: StudioLayers(model:s.studio)
                }
            }.navigationSplitViewColumnWidth(min:180,ideal:225,max:380)
        } detail:{
            detail
                .navigationTitle("naru studio")
                .navigationSubtitle(active == .library ? "M1 · 합성 데이터" : "합성 · "+s.title)
                .inspector(isPresented:Binding(get:{s.inspectors[active] ?? (active != .bench && !narrow)},set:{s.inspectors[active]=$0})){
                    Group {
                        switch active {
                        case .library: CatalogInspector(model:s.catalog)
                        case .bench: BenchInspector(model:s.bench)
                        case .studio: StudioInspector(model:s.studio)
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
                            Button("내보내기 테스트",systemImage:"square.and.arrow.up"){s.exportSheet=true}
                        }
                        trials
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
                jobs.start("색인 · \(ids.count)개","색인 테스트 완료"){catalog.update(ids){$0.indexed=true}}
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
                RouteTimeline(clock:s.clock,studio:s.space == .studio)
            }
        }
    }
    var trials:some View {
        Menu("합성 테스트",systemImage:"flask"){
            if s.space == .library {
                Button("합성 주행 가져오기"){
                    let c=s.catalog
                    jobs.start("가져오기","합성 주행 1개 추가"){c.appendFixture()}
                }
                Menu("테스트 목록 초기화"){
                    ForEach([0,1,100,1200],id:\.self){n in Button("\(n)개"){s.catalog.load(n)}}
                }
            } else {
                Toggle("다음 저장 실패",isOn:$s.failSave)
                if s.space == .studio { Button("객체 40개 예제"){s.studio.loadExample(count:40)} }
            }
            Toggle("다음 테스트 작업 실패",isOn:Binding(get:{jobs.failNext},set:{jobs.failNext=$0}))
        }
    }
}

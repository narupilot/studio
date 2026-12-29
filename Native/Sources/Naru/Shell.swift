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
        CommandGroup(after:.textEditing) {
            Button("검색") {
                if !WorkspaceSearch.focus(in:NSApp.keyWindow?.contentView),let s,s.space == .bench {
                    s.side[.bench] = .all
                    if s.compact {s.inspector=false}
                    DispatchQueue.main.async { _=WorkspaceSearch.focus(in:NSApp.keyWindow?.contentView) }
                }
            }.keyboardShortcut("f").disabled(s==nil || s?.space == .studio || (s?.space == .bench && s?.opened.isEmpty == true))
        }
        CommandGroup(after:.sidebar) {
            Button("사이드바 전환"){s?.toggleSidebar()}.keyboardShortcut("s",modifiers:[.control,.command])
        }
        CommandMenu("작업공간") {
            ForEach(Array(Space.allCases.enumerated()),id:\.offset){ i,space in
                Button(space.rawValue){s?.space=space}.keyboardShortcut(KeyEquivalent(Character(String(i+1))))
            }
            Divider()
            Button("속성 패널 전환"){s?.inspector.toggle()}.keyboardShortcut("i",modifiers:[.command,.option])
            Button("DBC 불러오기…"){s?.selectDBC()}.disabled(s?.space != .bench || s?.opened.isEmpty != false || s?.singleVideo == true)
            Button("패널 최대화 / 복원"){s?.bench.maximize()}.keyboardShortcut(.return).disabled(s?.space != .bench || s?.opened.isEmpty != false)
            Button("전체 화면 미리보기"){s?.preview(full:true)}.disabled(s?.space != .studio || s?.opened.isEmpty != false)
        }
    }
}
struct Shell:View {
    @State var s:Session
    init(catalog:CatalogModel){_s=State(initialValue:Session(catalog:catalog))}
    @Environment(Jobs.self) var jobs
    var body:some View {
        chrome
        .frame(minWidth:800,minHeight:520)
        .onGeometryChange(for:Bool.self){$0.size.width < 1160} action:{ s.compact=$0 }
        .focusedSceneValue(\.session,s)
        .background(WindowReader { window in
            s.jobs=jobs; s.bindKeys(window:window)
            if s.catalog.isLive && NaruApp.reviewStorage == nil {UpdateCenter.shared.register(s)}
            #if DEBUG
            if CommandLine.arguments.contains("--review"){ Review.run(s,window,jobs) }
            if (CommandLine.arguments.contains("--check-route") || CommandLine.arguments.contains("--measure-open")){ RouteReview.start(s,window) }
            #endif
        })
        .alert("naru studio",isPresented:Binding(get:{s.error != nil},set:{if !$0{s.error=nil}})){
            Button("확인"){s.error=nil}
        } message:{Text(s.error ?? "")}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
            s.clock.mount.flush()
            s.catalog.finishQueuedWrites()
        }
        .onDisappear { if let m=s.monitor { NSEvent.removeMonitor(m) }; s.clock.pause(); s.clock.mount.flush() }
        .sheet(isPresented:$s.devices){ DeviceSheet {url in s.ingest(url,copy:false)} }
        .sheet(isPresented:$s.exportSheet){
            ExportSheet(model:s.studio,clock:s.clock){ name,work in
                jobs.submit(name){report in try await work(report)}
            }
        }
    }
    private var chrome:some View {
        WorkspaceWindow(session:s,jobs:jobs)
            .ignoresSafeArea(.container,edges:.top)
    }
}

struct WorkspaceInspector:View {
    let s:Session
    var body:some View {
        // A collapsed NSSplitViewItem keeps its hosting controller alive.
        // Unmount the content so a hidden inspector cannot subscribe to time.
        if s.showsInspector {
            switch s.space {
            case .library: CatalogInspector(model:s.catalog)
            case .bench: ScrollView {BenchInspector(model:s.bench,clock:s.clock)}
            case .studio: StudioInspector(model:s.studio,clock:s.clock)
            }
        }
    }
}
struct WorkspaceSidebar:View {
    let s:Session
    var body:some View {
            if s.showsSidebar {
                switch s.space {
                case .library: CatalogSidebar(model:s.catalog)
                case .bench:
                    VStack(spacing:0) {
                        BenchSidebar(model:s.bench,clock:s.clock){path in s.studio.addSignal(path);s.space = .studio}
                            .clipped()
                        if !s.opened.isEmpty {
                            Divider()
                            HStack {
                                if !s.singleVideo {
                                    Button("DBC 불러오기…"){s.selectDBC()}.help("CAN 신호 정의 불러오기")
                                }
                                Spacer()
                                RouteDetails(session:s).labelStyle(.iconOnly)
                            }.buttonStyle(.borderless).controlSize(.small).padding(10)
                        }
                    }
                case .studio: StudioLayers(model:s.studio,clock:s.clock)
                }
            }
    }
}
struct WorkspaceContent:View {
    let s:Session
    var body:some View {
        VStack(spacing:0) {
            if !s.clean {
                UpdateNotice()
                if let message=s.catalog.storageError {
                    Label(message,systemImage:"exclamationmark.triangle").foregroundStyle(.orange).padding(6)
                }
            }
            content
        }
    }
    @ViewBuilder private var content:some View {
        if s.space == .library {
            CatalogView(model:s.catalog,open:s.open,index:{ ids in
                let catalog=s.catalog
                s.jobs.submit("무결성 검사 · \(ids.count)개"){ _ in try await catalog.verify(ids)}
            },choose:{s.choose(copy:UserDefaults.standard.bool(forKey:"copyImport"))})
        } else if s.opened.isEmpty {
            ContentUnavailableView {
                Label("주행을 선택하세요",systemImage:"film.stack")
            } actions:{
                Button("Library 열기"){s.space = .library}.buttonStyle(.glassProminent)
            }
        } else {
            VStack(spacing:0){
                if s.space == .bench {BenchView(model:s.bench,clock:s.clock)}
                else {
                    StudioCanvas(model:s.studio,clock:s.clock)
                        .onTapGesture(count:2){if s.clean {s.preview()}}
                }
                if !s.clean {
                    Divider()
                    RouteTimeline(clock:s.clock,studio:s.space == .studio)
                }
            }
        }
    }
}

private struct RouteDetails:View {
    let session:Session
    @State private var showing=false
    var body:some View {
        Button("주행 정보",systemImage:"info.circle") {showing.toggle()}
            .help("주행 정보 및 DBC")
            .popover(isPresented:$showing) {
                RouteDetailsContent(session:session)
            }
    }
}
private struct RouteDetailsContent:View {
    let session:Session
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Label("주행 정보",systemImage:"info.circle").font(.headline)
            Text(session.title).font(.callout).textSelection(.enabled)
            if let drive=session.clock.drive {
                if let metadata=drive.slices.first(where:{$0.id==drive.focus}) {
                    Text("현재 구간").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    let info=metadata.info
                    ForEach(["deviceType","version","carFingerprint","gitBranch","gitCommit","originNS","eventCount"],id:\.self){key in
                        if let value=info[key] {LabeledContent(key,value:value).lineLimit(1).truncationMode(.middle)}
                    }
                    let hasCapture = !metadata.captures.isEmpty && metadata.captures.allSatisfy{$0.sof>0}
                    Text(hasCapture ? "카메라 촬영 시각 기준" : "촬영 시각 미확인").foregroundStyle(.secondary)
                    if !metadata.complete {Text("주행을 읽는 중").font(.caption)}
                }
                ForEach(drive.media.issues,id:\.self) {issue in Text(issue).foregroundStyle(.orange)}
            }
            Divider()
            if let source=session.dbc {Text(source.lastPathComponent).font(.caption)}
            if !session.singleVideo { Button("DBC 불러오기…"){session.selectDBC()} }
        }.font(.callout).padding(16).frame(width:325)
    }
}

import SwiftUI

/// Built alongside the log window, never by the view during playback.
final class SignalDirectory: Sendable {
    struct Group: Identifiable, Sendable {
        let id:String
        let entries:[BenchSignal]
    }
    let fields:[BenchSignal]
    let groups:[Group]
    let byPath:[String:BenchSignal]
    init(_ fields:[BenchSignal]) {
        self.fields=fields
        let grouped=Dictionary(grouping:fields,by:\.group)
        groups=grouped.keys.sorted().map{Group(id:$0,entries:grouped[$0] ?? [])}
        byPath=Dictionary(fields.map{($0.path,$0)},uniquingKeysWith:{a,_ in a})
    }
    static let example=SignalDirectory(BenchSignal.all)
    static let empty=SignalDirectory([])
    func filter(_ query:String)->[BenchSignal] {
        let terms=query.lowercased().split(whereSeparator:\.isWhitespace)
        guard !terms.isEmpty else{return fields}
        return fields.filter { field in
            let line=(field.path+" "+field.title+" "+field.unit).lowercased()
            return terms.allSatisfy {line.contains($0)}
        }
    }
}

private struct Query:Equatable {
    let directory:ObjectIdentifier
    let text:String
}
private struct SignalSearch<Row:View>:View {
    let directory:SignalDirectory
    let query:String
    let row:(BenchSignal)->Row
    @State private var results:[BenchSignal]=[]
    @State private var completed:Query?
    var body:some View {
        let key=Query(directory:ObjectIdentifier(directory),text:query)
        LazyVStack(alignment:.leading,spacing:1) {
            if key==completed {
                if results.isEmpty {Text("일치하는 신호 없음").foregroundStyle(.secondary).padding(6)}
                ForEach(results) {signal in row(signal)}
            } else { ProgressView().controlSize(.small).padding(8) }
        }
        .task(id:key) {
            if !query.isEmpty {do {try await Task.sleep(for:.milliseconds(70))} catch {return}}
            let match=await Task.detached(priority:.userInitiated){directory.filter(key.text)}.value
            guard !Task.isCancelled else{return}
            results=match;completed=key
        }
    }
}

struct SignalChooser: View {
    let title:String
    let directory:SignalDirectory
    @Binding var selection:String
    var optional=false
    @State private var open=false
    var body:some View {
        LabeledContent(title) {
            Button {open=true} label:{
                HStack {
                    Text(selection.isEmpty ? "선택 안 함" : selection)
                        .font(.system(.callout,design:.monospaced)).lineLimit(1).truncationMode(.middle)
                    Image(systemName:"chevron.up.chevron.down").imageScale(.small)
                }
            }.help(selection).popover(isPresented:$open) {
                SignalPicker(directory:directory,optional:optional) {selection=$0;open=false}
            }
        }
    }
}

struct SignalPicker:View {
    let directory:SignalDirectory
    var optional=false
    var included=Set<String>()
    let select:(String)->Void
    @State private var query=""
    @FocusState private var focus:Bool
    var body:some View {
        VStack(spacing:8) {
            TextField("신호 또는 경로 검색",text:$query).textFieldStyle(.roundedBorder).focused($focus).accessibilityIdentifier("signal.search").reviewControl("signal.search")
                .onSubmit {if let first=directory.filter(query).first {select(first.path)}}
            if optional {Button("선택 안 함"){select("")}}
            Divider()
            ScrollView {
                SignalSearch(directory:directory,query:query) {field in
                    Button {select(field.path)} label:{
                        HStack(spacing:5) {
                            if !included.isEmpty {
                                Image(systemName:included.contains(field.path) ? "checkmark":"plus")
                                    .accessibilityLabel(included.contains(field.path) ? "표시 중":"추가")
                                    .foregroundStyle(included.contains(field.path) ? Color.accentColor:Color.secondary)
                            }
                            Text(field.path).lineLimit(1).truncationMode(.middle)
                                .font(.system(.caption,design:.monospaced))
                            Spacer()
                            Text(field.unit).font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle()).padding(.vertical,5)
                    }.buttonStyle(.plain).help(field.path).accessibilityIdentifier("signal."+field.path)
                        .reviewControl("signal."+field.path)
                }
            }
        }.padding(12).frame(width:365,height:380).onAppear {focus=true}
    }
}

struct BenchSidebar: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var sendToStudio: (String) -> Void
    @State private var expanded=Set<String>()
    private var directory:SignalDirectory {clock.directory}
    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text("신호").font(.headline)
                Spacer()
                if !directory.fields.isEmpty {
                    Text(directory.fields.count,format:.number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            WorkspaceSearch(prompt:"신호 또는 경로 검색",text:$model.search)
            ScrollView {
                if clock.drive?.hasLogs == false {
                    Text("영상만 열었습니다. 신호를 보려면 원본 로그와 영상이 함께 있는 주행 폴더를 가져오세요.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if !model.search.isEmpty {
                    SignalSearch(directory:directory,query:model.search,row:row)
                } else if directory.fields.isEmpty {
                    if let error=clock.panelError {Text(error).font(.caption)}
                    else if clock.drive?.pendingSignals==true || clock.drive?.partial==true {
                        ProgressView().controlSize(.small).padding()
                    } else { Text("기록된 신호 없음").foregroundStyle(.secondary).font(.callout) }
                } else {
                    LazyVStack(alignment:.leading,spacing:2) {
                        let paths=model.root.ids.flatMap {model.panels[$0]?.paths ?? []}
                        section("그래프에 표시 중",paths:paths)
                        section("즐겨찾기",paths:model.favorites)
                        section("최근 사용",paths:model.recent.filter{!paths.contains($0)})
                        heading("메시지")
                        ForEach(directory.groups) { group in
                            DisclosureGroup(isExpanded:Binding(get:{expanded.contains(group.id)},set:{value in
                                if value {expanded.insert(group.id)} else {expanded.remove(group.id)}
                            })) {
                                if expanded.contains(group.id) {
                                    LazyVStack(alignment:.leading,spacing:0) {
                                        ForEach(group.entries){field in row(field)}
                                    }
                                }
                            } label:{
                                HStack {
                                    Text(group.id).lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength:2)
                                    Text(group.entries.count,format:.number).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }
                            .font(.system(size:12,weight:.medium)).padding(.vertical,4)
                        }
                    }
                }
            }
        }.padding(.horizontal,12).padding(.top,10)
        #if DEBUG
        .onAppear {LoadMetrics.signpost("sidebar")}
        #endif
    }

    private func heading(_ text:String)->some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top,9).padding(.bottom,2)
    }
    @ViewBuilder private func section(_ label:String,paths:[String])->some View {
        let fields=Array(NSOrderedSet(array:paths)).compactMap {($0 as? String).flatMap{directory.byPath[$0]}}
        if !fields.isEmpty {
            heading(label)
            ForEach(fields) {row($0)}
        }
    }
    private func row(_ signal:BenchSignal)->some View {
        let showing=model.activeGraph.flatMap { model.panels[$0]?.paths.contains(signal.path)==true ? $0:nil }
        return HStack(spacing:5) {
            VStack(alignment:.leading,spacing:1) {
                Text(signal.title).font(.system(size:12,weight:.medium)).lineLimit(1).truncationMode(.middle)
                if !signal.unit.isEmpty || !model.search.isEmpty {
                    Text(signal.path+(signal.unit.isEmpty ? "" : " · "+signal.unit))
                        .font(.system(size:10,design:.monospaced)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength:0)
            Button {model.favorite(signal.path)} label:{
                Image(systemName:model.favorites.contains(signal.path) ? "star.fill":"star")
            }.accessibilityLabel("즐겨찾기 전환").help("즐겨찾기")
            Button {
                if let showing {model.removeSignal(signal.path,from:showing)}
                else {model.addSignal(signal.path,directory:directory)}
            } label:{
                Image(systemName:showing == nil ? "plus":"minus.circle")
                    .foregroundStyle(showing == nil ? Color.primary:Color.accentColor)
                    .frame(width:18,height:18).contentShape(Rectangle())
            }
            .accessibilityLabel(showing == nil ? "그래프에 추가":"그래프에서 제거")
            .help(showing == nil ? "그래프에 추가":"그래프에서 제거")
        }.buttonStyle(.plain).padding(.vertical,5).help(signal.path)
        .contentShape(Rectangle())
        .onDrag { NSItemProvider(object: ("bench-signal:" + signal.path) as NSString) }
        .onTapGesture(count: 2) { model.addSignal(signal.path, directory: directory) }
        .contextMenu {
            if let showing {Button("그래프에서 제거") {model.removeSignal(signal.path,from:showing)}}
            else {Button("그래프에 추가") { model.addSignal(signal.path, directory: directory) }}
            Button("새 그래프에 추가") { model.add(.graph, path: signal.path) }
            Button("Studio에 추가") { sendToStudio(signal.path) }
            Button("즐겨찾기 전환") { model.favorite(signal.path) }
        }
    }
}

/// Only the values refresh at the display cadence. Rebuilding the form while
/// playing interferes with the picker, sliders and text focus.
private struct FrameReadout:View {
    let clock:RouteClock
    let source:String
    var body:some View {
        if let drive=clock.drive {
            if let frame=drive.media.nearestStamp(source,at:clock.time) {
                LabeledContent(frame.captureNS != nil ? "프레임 ID" : "촬영 시각 미확인", value:String(frame.frameID))
                LabeledContent("재생 위치 대비",value:String(format:"%+.1f ms",(frame.t-clock.time)*1000))
                    .monospacedDigit().help("시간축에서 고른 프레임과 재생 위치의 차이입니다. 센서 간 절대 오차는 별도 검증이 필요합니다.")
            } else {Text("대응 프레임 없음").foregroundStyle(.secondary)}
        }
    }
}

struct BenchInspector: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    private var panel: BenchPanel? { model.selected.flatMap { model.panels[$0] } }
    private func binding<T>(_ key: WritableKeyPath<BenchPanel, T>, fallback: T) -> Binding<T> {
        Binding(get: { panel?[keyPath: key] ?? fallback }, set: { value in
            guard let id = model.selected else { return }
            model.panels[id]?[keyPath: key] = value
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("패널 설정", systemImage: "slider.horizontal.3").font(.headline)
            if let panel {
                Text(panel.kind.title).font(.system(size: 13, weight: .semibold))
                switch panel.kind {
                case .camera:
                    Toggle("전방 버드아이",isOn:Binding(get:{panel.showsInference},set:{model.birdView($0,in:panel.id)}))
                    if panel.showsInference {
                        InferenceInspector(settings:binding(\.inferenceSettings,fallback:.camera),clock:clock)
                    } else {
                    Picker("카메라", selection: binding(\.source, fallback: "Road")) {
                        ForEach(["Road", "Wide", "Driver","QCamera"], id: \.self) { Text($0).tag($0) }
                    }
                    if clock.drive == nil {
                        Picker("카메라 상태", selection: binding(\.cameraState, fallback: .live)) {
                            ForEach(BenchCameraState.allCases, id: \.self) { state in Text(state.title).tag(state) }
                        }
                    }
                    if clock.drive != nil {
                        FrameReadout(clock:clock,source:panel.source)
                        Toggle("openpilot 상태 HUD", isOn: Binding(get: { panel.statusHUD == true }, set: { value in
                            if let id = model.selected { model.panels[id]?.statusHUD = value }
                        }))
                    }
                    Toggle("실제 픽셀",isOn:Binding(get:{panel.pixels == true},set:{value in
                        if let id=model.selected {model.panels[id]?.pixels=value;model.panels[id]?.zoom=1}
                    }))
                    Toggle("화면 채우기", isOn: binding(\.fill, fallback: false)).disabled(panel.pixels == true)
                    Text("확대율 \(panel.zoom, specifier: "%.1f")×").font(.caption)
                    Slider(value: binding(\.zoom, fallback: 1), in: 1...4, step: 0.1)
                    if CameraOverlay.supports(panel.source),clock.drive?.hasLogs == true || panel.overlays.enabled {
                        Divider()
                        CameraOverlayControls(settings:binding(\.overlays,fallback:.init()),clock:clock,source:panel.source)
                    }
                    }
                case .graph:
                    Text("표시 신호").font(.caption).foregroundStyle(.secondary)
                    ForEach(panel.paths, id: \.self) { path in
                        HStack {
                            Text(path).font(.system(size: 10, design: .monospaced))
                            Spacer()
                            Button {
                                model.removeSignal(path, from: panel.id)
                            } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain).accessibilityLabel("\(path) 제거")
                        }
                    }
                    Text("단위가 같으면 같은 축을 씁니다. 세 번째 단위는 새 그래프로 분리합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                case .map:
                    Text("경로를 클릭하면 해당 시점으로 이동합니다. 여러 번 지난 곳은 이동할 시점을 선택하세요.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("GPS 위치가 없으면 기기 속도와 자세로 계산한 상대 경로를 표시합니다. 오차가 누적되며 위치가 끊기면 새 구간을 시작합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let trace=clock.trace.value {
                        LabeledContent("GPS 기록",value:trace.hasGPS ? "있음":"없음")
                        LabeledContent("상대 경로",value:"연속 구간 \(trace.legs.count)개")
                        if !trace.hasGPS && clock.trace.busy {Text("다른 구간 확인 중…").font(.caption)}
                        if trace.hasGPS {Text("Apple 지도는 패널에서 지도 배경을 켤 때만 연결합니다.").font(.caption).foregroundStyle(.secondary)}
                    }
                case .prediction:
                    InferenceInspector(settings:binding(\.inferenceSettings,fallback:.init()),clock:clock)
                case .can:
                    Text("원시 CAN 및 송신 프레임을 검색하고 시간으로 이동합니다.").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Button(model.maximized == nil ? "패널 최대화" : "패널 복원") { model.maximize() }
                Button("패널 복제") { if let id = model.selected { model.duplicate(id) } }
                Button("패널 제거", role: .destructive) { if let id = model.selected { model.remove(id) } }
            } else { Text("패널을 선택하세요.").foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        .padding(12)
    }
}

import SwiftUI
import UniformTypeIdentifiers

struct BenchView: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var body: some View {
        GeometryReader { _ in
            if let id = model.maximized, model.panels[id] != nil {
                BenchPanelView(model: model, clock: clock, id: id)
            } else {
                BenchTreeView(model: model, clock: clock, node: model.root)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        #if DEBUG
        .onAppear {LoadMetrics.bench()}
        #endif
        .alert("작업 공간", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("확인", role: .cancel) { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }
}

private struct BenchTreeView: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var node: BenchNode
    var body: some View {
        switch node {
        case .leaf(let id):
            AnyView(BenchPanelView(model: model, clock: clock, id: id))
        case .split(let id, let vertical, let fraction, let a, let b):
            AnyView(GeometryReader { geo in
                let ma = a.minimum(panels: model.panels)
                let mb = b.minimum(panels: model.panels)
                let total = vertical ? geo.size.height : geo.size.width
                let minA = vertical ? ma.height : ma.width
                let minB = vertical ? mb.height : mb.width
                let crossNeeded = vertical ? max(ma.width, mb.width) : max(ma.height, mb.height)
                let cross = vertical ? geo.size.width : geo.size.height
                if total < minA + minB + 7 || cross < crossNeeded {
                    VStack(spacing: 0) {
                        HStack(spacing: 4) {
                            tab(a, title: "1", active: a.ids.contains(model.selected ?? UUID()))
                            tab(b, title: "2", active: b.ids.contains(model.selected ?? UUID()))
                            Spacer(minLength: 0)
                        }.padding(4).background(Color.secondary.opacity(0.1))
                        let showA = !(model.selected.map { b.ids.contains($0) } ?? false)
                        BenchTreeView(model: model, clock: clock, node: showA ? a : b)
                    }
                } else {
                    let first = min(total - 7 - minB, max(minA, (total - 7) * fraction))
                    Group {
                        if vertical {
                            VStack(spacing: 0) {
                                BenchTreeView(model: model, clock: clock, node: a).frame(height: first)
                                divider(id, vertical: true, total: total)
                                BenchTreeView(model: model, clock: clock, node: b)
                            }
                        } else {
                            HStack(spacing: 0) {
                                BenchTreeView(model: model, clock: clock, node: a).frame(width: first)
                                divider(id, vertical: false, total: total)
                                BenchTreeView(model: model, clock: clock, node: b)
                            }
                        }
                    }.coordinateSpace(name: id)
                }
            })
        }
    }
    private func tab(_ node: BenchNode, title: String, active: Bool) -> some View {
        let name = node.ids.compactMap { model.panels[$0]?.kind.title }.joined(separator: " · ")
        return Button {
            if let id = node.ids.first { model.select(id) }
        } label: {
            Text("\(title)  \(name)").font(.system(size: 11, weight: active ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(active ? Color.accentColor.opacity(0.17) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain)
    }
    private func divider(_ id: UUID, vertical: Bool, total: CGFloat) -> some View {
        Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.65))
            .frame(width: vertical ? nil : 7, height: vertical ? 7 : nil)
            .overlay {
                Capsule().fill(Color.secondary.opacity(0.65))
                    .frame(width: vertical ? 32 : 2, height: vertical ? 2 : 32)
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() }
                else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(id)).onChanged { value in
                let position = vertical ? value.location.y : value.location.x
                model.resize(id, Double((position - 3.5) / max(1, total - 7)))
            })
    }
}

private struct BenchPanelView: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var id: UUID
    @State private var edge: BenchEdge?
    private var settings:Binding<InferenceSettings> {
        Binding(get:{model.panels[id]?.inferenceSettings ?? .init()},set:{model.panels[id]?.inferenceSettings=$0})
    }
    private var overlays: Binding<CameraOverlay> {
        Binding(get:{model.panels[id]?.overlays ?? .init()},set:{model.panels[id]?.overlays=$0})
    }
    private func resetCamera(fill:Bool) {
        model.panels[id]?.zoom=1;model.panels[id]?.panX=0;model.panels[id]?.panY=0
        model.panels[id]?.pixels=false;model.panels[id]?.fill=fill
    }
    var body: some View {
        GeometryReader { geometry in
        if let panel = model.panels[id] {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        .onDrag { NSItemProvider(object: ("bench-panel:" + id.uuidString) as NSString) }
                    Image(systemName: panel.kind.icon).foregroundStyle(model.selected == id ? Color.accentColor : .secondary)
                    if panel.kind == .camera {
                        Menu {
                            Toggle("전방 버드아이",isOn:Binding(get:{panel.showsInference},set:{model.birdView($0,in:id)}))
                            Divider()
                            Picker("카메라",selection:Binding(get:{panel.showsInference ? "":panel.source},set:{source in
                                model.birdView(false,in:id)
                                model.panels[id]?.source=source
                                model.panels[id]?.zoom=1
                                model.panels[id]?.panX=0;model.panels[id]?.panY=0
                            })) {
                                ForEach(Capture.names,id:\.self) {name in
                                    Text(name).tag(name)
                                }
                            }.pickerStyle(.inline)
                            if !panel.showsInference {
                            Divider()
                            Button("화면에 맞춤"){resetCamera(fill:false)}
                            Button("화면 채우기"){resetCamera(fill:true)}
                            Button("실제 픽셀"){resetCamera(fill:false);model.panels[id]?.pixels=true}
                            Toggle("주행 상태 표시",isOn:Binding(get:{panel.statusHUD==true},set:{model.panels[id]?.statusHUD=$0}))
                            }
                        } label:{Text(panel.showsInference ? "전방 버드아이":panel.source).fontWeight(.semibold)}
                        .menuStyle(.borderlessButton).fixedSize().help("카메라와 화면 비율")
                        if !panel.showsInference, CameraOverlay.supports(panel.source),clock.drive?.hasLogs == true || panel.overlays.enabled {
                            CameraTools(settings:overlays,clock:clock,source:panel.source)
                        }
                        if !panel.showsInference,clock.drive?.media.unconfirmedCapture.contains(panel.source) == true {
                            ViewThatFits(in: .horizontal) {
                                Label("촬영 시각 미확인", systemImage: "clock.badge.exclamationmark").fixedSize()
                                Image(systemName: "clock.badge.exclamationmark")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityElement(children: .ignore).accessibilityLabel("촬영 시각 미확인")
                            .help("영상의 재생 위치를 사용합니다. 로그와의 촬영 시각 대응은 확인되지 않았습니다.")
                        }
                    } else {
                        Text(panel.kind.title).font(.system(size:12,weight:.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Button { model.select(id); model.maximize() } label: {
                        Image(systemName: model.maximized == id ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    }.help("최대화 또는 복원")
                    Menu {
                        Button("복제") { model.duplicate(id) }
                        Button("제거", role: .destructive) { model.remove(id) }
                    } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 10).frame(height: 29)
                .background(Color(nsColor:.windowBackgroundColor))
                .contentShape(Rectangle())
                .onTapGesture { model.select(id) }
                Divider()
                Group {
                    if panel.kind != .camera && (panel.kind != .graph || clock.overview.primary == nil) && (panel.kind != .map || clock.drive?.readyTimes != true),let message=clock.panelError {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                    } else if panel.kind != .camera && (panel.kind != .graph || clock.overview.primary == nil) && (panel.kind == .map ? clock.drive?.readyTimes == false : clock.drive?.pendingSignals == true) {
                        ProgressView(panel.kind == .map ? "경로 준비 중":"신호 준비 중").controlSize(.small)
                    } else {switch panel.kind {
                    case .camera:
                        if panel.showsInference {
                            PredictionPanel(clock:clock,settings:settings)
                        } else if clock.drive == nil && panel.cameraState != .live {
                            ContentUnavailableView(panel.cameraState.title, systemImage: panel.cameraState.icon,
                                description: Text("패널 설정에서 카메라 상태를 변경하세요."))
                        } else if ["Road", "Wide", "Driver","QCamera"].contains(panel.source) {
                            BenchCamera(model: model, clock: clock, id: id, panel: panel)
                        } else {
                            ContentUnavailableView("카메라 연결 오류", systemImage: "video.slash", description: Text("패널 설정에서 카메라를 다시 선택하세요."))
                        }
                    case .graph:
                        if clock.drive?.hasLogs == false && clock.overview.primary == nil {
                            Label("주행 로그가 없어 그래프를 표시할 수 없습니다.", systemImage: "waveform.path.ecg")
                                .font(.callout).foregroundStyle(.secondary).padding(8)
                        } else {
                            SignalPlot(clock: clock, paths: panel.paths, addSignal: { path in
                                model.addSignal(path, to: id, directory: clock.directory)
                            }, removeSignal: { path in
                                model.removeSignal(path, from: id)
                            })
                            .padding(.horizontal,8).padding(.vertical,5)
                        }
                    case .prediction: PredictionPanel(clock:clock,settings:settings)
                    case .can:
                        BenchCANPanel(clock: clock)
                    case .map:
                        RouteMap(clock:clock,mode:Binding(get:{model.panels[id]?.pathMode ?? .auto},
                            set:{model.panels[id]?.pathMode=$0}))
                            .id(clock.drive.map{ObjectIdentifier($0.plan)}).padding(7)
                    }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { model.select(id) })
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .overlay {
                if model.selected == id {
                    Rectangle().fill(Color.accentColor).frame(width:2,height:20).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading).padding(.top,4).allowsHitTesting(false)
                }
            }
            .overlay {
                GeometryReader { geo in
                    if let edge {
                        let size = geo.size
                        let w = edge.vertical ? size.width : size.width / 2
                        let h = edge.vertical ? size.height / 2 : size.height
                        Rectangle().fill(Color.accentColor.opacity(0.23))
                            .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
                            .frame(width: w, height: h)
                            .position(x: edge == .left ? w/2 : edge == .right ? size.width-w/2 : size.width/2,
                                      y: edge == .top ? h/2 : edge == .bottom ? size.height-h/2 : size.height/2)
                    }
                }.allowsHitTesting(false)
            }
            .onDrop(of: [UTType.text], delegate: BenchDrop(model: model, clock: clock, target: id, size: geometry.size, edge: $edge))
        }
        }
    }
}

private struct BenchDrop: DropDelegate {
    var model: BenchModel
    var clock: RouteClock
    var target: UUID
    var size: CGSize?
    @Binding var edge: BenchEdge?
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let s = size ?? CGSize(width: 300, height: 240)
        let x = info.location.x / max(1, s.width), y = info.location.y / max(1, s.height)
        let d: [(BenchEdge, CGFloat)] = [(.left, x), (.right, 1-x), (.top, y), (.bottom, 1-y)]
        edge = d.min { $0.1 < $1.1 }?.0
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { edge = nil }
    func performDrop(info: DropInfo) -> Bool {
        let chosen = edge ?? .right
        edge = nil
        guard let provider = info.itemProviders(for: [UTType.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let value = object as? String else { return }
            Task { @MainActor in
                if value.hasPrefix("bench-panel:"), let id = UUID(uuidString: String(value.dropFirst(12))) {
                    model.dock(id, onto: target, edge: chosen)
                } else if value.hasPrefix("bench-signal:") {
                    let path = String(value.dropFirst(13))
                    if BenchSignal.available(clock).contains(where: { $0.path == path }) { model.addSignal(path, to: target, directory: clock.directory) }
                }
            }
        }
        return true
    }
}

private struct BenchCamera: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var id: UUID
    var panel: BenchPanel
    @Environment(\.displayScale) var scale
    @State private var dragOrigin: CGSize?
    @State private var nativeSize=CGSize(width:1920,height:1080)
    var body: some View {
        GeometryReader { geo in
            let sx=geo.size.width/nativeSize.width, sy=geo.size.height/nativeSize.height
            let base = panel.pixels == true ? 1/scale : panel.fill ? max(sx,sy) : min(sx,sy)
            let w = base * nativeSize.width * panel.zoom
            let h = base * nativeSize.height * panel.zoom
            ZStack {
                Color.black
                PlaybackCamera(clock: clock, source: panel.source, overlay:panel.activeOverlay, nativeSize:$nativeSize)
                    .frame(width: w, height: h)
                    .position(x: geo.size.width / 2 + panel.panX, y: geo.size.height / 2 + panel.panY)
                if panel.statusHUD == true, let drive = clock.drive {
                    BenchStatusHUD(clock: clock, drive: drive)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(8).allowsHitTesting(false)
                }
            }
            .clipped().contentShape(Rectangle())
            .gesture(DragGesture().onChanged { value in
                if dragOrigin == nil { dragOrigin = CGSize(width: panel.panX, height: panel.panY) }
                model.panels[id]?.panX = (dragOrigin?.width ?? 0) + value.translation.width
                model.panels[id]?.panY = (dragOrigin?.height ?? 0) + value.translation.height
            }.onEnded { _ in dragOrigin = nil })
            .overlay(alignment: .bottomTrailing) {
                if panel.panX != 0 || panel.panY != 0 || panel.zoom != 1 {
                Button {
                    model.panels[id]?.zoom = 1; model.panels[id]?.panX = 0; model.panels[id]?.panY = 0
                } label: { Image(systemName: "arrow.counterclockwise") }
                .buttonStyle(.glass).padding(8)
                .help("화면 위치 초기화")
                }
            }
        }
    }
}

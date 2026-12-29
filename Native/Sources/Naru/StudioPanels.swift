import SwiftUI
import UniformTypeIdentifiers

struct StudioLayers: View {
    @Bindable var model: StudioModel
    var clock: RouteClock
    @State private var renaming: UUID?
    @State private var draft = ""
    @State private var dropTarget: UUID?
    @State private var addingSignal=false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("레이어", systemImage: "square.3.layers.3d").font(.headline)
                Spacer()
                Text("\(model.items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(model.items.reversed())) { item in
                        layerRow(item)
                    }
                }.padding(6)
            }
            Divider()
            HStack {
                Menu {
                    Button("카메라 추가") { model.addElement("카메라") }
                    Button("Mici 전방 카메라 추가") {model.addMiciCamera()}
                    Button("그래프 추가") { model.addElement("그래프") }
                    Button("텍스트 추가") { model.addElement("텍스트") }
                    Button("도형 추가") { model.addElement("도형") }
                    Divider()
                    if clock.drive != nil {
                        Button("주행 신호 추가…") {addingSignal=true}
                    } else {
                        Button("속도 추가") { model.addSignal("carState.vEgo") }
                        Button("가속도 추가") { model.addSignal("carState.aEgo") }
                        Button("조향각 추가") { model.addSignal("carState.steeringAngleDeg") }
                        Button("목표 속도 추가") { model.addSignal("controlsState.targetSpeed") }
                    }
                } label: { Image(systemName: "plus") }
                .popover(isPresented:$addingSignal) {
                    SignalPicker(directory:clock.directory) {model.addSignal($0);addingSignal=false}
                }
                Spacer()
                Button { model.groupSelection() } label: { Image(systemName: "square.stack.3d.up") }.help("그룹화")
                Button { model.ungroupSelection() } label: { Image(systemName: "square.stack") }.help("그룹 해제")
                Button { model.duplicate() } label: { Image(systemName: "plus.square.on.square") }.help("복제")
                Button { model.deleteSelection() } label: { Image(systemName: "trash") }.help("삭제")
            }.buttonStyle(.borderless).padding(12)
        }
    }
    private func layerRow(_ item: StudioItem) -> some View {
        HStack(spacing: 7) {
                            Image(systemName: "line.3.horizontal")
                                .foregroundStyle(.tertiary)
                                .onDrag { NSItemProvider(object: item.id.uuidString as NSString) }
                            Image(systemName: item.group == nil ? "waveform.path" : "square.stack")
                                .foregroundStyle(.secondary)
                            if renaming == item.id {
                                TextField("이름", text: $draft)
                                    .textFieldStyle(.plain)
                                    .onSubmit { finishRename(item.id) }
                                    .onExitCommand { renaming = nil }
                            } else {
                                Text(item.name).lineLimit(1)
                                    .foregroundStyle(item.visible ? .primary : .secondary)
                                    .onTapGesture(count: 2) { draft = item.name; renaming = item.id }
                                Spacer(minLength: 0)
                            }
                            Button {
                                model.update(item.id) { $0.visible.toggle() }
                            } label: { Image(systemName: item.visible ? "eye" : "eye.slash") }
                            Button {
                                model.update(item.id) { $0.locked.toggle() }
                            } label: { Image(systemName: item.locked ? "lock.fill" : "lock.open") }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 8)
                        .background(model.selection.contains(item.id) ? Color.accentColor.opacity(0.22) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .overlay(alignment: .top) { if dropTarget == item.id { Rectangle().fill(Color.accentColor).frame(height: 2) } }
                        .contentShape(Rectangle())
                        .onTapGesture { model.select(item.id, extend: NSEvent.modifierFlags.contains(.shift)) }
                        .onDrop(of: [.text], isTargeted: Binding(get: { dropTarget == item.id }, set: { dropTarget = $0 ? item.id : nil })) { providers in
                            guard let provider = providers.first else { return false }
                            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                                guard let str = object as? String, let id = UUID(uuidString: str) else { return }
                                Task { @MainActor in model.reorder(id, above: item.id) }
                            }
                            return true
                        }
    }
    private func finishRename(_ id: UUID) {
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { model.update(id) { $0.name = draft } }
        renaming = nil
    }
}

struct StudioInspector: View {
    @Bindable var model: StudioModel
    var clock: RouteClock
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("속성", systemImage: "slider.horizontal.3").font(.headline)
                Spacer()
                if model.selection.count > 1 { Text("\(model.selection.count)개 선택").font(.caption).foregroundStyle(.secondary) }
            }.padding(12)
            Divider()
            if let item = model.selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("레이어").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        TextField("이름", text: binding(item.id, \.name, item.name))
                        if item.kind == "카메라" {
                            Toggle("전방 버드아이",isOn:option(item,\.birdsEye,false))
                            if item.projectsRoad {
                                let view=option(item,\.inference,InferenceSettings.camera)
                                Picker("전방 거리",selection:view.distance) {
                                    ForEach(InferenceSettings.ranges,id:\.self) {Text("\($0) m").tag($0)}
                                }
                                InferenceInspector(settings:view,clock:clock)
                            } else {
                                Picker("스트림",selection:binding(item.id,\.path,item.path)) {
                                    ForEach(["Road","Wide","Driver","QCamera"],id:\.self){Text($0)}
                                }
                                Toggle("화면 채우기",isOn:option(item,\.fillCamera,false))
                                Slider(value:option(item,\.cropZoom,1),in:1...4){Text("크롭")}
                                if CameraOverlay.supports(item.path) {
                                    CameraOverlayControls(settings:option(item,\.cameraOverlay,.init()),clock:clock,source:item.path)
                                }
                            }
                        } else if item.kind != "텍스트" && item.kind != "도형" {
                            SignalChooser(title:"신호",directory:clock.directory,selection:binding(item.id,\.path,item.path))
                        }
                        Divider()
                        Text("정렬").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        alignmentControls
                        Divider()
                        HStack {
                            Text("변형").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Toggle(isOn: $model.aspectLocked) { Image(systemName: "link") }
                                .toggleStyle(.button).help("가로세로 비율 유지")
                        }
                        numberRow("X", item.id, \.x, item.x)
                        numberRow("Y", item.id, \.y, item.y)
                        numberRow("너비", item.id, \.width, item.width, range: 20...7680)
                        numberRow("높이", item.id, \.height, item.height, range: 20...4320)
                        numberRow("회전 °", item.id, \.rotation, item.rotation)
                        numberRow("기준 X", item.id, \.anchorX, item.anchorX, range: 0...1)
                        numberRow("기준 Y", item.id, \.anchorY, item.anchorY, range: 0...1)
                        Divider()
                        Text("모양").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Toggle("테두리",isOn:option(item,\.outline,false))
                        if item.kind != "카메라" {
                            Slider(value:option(item,\.backgroundAlpha,0.62),in:0...1){Text("배경")}
                        }
                        if item.kind == "그래프" {
                            Slider(value:option(item,\.traceSeconds,30),in:5...120){Text("구간 (초)")}
                        } else if !["텍스트","도형","카메라"].contains(item.kind) {
                            Stepper("소수점 \(item.decimals ?? 1)자리",value:option(item,\.decimals,1),in:0...4)
                            Picker("표시 방식", selection: styleBinding(\.kind, item.kind)) {
                                ForEach(["계기", "막대", "원형"], id: \.self) { Text($0).tag($0) }
                            }
                        }
                        Picker("색상", selection: styleBinding(\.color, item.color)) {
                            ForEach(["민트","흰색","주황","파랑","분홍"], id: \.self) { Text($0).tag($0) }
                        }
                        numberRow("글자 크기", item.id, \.fontSize, item.fontSize, range: 10...300)
                        HStack {
                            Text("불투명도").font(.caption)
                            Slider(value: styleBinding(\.opacity, item.opacity), in: 0...1, onEditingChanged: { editing in
                                if editing { model.beginGesture() } else { model.endGesture() }
                            })
                            Text("\(Int(item.opacity*100))%").font(.caption.monospacedDigit())
                        }
                    }.padding(12)
                    .disabled(item.locked)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("레이어를 선택하세요.").font(.callout).foregroundStyle(.secondary)
                    Toggle("격자", isOn: $model.grid)
                    Toggle("스냅", isOn: $model.snapping)
                    Toggle("안전 영역", isOn: $model.safeArea)
                    Toggle("가이드", isOn: $model.guides)
                    Toggle("이동 도구", isOn: $model.toolPan)
                    Toggle("화면 맞춤", isOn: $model.fitMode)
                    if !model.fitMode {
                        HStack {
                            Text("확대")
                            Slider(value: $model.zoom, in: 0.05...8)
                            Text("\(Int(model.zoom*100))%").font(.caption.monospacedDigit())
                        }
                    }
                    Button("중앙으로 이동") { model.pan = .zero }
                }.font(.callout).padding(12)
                Spacer()
            }
        }
    }
    private var alignmentControls: some View {
        let controls: [(StudioModel.Alignment, String, String)] = [
            (.left, "align.horizontal.left", "왼쪽 정렬"),
            (.centerX, "align.horizontal.center", "가로 가운데 정렬"),
            (.right, "align.horizontal.right", "오른쪽 정렬"),
            (.top, "align.vertical.top", "위쪽 정렬"),
            (.centerY, "align.vertical.center", "세로 가운데 정렬"),
            (.bottom, "align.vertical.bottom", "아래쪽 정렬")
        ]
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                ForEach(0..<3) { i in
                    Button { model.align(controls[i].0) } label: {
                        Image(systemName: controls[i].1).frame(maxWidth: .infinity)
                    }.help(controls[i].2)
                }
            }
            HStack(spacing: 5) {
                ForEach(3..<6) { i in
                    Button { model.align(controls[i].0) } label: {
                        Image(systemName: controls[i].1).frame(maxWidth: .infinity)
                    }.help(controls[i].2)
                }
            }
            HStack {
                Button { model.distribute(horizontal: true) } label: {
                    Label("가로 분배", systemImage: "distribute.horizontal.center")
                }
                Button { model.distribute(horizontal: false) } label: {
                    Label("세로 분배", systemImage: "distribute.vertical.center")
                }
            }.font(.caption).disabled(model.selection.count < 3)
        }
    }
    private func option<T>(_ item:StudioItem,_ key:WritableKeyPath<StudioItem,T?>,_ fallback:T)->Binding<T> {
        Binding(get:{model.items.first{$0.id==item.id}?[keyPath:key] ?? fallback},
                set:{value in model.update(item.id){$0[keyPath:key]=value}})
    }
    private func styleBinding<T>(_ key: WritableKeyPath<StudioItem, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { model.selected?[keyPath: key] ?? fallback },
                set: { value in model.updateSelection { $0[keyPath: key] = value } })
    }
    private func binding<T>(_ id: UUID, _ key: WritableKeyPath<StudioItem, T>, _ fallback: T) -> Binding<T> {
        Binding(get: { model.items.first(where: { $0.id == id })?[keyPath: key] ?? fallback },
                set: { value in model.update(id) { $0[keyPath: key] = value } })
    }
    private func numberRow(_ label: String, _ id: UUID, _ key: WritableKeyPath<StudioItem, Double>, _ value: Double, range: ClosedRange<Double>? = nil) -> some View {
        let raw = binding(id, key, value)
        let bounded = Binding<Double>(get: { raw.wrappedValue }, set: { v in
            guard v.isFinite else { return }
            let value = range.map { min($0.upperBound, max($0.lowerBound, v)) } ?? v
            if key == \.width || key == \.height {
                model.setDimension(id, width: key == \.width, value: value)
            } else if key == \.rotation {
                model.setRotation(id, degrees: value)
            } else { raw.wrappedValue = value }
        })
        return HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            TextField(label, value: bounded, format: .number.precision(.fractionLength(0...3)))
                .textFieldStyle(.roundedBorder).frame(width: 82)
        }
    }
}

import SwiftUI

struct BenchSidebar: View {
    @Bindable var model: BenchModel
    var clock: RouteClock
    var sendToStudio: (String) -> Void
    @State private var expanded: Set<String> = ["carState", "controlsState"]
    private var filtered: [BenchSignal] {
        let q = model.search.trimmingCharacters(in: .whitespacesAndNewlines)
        return BenchSignal.available(clock).filter { q.isEmpty || "\($0.path) \($0.title) \($0.unit)".localizedCaseInsensitiveContains(q) }
    }
    var body: some View {
        let groups=Dictionary(grouping:filtered,by: \.group)
        VStack(alignment: .leading, spacing: 10) {
            Label("신호 탐색기", systemImage: "sidebar.left").font(.headline)
            TextField("신호 검색", text: $model.search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if model.search.isEmpty {
                        signalSection("즐겨찾기", paths: model.favorites, icon: "star")
                        signalSection("최근 사용", paths: model.recent, icon: "clock")
                    }
                    ForEach(groups.keys.sorted(), id: \.self) { group in
                        DisclosureGroup(isExpanded: Binding(
                            get: { !model.search.isEmpty || expanded.contains(group) },
                            set: { value in
                                if value { expanded.insert(group) } else { expanded.remove(group) }
                            }
                        )) {
                            ForEach(groups[group] ?? []) { signal in row(signal) }
                        } label: {
                            Label(group, systemImage: "folder").font(.system(size: 12, weight: .semibold))
                        }
                    }
                    if clock.drive?.pendingSignals == true { Text(clock.panelError ?? "그래프를 열면 신호를 불러옵니다.").font(.caption) }
                    else if groups.isEmpty { Text("검색 결과가 없습니다.").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(12)
    }
    @ViewBuilder private func signalSection(_ title: String, paths: [String], icon: String) -> some View {
        if !paths.isEmpty {
            DisclosureGroup {
                ForEach(paths, id: \.self) { path in
                    if let s = BenchSignal.available(clock).first(where: { $0.path == path }) { row(s) }
                }
            } label: { Label(title, systemImage: icon).font(.system(size: 12, weight: .semibold)) }
        }
    }
    private func row(_ signal: BenchSignal) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(signal.title).font(.system(size: 12, weight: .medium))
                Text(signal.path).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                Text("숫자 · \(signal.unit) · 사용 가능").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { model.addSignal(signal.path) } label: {
                Image(systemName: "plus.circle")
            }.help("그래프에 추가")
            Button { model.favorite(signal.path) } label: {
                Image(systemName: model.favorites.contains(signal.path) ? "star.fill" : "star")
            }.help("즐겨찾기")
        }
        .padding(.vertical, 5)
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .onDrag { NSItemProvider(object: ("bench-signal:" + signal.path) as NSString) }
        .onTapGesture(count: 2) { model.addSignal(signal.path) }
        .contextMenu {
            Button("그래프에 추가") { model.addSignal(signal.path) }
            Button("새 그래프에 추가") { model.add(.graph, path: signal.path) }
            Button("스튜디오에 추가") { sendToStudio(signal.path) }
            Button("즐겨찾기 변경") { model.favorite(signal.path) }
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
                    Picker("카메라", selection: binding(\.source, fallback: "Road")) {
                        ForEach(["Road", "Wide", "Driver","QCamera"], id: \.self) { Text($0).tag($0) }
                    }
                    if clock.drive == nil {
                        Picker("카메라 상태", selection: binding(\.cameraState, fallback: .live)) {
                            ForEach(BenchCameraState.allCases, id: \.self) { state in Text(state.title).tag(state) }
                        }
                    }
                    if clock.drive != nil {
                        if let drive=clock.drive {
                            if let frame=drive.media.nearestStamp(panel.source,at:clock.time) {
                                LabeledContent(drive.hasCaptureMapping ? "프레임 ID" : "미확인 · 프레임", value:String(frame.frameID))
                                LabeledContent("재생 위치 대비",value:String(format:"%+.1f ms",(frame.t-clock.time)*1000))
                                    .monospacedDigit().help("시간축에서 고른 프레임과 재생 위치의 차이입니다. 센서 간 절대 오차는 별도 검증이 필요합니다.")
                            } else {Text("대응 프레임 없음").foregroundStyle(.secondary)}
                        }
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
                case .graph:
                    Text("표시 신호").font(.caption).foregroundStyle(.secondary)
                    ForEach(panel.paths, id: \.self) { path in
                        HStack {
                            Text(path).font(.system(size: 10, design: .monospaced))
                            Spacer()
                            Button {
                                if let id = model.selected { model.panels[id]?.paths.removeAll { $0 == path } }
                            } label: { Image(systemName: "minus.circle") }.buttonStyle(.plain)
                        }
                    }
                case .map:
                    Text("재생 위치에 맞춰 경로를 표시합니다.").font(.caption).foregroundStyle(.secondary)
                case .prediction:
                    Text("modelV2 · 차량 기준 평면").font(.headline)
                    Text("전방 거리와 횡방향 위치를 미터 단위로 표시합니다. 영상 투영 보정은 적용하지 않습니다.")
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

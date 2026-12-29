import SwiftUI
import AppKit
import UniformTypeIdentifiers

private struct CatalogSourceSummary: Identifiable, Sendable {
    let id: String
    let icon: String
    let segments: Int
    let files: Int

    static func make(_ sources: [SourceFile]) -> [Self] {
        var groups: [String: (Set<Int>, Int)] = [:]
        for source in sources {
            let category: String
            switch CatalogDisk.logKind(source.name) {
            case .rlog: category = "주행 로그"
            case .qlog: category = "요약 로그"
            case nil:
                switch mediaSource(source.name) {
                case "Road": category = "전방 카메라"
                case "Wide": category = "광각 카메라"
                case "Driver": category = "운전자 카메라"
                case "QCamera": category = "저해상도 카메라"
                default: category = CatalogDisk.videos.contains(source.url.pathExtension.lowercased()) ? "영상" : "기타 원본"
                }
            }
            groups[category, default: ([], 0)].0.insert(source.segment)
            groups[category, default: ([], 0)].1 += 1
        }
        let order = ["전방 카메라", "광각 카메라", "저해상도 카메라", "운전자 카메라", "영상", "주행 로그", "요약 로그", "기타 원본"]
        return order.compactMap { name in
            guard let group = groups[name] else { return nil }
            let icon = name.contains("카메라") || name == "영상" ? "video" : name.contains("로그") ? "doc.text" : "doc"
            return Self(id: name, icon: icon, segments: group.0.count, files: group.1)
        }
    }
}

struct CatalogSidebar: View {
    @Bindable var model: CatalogModel
    var body: some View {
        List {
            Section("라이브러리") {
                ForEach(CatalogScope.allCases) { scope in
                    Button {
                        model.scope = scope
                        model.collection = nil
                    } label: {
                        HStack {
                            Label(scope.rawValue, systemImage: scope.icon)
                            Spacer()
                            Text("\(model.count(scope))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(model.scope == scope && model.collection == nil ? Color.accentColor.opacity(0.17) : Color.clear)
                }
            }
            Section("모음") {
                ForEach(model.collections.sorted(), id: \.self) { collection in
                    Button {
                        model.collection = collection
                        model.scope = .all
                    } label: {
                        HStack {
                            Label(collection, systemImage: "folder")
                            Spacer()
                            Text("\(model.records.values.filter { $0.collections.contains(collection) }.count)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(model.collection == collection ? Color.accentColor.opacity(0.17) : Color.clear)
                }
            }
        }
        .listStyle(.sidebar)
    }
}

struct CatalogInspector: View {
    @Bindable var model: CatalogModel
    @State private var nameDraft = ""
    @State private var relinkError: String?
    @State private var sourceResult: (id: Int, summaries: [CatalogSourceSummary])?
    private struct SourceKey: Equatable {
        let id: Int
        let count: Int
        let first: URL?
        let last: URL?
    }
    @FocusState private var nameFocused: Bool
    private var id: Int? { model.selection.count == 1 ? model.selection.first : nil }
    var body: some View {
        ScrollView {
            if let id, let record = model.records[id] {
                VStack(alignment: .leading, spacing: 16) {
                    CatalogThumbnail(id: id, url: model.videoURL(id), live: model.isLive)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.name(id)).font(.headline)
                        Text("\(record.sources.count)개 원본")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Divider()
                    Text("주행 정보").font(.headline)
                    TextField("주행 이름", text: $nameDraft)
                        .focused($nameFocused)
                        .onSubmit { commitName(id) }
                        .onAppear { nameDraft = model.name(id) }
                        .onChange(of: id) { _, newID in nameDraft = model.name(newID) }
                        .onChange(of: nameFocused) { _, focused in if !focused { commitName(id) } }
                    detail(model.dateSource(id), model.dateText(id))
                    detail("길이", model.durationText(id))
                    detail("크기", model.sizeText(id))
                    if let sourceResult, sourceResult.id == id, !sourceResult.summaries.isEmpty {
                        Divider()
                        Text("원본 구성").font(.headline)
                        ForEach(sourceResult.summaries) { source in
                            HStack(spacing: 8) {
                                Image(systemName: source.icon).foregroundStyle(.secondary).frame(width: 17)
                                Text(source.id)
                                Spacer(minLength: 4)
                                Text("\(source.segments)개 구간")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }.font(.callout)
                        }
                    }
                    if let w=record.width,let h=record.height {detail("해상도","\(w) × \(h)")}
                    if let fps=record.fps,fps>0 {detail("프레임 속도",String(format:"%.2f fps",fps))}
                    if let info=record.logDetails {
                        if let v=info["deviceType"] {detail("기기",v)}
                        if let v=info["carFingerprint"] {detail("차량",v)}
                        if let v=info["version"] {detail("버전",v)}
                        if let v=info["gitBranch"] {detail("브랜치",v)}
                        if let v=info["gitCommit"] {detail("커밋",String(v.prefix(12)))}
                    }
                    Toggle("삭제 보호", isOn: Binding(
                        get: { model.records[id]?.protected ?? false },
                        set: { value in model.update([id]) { $0.protected = value } }
                    ))
                    Divider()
                    Text("상태").font(.headline)
                    status("원본 연결", record.connected ? "연결됨" : "연결 끊김", good: record.connected)
                    status("영상", record.video ? "있음" : "확인 필요", good: record.video)
                    status("오디오", record.audio ? "있음" : (record.indexed ? "없음" : "미확인"), good: record.audio)
                    status("GPS", record.gps ? "기록됨" : (record.positionChecked == true ? "유효 위치 없음" : "미확인"), good: record.gps)
                    status("무결성", record.integrity.rawValue, good: record.integrity == .verified)
                    if record.integrity == .baseline {
                        Text("현재 파일의 해시를 기준으로 저장했습니다. 다시 검증하면 변경 여부를 확인합니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if record.integrity == .unchecked {
                        Text("선택 작업에서 원본 무결성을 검증하면 기준 해시를 저장합니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    status("동기화", record.sync.rawValue, good: record.sync == .synced)
                    status("완전성", record.completeness.rawValue, good: record.completeness == .complete)
                    if let path = record.relinkPath {
                        Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    HStack {
                        Button("원본 다시 연결…") { relink(id) }
                        if record.connected {
                            Button("연결 끊기") { model.update([id]) { $0.connected = false; $0.manuallyDisconnected = true; $0.relinkPath = nil } }
                        }
                    }.controlSize(.small)
                    Divider()
                    Text("태그 및 모음").font(.headline)
                    detail("태그", record.tags.sorted().joined(separator: ", ").nonempty ?? "없음")
                    detail("모음", record.collections.sorted().joined(separator: ", ").nonempty ?? "없음")
                    TextField("메모", text: Binding(
                        get: { model.records[id]?.note ?? "" },
                        set: { value in model.update([id]) { $0.note = value } }
                    ), axis: .vertical).lineLimit(3...6)
                }.padding(16)
                .task(id: SourceKey(id: id, count: record.sources.count, first: record.sources.first?.url, last: record.sources.last?.url)) {
                    let input = record.sources
                    let summaries = await Task.detached(priority: .utility) { CatalogSourceSummary.make(input) }.value
                    guard !Task.isCancelled else { return }
                    sourceResult = (id, summaries)
                }
            } else {
                ContentUnavailableView(
                    model.selection.isEmpty ? "선택된 주행 없음" : "\(model.selection.count)개 주행 선택됨",
                    systemImage: "sidebar.right",
                    description: Text("주행을 하나 선택하면 상세 정보를 볼 수 있습니다.")
                ).padding(16)
            }
        }
        .alert("원본 연결 실패", isPresented: Binding(get: { relinkError != nil }, set: { if !$0 { relinkError = nil } })) {
            Button("확인") { relinkError = nil }
        } message: { Text(relinkError ?? "") }
    }
    private func detail(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(.callout)
    }
    private func status(_ title: String, _ value: String, good: Bool) -> some View {
        HStack {
            Circle().fill(good ? Color.green : Color.orange).frame(width: 7, height: 7)
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }.font(.callout)
    }
    private func commitName(_ id: Int) {
        let name = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        model.update([id]) { $0.customName = name.isEmpty ? nil : name }
        nameDraft = model.name(id)
    }
    private func relink(_ id: Int) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = model.isLive
        panel.canChooseFiles = true
        if !model.isLive { panel.allowedContentTypes = [.movie] }
        panel.allowsMultipleSelection = false
        panel.message = "원본 파일 또는 원본이 있는 폴더를 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            if model.isLive {
                Task {
                    do { try await model.relink(id, to: url) }
                    catch { relinkError = error.localizedDescription }
                }
            } else {
                model.update([id]) { $0.connected = true; $0.relinkPath = url.path }
            }
        }
    }
}

private extension String {
    var nonempty: String? { isEmpty ? nil : self }
}

// The request type is shared with the library's context menu.
struct CatalogActionSheet: View {
    @Bindable var model: CatalogModel
    let request: CatalogRequest
    var index: ([Int]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var removing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(request.action.rawValue).font(.title2.weight(.semibold))
            Text("선택한 주행 \(request.ids.count)개").foregroundStyle(.secondary)
            Divider()
            content
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                if request.action == .tags || request.action == .collection || request.action == .remove {
                    Button(request.action == .remove ? "제거" : "적용", role: request.action == .remove ? .destructive : nil) {
                        apply()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(request.action != .remove && input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(22)
        .frame(minWidth: 380, idealWidth: 470, minHeight: 220, idealHeight: request.action == .compare ? 400 : 280)
    }
    @ViewBuilder private var content: some View {
        switch request.action {
        case .tags:
            TextField("태그 입력", text: $input)
            Toggle("선택한 주행에서 이 태그 제거", isOn: $removing)
        case .collection:
            TextField("모음 이름", text: $input)
            Menu("기존 모음 선택") {
                ForEach(model.collections.sorted(), id: \.self) { name in Button(name) { input = name } }
            }
        case .info, .compare:
            ScrollView([.horizontal, .vertical]) {
                if request.action == .compare {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(request.ids, id: \.self) { id in
                            VStack(alignment: .leading, spacing: 8) {
                                CatalogThumbnail(id: id, url: model.videoURL(id), live: model.isLive)
                                Text(model.name(id)).font(.headline)
                                Text(model.dateSource(id) + " · " + model.dateText(id))
                                Text("길이 · " + model.durationText(id))
                                Text("상태 · " + model.statusText(id))
                                Text("크기 · " + model.sizeText(id))
                            }.font(.callout).frame(width: 170, alignment: .leading)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(request.ids, id: \.self) { id in
                            HStack {
                                CatalogThumbnail(id: id, url: model.videoURL(id), live: model.isLive).frame(width: 64)
                                VStack(alignment: .leading) {
                                    Text(model.name(id)).font(.callout.weight(.medium))
                                    Text(model.dateText(id) + " · " + model.durationText(id)).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        case .remove:
            let protected = request.ids.filter { model.records[$0]?.protected == true }.count
            Text("선택한 주행을 라이브러리에서 제거합니다. 원본 파일은 유지됩니다.")
            if protected > 0 {
                Label("보호된 주행 \(protected)개는 유지됩니다.", systemImage: "lock.shield")
                    .foregroundStyle(.orange)
            }
        case .index:
            EmptyView()
        }
    }
    private func apply() {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch request.action {
        case .tags:
            guard !value.isEmpty else { return }
            model.update(request.ids) { if removing { $0.tags.remove(value) } else { $0.tags.insert(value) } }
        case .collection:
            guard !value.isEmpty else { return }
            model.collections.insert(value)
            model.update(request.ids) { $0.collections.insert(value) }
        case .remove: model.remove(request.ids)
        case .index: index(request.ids)
        default: break
        }
        dismiss()
    }
}

struct CatalogDisplaySettings: View {
    @Bindable var model: CatalogModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("보기 설정").font(.headline)
            Picker("보기", selection: $model.gallery) {
                Text("목록").tag(false)
                Text("갤러리").tag(true)
            }.pickerStyle(.segmented)
            if !model.gallery {
                Picker("행 높이", selection: $model.rowHeight) {
                    Text("좁게").tag(36.0)
                    Text("보통").tag(52.0)
                    Text("크게").tag(72.0)
                }.pickerStyle(.segmented)
                Divider()
                Text("열 순서 및 너비").font(.subheadline.weight(.semibold))
                ForEach(Array(model.columns.enumerated()), id: \.element) { position, col in
                    HStack(spacing: 6) {
                        Text(col.rawValue).frame(width: 60, alignment: .leading)
                        Slider(value: Binding(get: { model.width(col) }, set: { model.widths[col] = $0 }), in: 55...420)
                        Button { model.moveColumn(col, by: -1) } label: { Image(systemName: "chevron.left") }
                            .disabled(position == 0)
                        Button { model.moveColumn(col, by: 1) } label: { Image(systemName: "chevron.right") }
                            .disabled(position == model.columns.count - 1)
                    }
                }
                Button("열 설정 초기화") { model.columns = CatalogColumn.allCases; model.widths = [:] }
            }
        }
        .controlSize(.small)
        .padding(16)
        .frame(width: 330)
    }
}

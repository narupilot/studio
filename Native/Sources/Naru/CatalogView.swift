import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AVFoundation

struct CatalogThumbnail: View {
    let id: Int
    var url: URL? = nil
    var live = false
    @State private var preview: NSImage?
    private static let cache = NSCache<NSURL, NSImage>()
    var body: some View {
        Group {
            if live {
                ZStack {
                    Color(nsColor: .controlBackgroundColor)
                    if let preview {
                        Image(nsImage: preview).resizable().scaledToFill()
                    } else {
                        Image(systemName: "film").foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(16/9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .task(id: url) {
                    preview = nil
                    guard let url else { return }
                    if let image = Self.cache.object(forKey: url as NSURL) { preview = image; return }
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    generator.maximumSize = CGSize(width: 480, height: 270)
                    if let result = try? await generator.image(at: .zero), !Task.isCancelled {
                        let image = NSImage(cgImage: result.image, size: .zero)
                        Self.cache.setObject(image, forKey: url as NSURL)
                        preview = image
                    }
                }
            } else { illustration }
        }
        .accessibilityHidden(true)
    }
    private var illustration: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let palettes: [(Color, Color)] = [
                (Color(red: 0.42, green: 0.66, blue: 0.80), Color(red: 0.78, green: 0.84, blue: 0.83)),
                (Color(red: 0.29, green: 0.41, blue: 0.59), Color(red: 0.91, green: 0.67, blue: 0.49)),
                (Color(red: 0.43, green: 0.57, blue: 0.68), Color(red: 0.70, green: 0.77, blue: 0.72))
            ]
            let p = palettes[abs(id) % palettes.count]
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(Gradient(colors: [p.0, p.1]), startPoint: .zero, endPoint: CGPoint(x: 0, y: h * 0.7)))
            func shape(_ points: [(CGFloat, CGFloat)], _ color: Color) {
                var path = Path()
                for (i, pt) in points.enumerated() {
                    let point = CGPoint(x: pt.0 * w, y: pt.1 * h)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
                ctx.fill(path, with: .color(color))
            }
            let shift = CGFloat(abs(id * 17) % 13) / 100
            shape([(0,0.47),(0.13,0.30+shift),(0.25,0.40),(0.40,0.28+shift),(0.57,0.42),(0.72,0.30),(0.87,0.41),(1,0.28),(1,0.70),(0,0.70)], Color(red: 0.32, green: 0.41, blue: 0.43))
            shape([(0,0.54),(0.19,0.44),(0.34,0.51),(0.49,0.45),(0.60,0.51),(0.81,0.43),(1,0.50),(1,1),(0,1)], Color(red: 0.26, green: 0.36, blue: 0.28))
            shape([(0.45,0.52),(0.56,0.52),(1,1),(0,1)], Color(red: 0.25, green: 0.27, blue: 0.29))
            shape([(0.45,0.53),(0.46,0.53),(0.16,1),(0.12,1)], .white.opacity(0.75))
            shape([(0.55,0.53),(0.56,0.53),(0.89,1),(0.85,1)], .white.opacity(0.75))
            for i in 0..<4 {
                let y = CGFloat(0.56 + Double(i*i) * 0.026)
                let half = CGFloat(i+1) * 0.003
                shape([(0.5-half,y),(0.5+half,y),(0.5+half*1.5,min(y+0.025,1)),(0.5-half*1.5,min(y+0.025,1))], .yellow.opacity(0.85))
            }
        }
        .aspectRatio(16/9, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }
}

enum CatalogAction: String, Identifiable {
    case tags = "태그 편집", collection = "모음에 추가", info = "정보", index = "색인 생성", compare = "주행 비교", remove = "라이브러리에서 제거"
    var id: Self { self }
}
struct CatalogRequest: Identifiable {
    let action: CatalogAction
    let ids: [Int]
    var id: CatalogAction { action }
}

struct CatalogView: View {
    @Bindable var model: CatalogModel
    var open: ([Int]) -> Void
    var index: ([Int]) -> Void
    @State private var request: CatalogRequest?
    @State private var showingSettings = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if model.visible.isEmpty {
                ContentUnavailableView("표시할 주행이 없습니다", systemImage: "film", description: Text("검색어나 필터를 변경해 보세요."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    Group {
                        if model.gallery { gallery } else { table }
                    }
                    .onChange(of: model.anchor) { _, id in
                        if let id { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(id) } }
                    }
                }
            }
            Divider()
            HStack {
                Text("주행 \(model.visible.count)개")
                Spacer()
                if !model.selected.isEmpty { Text("\(model.selection.count)개 선택") }
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return, .space, KeyEquivalent("a")]) { press in
            let shift = press.modifiers.contains(.shift)
            if press.key == .upArrow || press.key == .leftArrow { model.move(-1, extending: shift); return .handled }
            if press.key == .downArrow || press.key == .rightArrow { model.move(1, extending: shift); return .handled }
            if press.key == .return || press.key == .space { if !model.selection.isEmpty { open(model.selection) }; return .handled }
            if press.key == KeyEquivalent("a") && press.modifiers.contains(.command) {
                model.selected = Set(model.visible); return .handled
            }
            return .ignored
        }
        .sheet(item: $request) { req in
            CatalogActionSheet(model: model, request: req, index: index)
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("보기", selection: $model.gallery) {
                Image(systemName: "list.bullet").tag(false).help("목록")
                Image(systemName: "square.grid.2x2").tag(true).help("갤러리")
            }.pickerStyle(.segmented).labelsHidden().frame(width: 76)
            Spacer(minLength: 4)
            Menu {
                Picker("정렬 기준", selection: $model.sort) {
                    ForEach(CatalogColumn.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("오름차순", isOn: $model.ascending)
                Toggle("날짜별 그룹화", isOn: $model.grouped)
            } label: { Label("정렬", systemImage: "arrow.up.arrow.down") }
            Menu {
                actions(model.selection)
            } label: { Label("선택 작업", systemImage: "ellipsis.circle") }
            .disabled(model.selection.isEmpty)
            Button { showingSettings.toggle() } label: {
                Label("보기 설정", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(.borderless)
            .popover(isPresented: $showingSettings, arrowEdge: .top) {
                CatalogDisplaySettings(model: model)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var table: some View {
        let ids = model.visible
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(Array(ids.enumerated()), id: \.element) { position, id in
                        if model.grouped && (position == 0 || model.dayKey(ids[position - 1]) != model.dayKey(id)) {
                            groupLabel(id)
                        }
                        row(id).id(id)
                    }
                } header: {
                    HStack(spacing: 0) {
                        ForEach(model.columns) { col in
                            Button { model.sortBy(col) } label: {
                                HStack(spacing: 4) {
                                    Text(col.rawValue)
                                    if model.sort == col {
                                        Image(systemName: model.ascending ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .semibold))
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(width: model.width(col), height: 30, alignment: .leading)
                                .padding(.leading, 8)
                            }.buttonStyle(.plain)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .background(.regularMaterial)
                }
            }
        }
    }
    private func groupLabel(_ id: Int) -> some View {
        Text(String(model.dateText(id).prefix(5)))
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8).background(.quaternary.opacity(0.4))
    }
    private func row(_ id: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(model.columns) { col in
                Group {
                    switch col {
                    case .name:
                        HStack(spacing: 8) {
                            CatalogThumbnail(id: id, url: model.videoURL(id), live: model.isLive).frame(width: max(38, model.rowHeight * 0.92))
                            Text(model.name(id)).lineLimit(1).truncationMode(.middle)
                            if model.records[id]?.protected == true { Image(systemName: "lock.fill").font(.caption2) }
                        }
                    case .date: Text(model.dateText(id)).monospacedDigit()
                    case .duration: Text(model.durationText(id)).monospacedDigit()
                    case .size: Text("\(Int(model.size(id))) MB").monospacedDigit()
                    case .status:
                        HStack(spacing: 5) {
                            Circle().fill(statusColor(id)).frame(width: 7, height: 7)
                            Text(model.statusText(id))
                        }
                    }
                }
                .frame(width: max(20, model.width(col) - 8), alignment: .leading)
                .padding(.leading, 8)
            }
        }
        .font(.system(size: 12))
        .frame(height: model.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.selected.contains(id) ? Color.accentColor.opacity(0.20) : Color.clear)
        .overlay(alignment: .bottom) { Divider().opacity(0.45) }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if !model.selected.contains(id) { model.select(id) }; open(model.selection) }
        .onTapGesture { model.select(id, modifiers: NSEvent.modifierFlags); focused = true }
        .contextMenu { context(id) }
    }
    private func statusColor(_ id: Int) -> Color {
        guard let r = model.records[id] else { return .secondary }
        return !r.connected ? .orange : r.indexed ? .green : .yellow
    }
    private var gallery: some View {
        let ids = model.visible
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(galleryGroups(ids), id: \.key) { group in
                    if model.grouped, let first = group.ids.first { groupLabel(first) }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 14)], spacing: 14) {
                        ForEach(group.ids, id: \.self) { id in
                    VStack(alignment: .leading, spacing: 6) {
                        CatalogThumbnail(id: id, url: model.videoURL(id), live: model.isLive)
                            .overlay(alignment: .bottomTrailing) {
                                Text(model.durationText(id)).font(.caption2.monospacedDigit()).padding(4)
                                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
                                    .foregroundStyle(.white).padding(5)
                            }
                        Text(model.name(id)).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(model.dateText(id) + " · " + model.statusText(id)).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(6)
                    .background(model.selected.contains(id) ? Color.accentColor.opacity(0.20) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { if !model.selected.contains(id) { model.select(id) }; open(model.selection) }
                    .onTapGesture { model.select(id, modifiers: NSEvent.modifierFlags); focused = true }
                    .contextMenu { context(id) }
                            .id(id)
                        }
                    }
                }
            }.padding(12)
        }
    }
    private struct GalleryGroup {
        let key: Int
        let ids: [Int]
    }
    private func galleryGroups(_ ids: [Int]) -> [GalleryGroup] {
        guard model.grouped else { return [GalleryGroup(key: 0, ids: ids)] }
        var groups: [GalleryGroup] = []
        var current: [Int] = []
        var key: Int?
        for id in ids {
            let day = model.dayKey(id)
            if let old = key, old != day {
                groups.append(GalleryGroup(key: old, ids: current))
                current = []
            }
            key = day
            current.append(id)
        }
        if let key { groups.append(GalleryGroup(key: key, ids: current)) }
        return groups
    }
    @ViewBuilder private func context(_ id: Int) -> some View {
        let ids = model.selected.contains(id) ? model.selection : [id]
        actions(ids)
    }
    @ViewBuilder private func actions(_ ids: [Int]) -> some View {
        Button("열기") { open(ids) }
        Divider()
        Button("태그 편집…") { request = CatalogRequest(action: .tags, ids: ids) }
        Button("모음에 추가…") { request = CatalogRequest(action: .collection, ids: ids) }
        Button("정보 보기…") { request = CatalogRequest(action: .info, ids: ids) }
        Button("원본 무결성 검증") { index(ids) }
        Button("주행 비교…") { request = CatalogRequest(action: .compare, ids: ids) }.disabled(ids.count < 2)
        Divider()
        Button(ids.allSatisfy { model.records[$0]?.protected == true } ? "보호 해제" : "보호 설정") {
            let protect = !ids.allSatisfy { model.records[$0]?.protected == true }
            model.update(ids) { $0.protected = protect }
        }
        Button("라이브러리에서 제거…", role: .destructive) { request = CatalogRequest(action: .remove, ids: ids) }
    }
}

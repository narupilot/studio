import SwiftUI
import Observation

enum BenchKind: String, Codable, CaseIterable {
    case camera, graph, map, can, prediction
    var title: String { switch self { case .camera: return "카메라"; case .graph: return "신호 그래프"; case .map: return "경로 지도"; case .can: return "CAN 프레임"; case .prediction: return "모델 경로" } }
    var icon: String { switch self { case .camera: return "video"; case .graph: return "waveform.path.ecg"; case .map: return "map"; case .can: return "list.bullet.rectangle"; case .prediction: return "point.topleft.down.curvedto.point.bottomright.up" } }
}

enum BenchCameraState: String, Codable, CaseIterable {
    case live, missing, sync, decode, preparing
    var title: String {
        switch self {
        case .live: return "정상"
        case .missing: return "연결 끊김"
        case .sync: return "동기화 오류"
        case .decode: return "디코딩 오류"
        case .preparing: return "준비 중"
        }
    }
    var icon: String {
        switch self {
        case .live: return "video"
        case .missing: return "video.slash"
        case .sync: return "clock.badge.exclamationmark"
        case .decode: return "exclamationmark.triangle"
        case .preparing: return "hourglass"
        }
    }
}
struct BenchPanel: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: BenchKind
    var source = "Road"
    var cameraState: BenchCameraState = .live
    var paths: [String] = []
    var fill = false
    var statusHUD: Bool?
    var pixels:Bool?
    var zoom = 1.0
    var panX = 0.0
    var panY = 0.0
}

indirect enum BenchNode: Codable, Equatable {
    case leaf(UUID)
    case split(UUID, Bool, Double, BenchNode, BenchNode)
    var ids: [UUID] {
        switch self { case .leaf(let id): return [id]
        case .split(_, _, _, let a, let b): return a.ids + b.ids }
    }
    func minimum(panels: [UUID: BenchPanel]) -> CGSize {
        switch self {
        case .leaf(let id):
            switch panels[id]?.kind {
            case .graph: return CGSize(width: 280, height: 190)
            case .map: return CGSize(width: 220, height: 165)
            case .prediction, .can: return CGSize(width: 280, height: 190)
            default: return CGSize(width: 220, height: 155)
            }
        case .split(_, let vertical, _, let a, let b):
            let x = a.minimum(panels: panels), y = b.minimum(panels: panels)
            return vertical ? CGSize(width: max(x.width, y.width), height: x.height + y.height + 7)
                : CGSize(width: x.width + y.width + 7, height: max(x.height, y.height))
        }
    }
    func removing(_ id: UUID) -> BenchNode? {
        switch self {
        case .leaf(let x): return x == id ? nil : self
        case .split(let key, let vertical, let fraction, let a, let b):
            guard let aa = a.removing(id) else { return b }
            guard let bb = b.removing(id) else { return aa }
            return .split(key, vertical, fraction, aa, bb)
        }
    }
    func replacing(_ id: UUID, with node: BenchNode) -> BenchNode {
        switch self {
        case .leaf(let x): return x == id ? node : self
        case .split(let key, let v, let f, let a, let b):
            return .split(key, v, f, a.replacing(id, with: node), b.replacing(id, with: node))
        }
    }
    func resizing(_ id: UUID, _ value: Double) -> BenchNode {
        switch self {
        case .leaf: return self
        case .split(let key, let v, let f, let a, let b):
            return .split(key, v, key == id ? min(0.85, max(0.15, value)) : f, a.resizing(id, value), b.resizing(id, value))
        }
    }
}

struct BenchSnapshot: Codable {
    var root: BenchNode
    var panels: [UUID: BenchPanel]
}

@MainActor @Observable final class BenchModel {
    var root: BenchNode = .leaf(UUID())
    var panels: [UUID: BenchPanel] = [:]
    var selected: UUID?
    var maximized: UUID?
    var presetIndex = 0
    var favorites: [String] = []
    var recent: [String] = []
    var search = ""
    var notice: String?
    private let defaults = UserDefaults.standard
    init() {
        favorites = defaults.stringArray(forKey: "bench.favorites") ?? []
        recent = defaults.stringArray(forKey: "bench.recent") ?? []
        preset(0, suggested: true)
    }
    private var followsSource = true
    /// Suggest a useful initial layout only while this is still the untouched
    /// default. Selecting even the same preset explicitly ends automatic changes.
    func suggest(camera: String?, comparing: Bool = false) {
        guard followsSource, !dirty, maximized == nil else { followsSource = false; return }
        let index = comparing ? 2 : (camera == nil ? 3 : 0)
        if presetIndex != index { preset(index, suggested: true) }
        if let camera, let id = root.ids.first, panels[id]?.source != camera {
            panels[id]?.source = camera
            markClean()
        }
    }
    private var baseline: BenchSnapshot?
    func markClean() { baseline=BenchSnapshot(root:root,panels:panels) }
    var dirty:Bool { baseline?.root != root || baseline?.panels != panels }
    func preset(_ index: Int, suggested: Bool = false) {
        followsSource = suggested
        if index == 5, let data = defaults.data(forKey: "bench.saved"),
           let snap = try? JSONDecoder().decode(BenchSnapshot.self, from: data),
           !snap.root.ids.isEmpty, snap.root.ids.allSatisfy({ snap.panels[$0] != nil }) {
            root = snap.root; panels = snap.panels; selected = root.ids.first; maximized = nil; presetIndex = 5; markClean(); return
        }
        if index == 5 { notice = "저장된 작업 공간이 없습니다."; return }
        panels = [:]; maximized = nil; presetIndex = index
        func make(_ kind: BenchKind, _ paths: [String] = []) -> BenchNode {
            let p = BenchPanel(kind: kind, paths: paths); panels[p.id] = p; return .leaf(p.id)
        }
        func split(_ vertical: Bool, _ a: BenchNode, _ b: BenchNode, _ ratio: Double = 0.5) -> BenchNode {
            .split(UUID(), vertical, ratio, a, b)
        }
        switch index {
        case 1: root = split(false, make(.camera), make(.camera)); if let id = root.ids.last { panels[id]?.source = "Wide" }
        case 2: root = split(true, make(.graph, ["carState.vEgo"]), make(.graph, ["carState.steeringAngleDeg"]))
        case 3: root = split(true, make(.camera), make(.graph, ["carState.vEgo"]), 0.68)
        case 4: root = split(false, make(.camera), split(true, make(.map), make(.graph, ["carState.vEgo", "controlsState.targetSpeed"])), 0.56)
        default: root = make(.camera)
        }
        selected = root.ids.first
        markClean()
    }
    func save() {
        if let data = try? JSONEncoder().encode(BenchSnapshot(root: root, panels: panels)) {
            followsSource = false
            defaults.set(data, forKey: "bench.saved"); markClean(); notice = "작업 공간을 저장했습니다."
        }
    }
    func maximize() {
        guard let selected else { return }
        maximized = maximized == selected ? nil : selected
    }
    func select(_ id: UUID) { selected = id }
    func remove(_ id: UUID) {
        guard let newRoot = root.removing(id) else { notice = "마지막 패널은 제거할 수 없습니다."; return }
        root = newRoot; panels.removeValue(forKey: id); maximized = nil; selected = root.ids.first
    }
    func duplicate(_ id: UUID) {
        guard var p = panels[id] else { return }
        p.id = UUID(); panels[p.id] = p
        root = root.replacing(id, with: .split(UUID(), false, 0.5, .leaf(id), .leaf(p.id)))
        selected = p.id; maximized = nil
    }
    func dock(_ moving: UUID, onto target: UUID, edge: BenchEdge) {
        guard moving != target, panels[moving] != nil, panels[target] != nil,
              let reduced = root.removing(moving) else { return }
        let a: BenchNode = .leaf(moving), b: BenchNode = .leaf(target)
        let node: BenchNode = .split(UUID(), edge.vertical, 0.5, edge.before ? a : b, edge.before ? b : a)
        root = reduced.replacing(target, with: node); selected = moving; maximized = nil
    }
    func add(_ kind: BenchKind, path: String? = nil, onto target: UUID? = nil) {
        let p = BenchPanel(kind: kind, paths: path.map { [$0] } ?? [])
        panels[p.id] = p
        if let target = target ?? selected, panels[target] != nil {
            root = root.replacing(target, with: .split(UUID(), false, 0.5, .leaf(target), .leaf(p.id)))
        }
        selected = p.id; maximized = nil
        if let path { record(path) }
    }
    func addSignal(_ path: String, to id: UUID? = nil) {
        if let id = id ?? (selected.flatMap{panels[$0]?.kind == .graph ? $0 : nil} ?? root.ids.first{panels[$0]?.kind == .graph}), panels[id]?.kind == .graph {
            if !(panels[id]?.paths.contains(path) ?? false) { panels[id]?.paths.append(path) }
            selected = id; record(path)
        } else { add(.graph, path: path, onto: id) }
    }
    func record(_ path: String) {
        recent.removeAll { $0 == path }; recent.insert(path, at: 0); recent = Array(recent.prefix(12))
        defaults.set(recent, forKey: "bench.recent")
    }
    func favorite(_ path: String) {
        if favorites.contains(path) { favorites.removeAll { $0 == path } } else { favorites.append(path) }
        defaults.set(favorites, forKey: "bench.favorites")
    }
    func resize(_ id: UUID, _ fraction: Double) { root = root.resizing(id, fraction) }
}

enum BenchEdge: String, CaseIterable {
    case left, right, top, bottom
    var vertical: Bool { self == .top || self == .bottom }
    var before: Bool { self == .left || self == .top }
}

struct BenchSignal: Identifiable, Sendable {
    let path: String
    let title: String
    let unit: String
    let group: String
    var id: String { path }
    @MainActor static func available(_ clock: RouteClock) -> [Self] {
        guard let drive = clock.drive else { return all }
        return drive.browserSignals
    }
    static func descriptors(_ paths:[String],units:[String:String]) -> [Self] {
        paths.map { path in
            let parts = path.components(separatedBy: ".")
            let known = all.first { $0.path == path }
            return Self(path: path, title: known?.title ?? (parts.count>1 ? parts.dropFirst().joined(separator:".") : path),
                        unit: DriveData.unit(path,fields:units), group: parts.count > 1 ? parts[0] : "기타")
        }
    }
    static let all = [
        Self(path: "carState.vEgo", title: "차량 속도", unit: "km/h", group: "carState"),
        Self(path: "carState.steeringAngleDeg", title: "조향각", unit: "°", group: "carState"),
        Self(path: "carState.aEgo", title: "종방향 가속도", unit: "m/s²", group: "carState"),
        Self(path: "controlsState.targetSpeed", title: "목표 속도", unit: "km/h", group: "controlsState")
    ]
}

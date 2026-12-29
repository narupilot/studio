import SwiftUI
import Observation

struct StudioItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var path: String
    var kind: String = "계기"
    var x: Double = 960
    var y: Double = 540
    var width: Double = 300
    var height: Double = 140
    var rotation: Double = 0
    var anchorX: Double = 0.5
    var anchorY: Double = 0.5
    var opacity: Double = 1
    var fontSize: Double = 38
    var color: String = "민트"
    var visible = true
    var locked = false
    var group: UUID?
    var decimals:Int?
    var backgroundAlpha:Double?
    var outline:Bool?
    var fillCamera:Bool?
    var cropZoom:Double?
    var traceSeconds:Double?
    var birdsEye:Bool?
    var cameraOverlay:CameraOverlay?
    var activeOverlay: CameraOverlay? {
        guard kind=="카메라", !projectsRoad, CameraOverlay.supports(path), cameraOverlay?.enabled==true else {return nil}
        return cameraOverlay
    }
    var inference:InferenceSettings?
    var projectsRoad:Bool {kind=="카메라" && birdsEye==true}
    var bounds: CGRect { CGRect(x: x-width/2, y: y-height/2, width: width, height: height) }
    var visualBounds: CGRect {
        let radians = rotation * .pi / 180
        let w = abs(cos(radians))*width + abs(sin(radians))*height
        let h = abs(sin(radians))*width + abs(cos(radians))*height
        return CGRect(x: x-w/2, y: y-h/2, width: w, height: h)
    }
}

struct StudioDocument: Codable, Equatable {
    var items: [StudioItem]
}

struct CanvasTransform {
    let viewport: CGSize
    let backing: CGFloat
    let zoom: CGFloat?
    let pan: CGSize
    var scale:CGFloat {
        if let zoom {return max(0.001,zoom/max(1,backing))}
        return max(0.001,min(viewport.width/StudioGeometry.size.width,viewport.height/StudioGeometry.size.height))
    }
    var center:CGPoint {CGPoint(x: viewport.width/2+pan.width,y: viewport.height/2+pan.height)}
    var origin:CGPoint {CGPoint(x:center.x-960*scale,y:center.y-540*scale)}
    func view(_ p:CGPoint)->CGPoint { CGPoint(x:origin.x+p.x*scale,y:origin.y+p.y*scale) }
    static func document(_ p:CGPoint, origin:CGPoint, scale:CGFloat)->CGPoint {
        CGPoint(x:(p.x-origin.x)/scale,y:(p.y-origin.y)/scale)
    }
    func output(_ p:CGPoint, size:CGSize)->CGPoint {
        CGPoint(x:p.x*size.width/1920,y:p.y*size.height/1080)
    }
}

enum StudioGeometry {
    static let size = CGSize(width: 1920, height: 1080)
    static func rotated(_ p: CGPoint, degrees: Double) -> CGPoint {
        let a = degrees * .pi / 180
        return CGPoint(x: p.x*cos(a)-p.y*sin(a), y: p.x*sin(a)+p.y*cos(a))
    }
    static func snap(_ value: Double, to candidates: [Double], threshold: Double) -> Double {
        guard let near = candidates.min(by: { abs($0-value) < abs($1-value) }), abs(near-value) <= threshold else { return value }
        return near
    }
    static func resize(_ item: StudioItem, handle: Int, delta: CGPoint, proportional: Bool, centered: Bool) -> StudioItem {
        let directions: [(Double, Double)] = [(-1,-1),(0,-1),(1,-1),(1,0),(1,1),(0,1),(-1,1),(-1,0)]
        guard directions.indices.contains(handle) else { return item }
        let (dx,dy) = directions[handle]
        let d = rotated(delta, degrees: -item.rotation)
        let factor = centered ? 2.0 : 1.0
        var w = max(20, item.width + dx * d.x * factor)
        var h = max(20, item.height + dy * d.y * factor)
        if proportional {
            let ratio = item.width / max(1, item.height)
            if dx == 0 || (dy != 0 && abs(h-item.height)/max(1,item.height) > abs(w-item.width)/max(1,item.width)) {
                w = max(20, h*ratio)
            } else { h = max(20, w/ratio) }
        }
        let shift = centered ? CGPoint.zero : rotated(CGPoint(x: dx*(w-item.width)/2, y: dy*(h-item.height)/2), degrees: item.rotation)
        var result = item
        result.width = w; result.height = h
        result.x += shift.x; result.y += shift.y
        return result
    }
}

@MainActor @Observable final class StudioModel {
    var items: [StudioItem]
    var selection: Set<UUID> = []
    var clean = false
    var zoom: Double = 1
    var fitMode = true
    var aspectLocked = false
    var pan: CGSize = .zero
    var grid = false
    var guides = true
    var safeArea = false
    var snapping = true
    var activeGuidesX: [Double] = []
    var activeGuidesY: [Double] = []
    var toolPan = false
    var saved = true
    var saveError: String?
    private var past: [[StudioItem]] = []
    private var future: [[StudioItem]] = []
    private var gestureStart: [StudioItem]?
    private let storageKey = "naru.studio.document.v1"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let doc = try? JSONDecoder().decode(StudioDocument.self, from: data) {
            items = doc.items
        } else {
            items = [
                StudioItem(name: "속도", path: "carState.vEgo", x: 260, y: 900, width: 360, height: 150),
                StudioItem(name: "가속도", path: "carState.aEgo", x: 1550, y: 920, width: 430, height: 110)
            ]
        }
    }
    var selected: StudioItem? { items.first { selection.contains($0.id) } }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }
    func checkpoint() {
        past.append(items)
        if past.count > 100 { past.removeFirst() }
        future.removeAll(); saved = false
    }
    func beginGesture() { if gestureStart == nil { gestureStart = items } }
    func endGesture() {
        if let old = gestureStart, old != items {
            past.append(old); if past.count > 100 { past.removeFirst() }
            future.removeAll(); saved = false
        }
        gestureStart = nil; activeGuidesX = []; activeGuidesY = []
    }
    func undo() {
        guard let old = past.popLast() else { return }
        future.append(items); items = old; selection.formIntersection(Set(items.map(\.id))); saved = false
    }
    func redo() {
        guard let next = future.popLast() else { return }
        past.append(items); items = next; selection.formIntersection(Set(items.map(\.id))); saved = false
    }
    func applyTemplate(_ data:Data) throws {
        let doc=try JSONDecoder().decode(StudioDocument.self,from:data)
        guard doc.items.count<=2000,Set(doc.items.map{$0.id}).count==doc.items.count,
              doc.items.allSatisfy({ i in
                  abs(i.x)<=100000 && abs(i.y)<=100000 && abs(i.rotation)<=100000 &&
                  (1...32768).contains(i.width) && (1...32768).contains(i.height) &&
                  (0...1).contains(i.opacity) && (0...1).contains(i.anchorX) && (0...1).contains(i.anchorY) &&
                  (1...1024).contains(i.fontSize) && (0...8).contains(i.decimals ?? 0) &&
                  (1...100).contains(i.cropZoom ?? 1) && (0.01...86400).contains(i.traceSeconds ?? 10)
              }) else {throw DriveFailure("중복 레이어 또는 지원하지 않는 템플릿 크기입니다.")}
        checkpoint()
        selection=[]
        items=doc.items
    }
    func save() {
        do {
            let data = try JSONEncoder().encode(StudioDocument(items: items))
            defaults.set(data, forKey: storageKey)
            saved = true; saveError = nil
        } catch {
            saved = false; saveError = "저장하지 못했습니다. \(error.localizedDescription)"
        }
    }
    func loadExample(count: Int) {
        checkpoint()
        let paths = ["carState.vEgo", "route.distance", "route.time"]
        items = (0..<max(0, min(count, 1000))).map { i in
            StudioItem(name: "계기 \(i + 1)", path: paths[i % paths.count],
                       x: 100 + Double(i % 12) * 155, y: 55 + Double((i / 12) % 20) * 54,
                       width: 140, height: 48, fontSize: 22)
        }
        selection = []
    }
    func addMiciCamera() {
        let camera=StudioItem(name:"Mici 전방",path:"Road",kind:"카메라",
                              width:1920,height:1080,fillCamera:false,cameraOverlay:CameraOverlay(enabled:true))
        checkpoint()
        let full=CGRect(origin:.zero,size:StudioGeometry.size)
        let background=items.lastIndex(where:{$0.visible && $0.kind=="카메라" && $0.bounds.contains(full)})
        items.insert(camera,at:background.map{$0+1} ?? 0)
        selection=[camera.id]
    }
    func addElement(_ kind: String) {
        checkpoint()
        let item = StudioItem(name: kind == "텍스트" ? "제목" : kind,
                              path: kind == "카메라" ? "Wide" : kind == "그래프" ? "carState.vEgo" : "", kind: kind,
                              width: kind == "카메라" || kind == "그래프" ? 640 : 320,
                              height: kind == "카메라" ? 360 : kind == "그래프" ? 240 : 120)
        items.append(item); selection = [item.id]
    }
    func addSignal(_ path: String) {
        checkpoint()
        let names = ["carState.vEgo":"속도", "route.distance":"주행 거리", "carState.aEgo":"가속도", "carState.steeringAngleDeg":"조향각", "controlsState.targetSpeed":"목표 속도", "route.time":"주행 시간"]
        let item = StudioItem(name: names[path] ?? path, path: path)
        items.append(item); selection = [item.id]
    }
    func select(_ id: UUID, extend: Bool = false, preserve: Bool = false) {
        guard let item = items.first(where: { $0.id == id }), !item.locked, item.visible else { return }
        let ids = Set(items.filter { $0.id == id || (item.group != nil && $0.group == item.group) }.filter { !$0.locked && $0.visible }.map(\.id))
        if extend { if selection.contains(id) { selection.subtract(ids) } else { selection.formUnion(ids) } }
        else if !preserve || !selection.contains(id) { selection = ids }
    }
    func update(_ id: UUID, _ change: (inout StudioItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        checkpoint(); change(&items[i])
        if !items[i].visible || items[i].locked { selection.remove(id) }
    }
    func updateSelection(_ change: (inout StudioItem) -> Void) {
        guard items.contains(where: { selection.contains($0.id) && !$0.locked }) else { return }
        if gestureStart == nil { checkpoint() }
        for i in items.indices where selection.contains(items[i].id) && !items[i].locked { change(&items[i]) }
    }
    func deleteSelection() {
        guard items.contains(where: { selection.contains($0.id) && !$0.locked }) else { return }
        checkpoint(); items.removeAll { selection.contains($0.id) && !$0.locked }; selection = []
    }
    func duplicate() {
        let originals = items.filter { selection.contains($0.id) && !$0.locked }
        guard !originals.isEmpty else { return }
        checkpoint()
        var ids = Set<UUID>()
        var groups: [UUID: UUID] = [:]
        for var item in originals {
            item.id = UUID(); item.x += 24; item.y += 24
            if let group = item.group {
                if groups[group] == nil { groups[group] = UUID() }
                item.group = groups[group]
            }
            ids.insert(item.id); items.append(item)
        }
        selection = ids
    }
    func groupSelection() {
        let editable = Set(items.filter { selection.contains($0.id) && !$0.locked }.map(\.id))
        guard editable.count > 1 else { return }
        checkpoint(); let group = UUID()
        for i in items.indices where editable.contains(items[i].id) { items[i].group = group }
    }
    func ungroupSelection() {
        checkpoint()
        for i in items.indices where selection.contains(items[i].id) { items[i].group = nil }
    }
    func reorder(_ id: UUID, before target: UUID) {
        guard id != target, let from = items.firstIndex(where: { $0.id == id }) else { return }
        checkpoint()
        let item = items.remove(at: from)
        if let to = items.firstIndex(where: { $0.id == target }) { items.insert(item, at: to) } else { items.append(item) }
    }
    func reorder(_ id: UUID, above target: UUID) {
        guard id != target, let from = items.firstIndex(where: { $0.id == id }) else { return }
        checkpoint()
        let item = items.remove(at: from)
        if let to = items.firstIndex(where: { $0.id == target }) { items.insert(item, at: to + 1) } else { items.append(item) }
    }
    enum Alignment { case left, centerX, right, top, centerY, bottom }
    func align(_ alignment: Alignment) {
        let selectedItems = items.filter { selection.contains($0.id) && !$0.locked && $0.visible }
        guard !selectedItems.isEmpty else { return }
        let bounds = selectedItems.count == 1 ? CGRect(origin: .zero, size: StudioGeometry.size) :
            selectedItems.reduce(CGRect.null) { $0.union($1.visualBounds) }
        checkpoint()
        for i in items.indices where selection.contains(items[i].id) && !items[i].locked && items[i].visible {
            let box = items[i].visualBounds
            switch alignment {
            case .left: items[i].x += bounds.minX - box.minX
            case .centerX: items[i].x += bounds.midX - box.midX
            case .right: items[i].x += bounds.maxX - box.maxX
            case .top: items[i].y += bounds.minY - box.minY
            case .centerY: items[i].y += bounds.midY - box.midY
            case .bottom: items[i].y += bounds.maxY - box.maxY
            }
        }
    }
    func distribute(horizontal: Bool) {
        let selectedItems = items.filter { selection.contains($0.id) && !$0.locked && $0.visible }
        guard selectedItems.count >= 3 else { return }
        let sorted = selectedItems.sorted {
            horizontal ? $0.visualBounds.minX < $1.visualBounds.minX : $0.visualBounds.minY < $1.visualBounds.minY
        }
        let bounds = sorted.reduce(CGRect.null) { $0.union($1.visualBounds) }
        let extent = horizontal ? bounds.width : bounds.height
        let occupied = sorted.reduce(0.0) { $0 + (horizontal ? $1.visualBounds.width : $1.visualBounds.height) }
        let gap = (extent - occupied) / Double(sorted.count - 1)
        var cursor = horizontal ? bounds.minX : bounds.minY
        checkpoint()
        for item in sorted {
            let box = item.visualBounds
            if let i = items.firstIndex(where: { $0.id == item.id }) {
                if horizontal { items[i].x += cursor - box.minX }
                else { items[i].y += cursor - box.minY }
            }
            cursor += (horizontal ? box.width : box.height) + gap
        }
    }
    func setRotation(_ id: UUID, degrees: Double) {
        guard degrees.isFinite, let i = items.firstIndex(where: { $0.id == id }), !items[i].locked else { return }
        let old = items[i]
        let local = CGPoint(x: (old.anchorX - 0.5) * old.width, y: (old.anchorY - 0.5) * old.height)
        let before = StudioGeometry.rotated(local, degrees: old.rotation)
        let after = StudioGeometry.rotated(local, degrees: degrees)
        checkpoint()
        items[i].x += before.x - after.x
        items[i].y += before.y - after.y
        items[i].rotation = degrees
    }
    func setDimension(_ id: UUID, width: Bool, value: Double) {
        guard value.isFinite, let i = items.firstIndex(where: { $0.id == id }), !items[i].locked else { return }
        let old = items[i]
        let maxW = 7680.0, maxH = 4320.0
        var w = width ? min(maxW, max(20, value)) : old.width
        var h = width ? old.height : min(maxH, max(20, value))
        if aspectLocked {
            let ratio = max(0.0001, old.width / max(1, old.height))
            if width { h = w / ratio } else { w = h * ratio }
            if w > maxW { w = maxW; h = w / ratio }
            if h > maxH { h = maxH; w = h * ratio }
            if w < 20 { w = 20; h = w / ratio }
            if h < 20 { h = 20; w = h * ratio }
        }
        checkpoint(); items[i].width = w; items[i].height = h
    }
    func nudge(dx: Double, dy: Double) {
        guard !selection.isEmpty else { return }
        checkpoint()
        for i in items.indices where selection.contains(items[i].id) && !items[i].locked { items[i].x += dx; items[i].y += dy }
    }
    func moveFrom(_ original: [StudioItem], delta: CGPoint, scale: Double) {
        let moving = original.filter { selection.contains($0.id) && !$0.locked }
        guard !moving.isEmpty else { return }
        let movingBounds = moving.reduce(CGRect.null) { $0.union($1.visualBounds) }
        var dx = Double(delta.x), dy = Double(delta.y)
        activeGuidesX = []; activeGuidesY = []
        if snapping {
            let others = original.filter { !selection.contains($0.id) && $0.visible }
            var xs: [Double] = [0, 960, 1920]
            var ys: [Double] = [0, 540, 1080]
            if grid {
                xs += stride(from: 0.0, through: 1920, by: 40).map { $0 }
                ys += stride(from: 0.0, through: 1080, by: 40).map { $0 }
            }
            for item in others {
                let bounds = item.visualBounds
                xs += [bounds.minX, bounds.midX, bounds.maxX]
                ys += [bounds.minY, bounds.midY, bounds.maxY]
            }
            let threshold = 6 / max(0.1, scale)
            func adjustment(edges: [Double], candidates: [Double], delta: Double) -> (Double, Double)? {
                var best: (Double, Double)?
                for edge in edges {
                    for candidate in candidates {
                        let offset = candidate - (edge + delta)
                        if abs(offset) <= threshold && (best == nil || abs(offset) < abs(best!.1)) {
                            best = (candidate, offset)
                        }
                    }
                }
                return best
            }
            if let match = adjustment(edges: [movingBounds.minX, movingBounds.midX, movingBounds.maxX], candidates: xs, delta: dx) {
                dx += match.1; activeGuidesX = [match.0]
            }
            if let match = adjustment(edges: [movingBounds.minY, movingBounds.midY, movingBounds.maxY], candidates: ys, delta: dy) {
                dy += match.1; activeGuidesY = [match.0]
            }
        }
        let oldByID = Dictionary(uniqueKeysWithValues: moving.map { ($0.id, $0) })
        for i in items.indices where selection.contains(items[i].id) && !items[i].locked {
            if let old = oldByID[items[i].id] { items[i].x = old.x+dx; items[i].y = old.y+dy }
        }
    }
}

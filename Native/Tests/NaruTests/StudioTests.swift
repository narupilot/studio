import Testing
import Foundation
import CoreGraphics
@testable import Naru

struct StudioGeometryTests {
    @Test func canvasAndRotation() {
        #expect(StudioGeometry.size == CGSize(width: 1920, height: 1080))
        let p = StudioGeometry.rotated(CGPoint(x: 10, y: 0), degrees: 90)
        #expect(abs(p.x) < 0.0001)
        #expect(abs(p.y - 10) < 0.0001)
        var item = StudioItem(name: "속도", path: "carState.vEgo", x: 100, y: 100, width: 80, height: 40)
        item.rotation = 90
        #expect(abs(item.visualBounds.width - 40) < 0.0001)
        #expect(abs(item.visualBounds.height - 80) < 0.0001)
    }
    @Test func resizeKeepsOppositeCorner() {
        let item = StudioItem(name: "속도", path: "carState.vEgo", x: 100, y: 100, width: 80, height: 40)
        let resized = StudioGeometry.resize(item, handle: 4, delta: CGPoint(x: 20, y: 10), proportional: false, centered: false)
        #expect(resized.width == 100)
        #expect(resized.height == 50)
        #expect(resized.bounds.minX == item.bounds.minX)
        #expect(resized.bounds.minY == item.bounds.minY)
    }
    @Test func centeredProportionalResize() {
        let item = StudioItem(name: "속도", path: "carState.vEgo", x: 100, y: 100, width: 80, height: 40)
        let resized = StudioGeometry.resize(item, handle: 4, delta: CGPoint(x: 20, y: 10), proportional: true, centered: true)
        #expect(resized.width == 120)
        #expect(resized.height == 60)
        #expect(resized.x == item.x && resized.y == item.y)
    }
    @Test func rotatedResize() {
        var item = StudioItem(name: "속도", path: "carState.vEgo", x: 100, y: 100, width: 80, height: 40)
        item.rotation = 90
        let resized = StudioGeometry.resize(item, handle: 3, delta: CGPoint(x: 0, y: 20), proportional: false, centered: false)
        #expect(abs(resized.width - 100) < 0.0001)
        #expect(abs(resized.y - 110) < 0.0001)
    }
}

@MainActor struct StudioModelTests {
    private func fresh() -> (StudioModel, UserDefaults, String) {
        let key = "naru.tests.studio." + UUID().uuidString
        let defaults = UserDefaults(suiteName: key)!
        return (StudioModel(defaults: defaults), defaults, key)
    }
    @Test func editingHistoryAndGroups() {
        let (model, defaults, key) = fresh()
        defer { defaults.removePersistentDomain(forName: key) }
        let original = model.items
        model.selection = Set(original.map(\.id))
        model.groupSelection()
        #expect(model.items.allSatisfy { $0.group != nil })
        model.duplicate()
        #expect(model.items.count == original.count * 2)
        model.undo()
        #expect(model.items.count == original.count)
        model.redo()
        #expect(model.items.count == original.count * 2)
        model.deleteSelection()
        #expect(model.items.count == original.count * 2)
        #expect(model.selection.isEmpty)
        model.selection = Set(model.items.suffix(original.count).map(\.id))
        model.deleteSelection()
        #expect(model.items.count == original.count)
    }
    @Test func moveAndUndo() {
        let (model, defaults, key) = fresh()
        defer { defaults.removePersistentDomain(forName: key) }
        model.snapping = false
        let original = model.items
        model.selection = [original[0].id]
        model.beginGesture()
        model.moveFrom(original, delta: CGPoint(x: 20, y: 30), scale: 1)
        model.moveFrom(original, delta: CGPoint(x: 40, y: 50), scale: 1)
        model.endGesture()
        #expect(model.items[0].x == original[0].x + 40)
        model.undo()
        #expect(model.items == original)
        model.redo()
        #expect(model.items[0].y == original[0].y + 50)
    }
    @Test func persistenceAndFailure() {
        let (model, defaults, key) = fresh()
        defer { defaults.removePersistentDomain(forName: key) }
        model.addSignal("carState.aEgo")
        model.save()
        #expect(model.saved)
        #expect(StudioModel(defaults: defaults).items == model.items)
        model.items[0].x = .nan
        model.save()
        #expect(!model.saved && model.saveError != nil)
        #expect(StudioModel(defaults: defaults).items.count == model.items.count)
    }
    @Test func reorderAndStress() {
        let (model, defaults, key) = fresh()
        defer { defaults.removePersistentDomain(forName: key) }
        model.loadExample(count: 500)
        #expect(model.items.count == 500)
        let first = model.items[0].id
        let target = model.items[10].id
        model.reorder(first, above: target)
        #expect(model.items[9].id == target && model.items[10].id == first)
        model.undo()
        #expect(model.items[0].id == first)
    }
}

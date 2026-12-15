import Foundation
import Testing
@testable import Naru

@Suite @MainActor struct BenchTests {
    @Test func presetsHaveExpectedPanels() {
        let model = BenchModel()
        let expected: [[BenchKind]] = [
            [.camera],
            [.camera, .camera],
            [.graph, .graph],
            [.camera, .graph],
            [.camera, .map, .graph]
        ]
        for (index, kinds) in expected.enumerated() {
            model.preset(index)
            #expect(model.root.ids.compactMap { model.panels[$0]?.kind } == kinds)
            #expect(model.root.ids.count == model.panels.count)
            #expect(model.selected == model.root.ids.first)
        }
        model.preset(1)
        let sources = model.root.ids.compactMap { model.panels[$0]?.source }
        #expect(Set(sources).count == 2)
    }

    @Test func dockingPreservesPanelsAndOrder() throws {
        let model = BenchModel()
        model.preset(1)
        let ids = model.root.ids
        let first = try #require(ids.first)
        let second = try #require(ids.last)
        model.dock(first, onto: second, edge: .bottom)
        #expect(model.root.ids == [second, first])
        #expect(model.selected == first)
        #expect(model.panels.count == 2)
        if case .split(_, let vertical, _, _, _) = model.root {
            #expect(vertical)
        } else {
            Issue.record("Docking should preserve a split")
        }
        model.dock(first, onto: first, edge: .left)
        #expect(model.root.ids == [second, first])
    }

    @Test func duplicateRemoveAndMaximize() throws {
        let model = BenchModel()
        let original = try #require(model.selected)
        model.duplicate(original)
        let copy = try #require(model.selected)
        #expect(copy != original)
        #expect(model.root.ids == [original, copy])
        model.maximize()
        #expect(model.maximized == copy)
        model.maximize()
        #expect(model.maximized == nil)
        model.remove(copy)
        #expect(model.root.ids == [original])
        #expect(model.panels.count == 1)
        model.remove(original)
        #expect(model.root.ids == [original])
        #expect(model.notice != nil)
    }

    @Test func splitMinimumAndResizeBounds() {
        let model = BenchModel()
        model.preset(3)
        let minimum = model.root.minimum(panels: model.panels)
        #expect(minimum.width == 507)
        #expect(minimum.height == 190)
        if case .split(let id, _, _, _, _) = model.root {
            model.resize(id, 9)
            if case .split(_, _, let fraction, _, _) = model.root {
                #expect(fraction == 0.85)
            } else { Issue.record("Expected split") }
            model.resize(id, -2)
            if case .split(_, _, let fraction, _, _) = model.root {
                #expect(fraction == 0.15)
            } else { Issue.record("Expected split") }
        } else { Issue.record("Expected split") }
    }

    @Test func snapshotRoundTrip() throws {
        let model = BenchModel()
        model.preset(4)
        let snapshot = BenchSnapshot(root: model.root, panels: model.panels)
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(BenchSnapshot.self, from: data)
        #expect(decoded.root.ids == model.root.ids)
        #expect(decoded.panels.count == model.panels.count)
        for id in decoded.root.ids {
            #expect(decoded.panels[id]?.kind == model.panels[id]?.kind)
            #expect(decoded.panels[id]?.paths == model.panels[id]?.paths)
        }
    }
}

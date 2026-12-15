import Testing
@testable import Naru

@Suite @MainActor struct CatalogTests {
    @Test func fixturesAndAppend() {
        let model = CatalogModel()
        #expect(model.records.count == 100)
        #expect(model.duration(1) == 480)
        #expect(model.duration(2) == 4200)
        #expect(model.durationText(2) == "1:10:00")
        for count in [0, 1, 100, 1200] {
            model.load(count)
            #expect(model.records.count == count)
            #expect(model.visible.count == count)
        }
        model.update([1]) { $0.customName = "수정한 주행" }
        model.appendFixture()
        #expect(model.records.count == 1201)
        #expect(model.name(1) == "수정한 주행")
        #expect(model.selection == [1201])
    }

    @Test func filteringSelectionAndProtection() {
        let model = CatalogModel()
        model.load(20)
        model.query = "수정"
        #expect(model.visible.isEmpty)
        model.update([2]) { $0.customName = "수정 주행"; $0.tags.insert("기록") }
        #expect(model.visible == [2])
        model.query = "기록"
        #expect(model.visible == [2])
        model.query = ""
        model.select(2)
        model.select(4, modifiers: [.shift])
        #expect(model.selected == [2, 3, 4])
        model.select(7, modifiers: [.command])
        model.remove([2, 7])
        #expect(model.records[2] == nil)
        #expect(model.records[7]?.protected == true)
    }

    @Test func independentStatusesAndOrdering() {
        let model = CatalogModel()
        model.load(100)
        #expect(model.records.values.contains { !$0.connected })
        #expect(model.records.values.contains { $0.integrity == .damaged })
        #expect(model.records.values.contains { $0.sync == .conflict })
        #expect(model.records.values.contains { $0.completeness == .partial })
        model.update([1]) { $0.connected = false; $0.sync = .conflict }
        #expect(model.records[1]?.integrity == .verified)
        #expect(model.records[1]?.completeness == .complete)
        model.scope = .offline
        #expect(model.visible.contains(1))
        model.scope = .all
        model.sort = .duration
        model.ascending = false
        let durations = model.visible.map { model.duration($0) }
        #expect(durations == durations.sorted(by: >))
        model.grouped = true
        let days = model.visible.map { model.dayKey($0) }
        #expect(days == days.sorted(by: >))
    }
}

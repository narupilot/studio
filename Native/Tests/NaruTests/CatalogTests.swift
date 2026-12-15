import Foundation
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

@Suite @MainActor struct CatalogDiskTests {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @Test func groupingAndPersistence() async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input", isDirectory: true)
        let segment = input.appendingPathComponent("2026-01-01--10-20-30--3", isDirectory: true)
        try FileManager.default.createDirectory(at: segment, withIntermediateDirectories: true)
        try Data("log payload".utf8).write(to: segment.appendingPathComponent("rlog.zst"))
        let storage = root.appendingPathComponent("store", isDirectory: true)
        let model = CatalogModel(live: true, storageURL: storage)
        #expect(model.records.isEmpty)
        let ids = try await model.ingest(input, copy: true)
        let id = try #require(ids.first)
        #expect(model.name(id) == "2026-01-01--10-20-30")
        #expect(model.files(id).first?.segment == 3)
        #expect(model.files(id).first?.url.path.hasPrefix(storage.path) == true)
        model.update([id]) { $0.tags.insert("검토"); $0.customName = "수정 주행" }
        model.setDuration(123, for: id)
        try await model.verify(ids)
        let recovered = CatalogModel(live: true, storageURL: storage)
        #expect(recovered.name(id) == "수정 주행")
        #expect(recovered.duration(id) == 123)
        #expect(recovered.records[id]?.tags.contains("검토") == true)
        #expect(recovered.records[id]?.integrity == .verified)
        do { _ = try await recovered.ingest(input, copy: true); Issue.record("Duplicate import succeeded") }
        catch CatalogIOError.duplicate {}
    }

    @Test func damageAndRelink() async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("drive.rlog.zst")
        let original = Data("original log".utf8)
        try original.write(to: source)
        let model = CatalogModel(live: true, storageURL: root.appendingPathComponent("store"))
        let ids = try await model.ingest(source, copy: false)
        let id = try #require(ids.first)
        try Data("changed".utf8).write(to: source)
        do { try await model.verify(ids); Issue.record("Damaged file passed verification") }
        catch CatalogIOError.unreadable {}
        #expect(model.records[id]?.integrity == .damaged)
        do { try await model.relink(id, to: source); Issue.record("Mismatched file was relinked") }
        catch CatalogIOError.unreadable {}
        try original.write(to: source)
        try await model.relink(id, to: source)
        #expect(model.records[id]?.connected == true)
        #expect(model.records[id]?.integrity == .verified)
    }

    @Test func conflictAndBackupRecovery() async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("abc--0--rlog.zst")
        try Data("first".utf8).write(to: input)
        let store = root.appendingPathComponent("store")
        let model = CatalogModel(live: true, storageURL: store)
        let ids = try await model.ingest(input, copy: true)
        let id = try #require(ids.first)
        model.update(ids) { $0.note = "백업" }
        try Data("different".utf8).write(to: input)
        do { _ = try await model.ingest(input, copy: true); Issue.record("Conflicting file accepted") }
        catch CatalogIOError.conflict {}
        #expect(model.files(id).count == 1)
        try Data("broken".utf8).write(to: store.appendingPathComponent("catalog.json"))
        let recovered = CatalogModel(live: true, storageURL: store)
        #expect(recovered.records[id] != nil)
        #expect(recovered.storageError != nil)
    }

    @Test func routeLayouts() {
        let root = URL(fileURLWithPath: "/tmp/routeRoot", isDirectory: true)
        let flat = root.appendingPathComponent("abc--12--fcamera.hevc")
        let nested = root.appendingPathComponent("abc/12/fcamera.hevc")
        let segment = root.appendingPathComponent("abc--12/fcamera.hevc")
        for url in [flat, nested, segment] {
            let identity = CatalogDisk.identity(url, root: root)
            #expect(identity.0 == "abc")
            #expect(identity.1 == 12)
            #expect(identity.2 == "fcamera.hevc")
        }
        #expect(CatalogDisk.supported("abc--12--rlog.zst"))
        #expect(CatalogDisk.supported("drive.rlog.zst"))
        #expect(!CatalogDisk.supported("notes.txt"))
    }
}

import Foundation
import Testing
@testable import Naru

@Suite @MainActor struct CatalogTests {
    @Test func recordingDateDoesNotReplaceTheImportedFileDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CatalogModel(live: true, storageURL: root)
        let fileDate = Date(timeIntervalSince1970: 1_835_000_000)
        var record = CatalogRecord(id: 101, connected: true, protected: false, indexed: false,
            audio: false, gps: false, recordedDate: fileDate, dateFromName: false)
        model.records[101] = record
        #expect(model.dateSource(101) == "파일 수정 일시")
        #expect(model.sizeText(101) == "미확인")
        record.bytes = 2048
        model.records[101] = record
        #expect(model.sizeText(101) == ByteCountFormatter.string(fromByteCount: 2048, countStyle: .file))
        let oldText = model.dateText(101)
        record.logDetails = ["initWallTimeNS": "1772040629609080211"]
        model.records[101] = record
        #expect(model.dateSource(101) == "기기 기록 일시")
        #expect(model.dateText(101) != oldText)
        #expect(model.records[101]?.recordedDate == fileDate)
        model.query = "2026.02"
        #expect(model.visible == [101])
        record.logDetails = ["initWallTimeNS": "0"]
        model.records[101] = record
        #expect(model.dateText(101) == oldText)
    }

    @Test func fixturesAndAppend() {
        let model = CatalogModel(live: false)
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
        let model = CatalogModel(live: false)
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
        let model = CatalogModel(live: false)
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
    @Test func referenceManifestDoesNotReadOrProbeMedia() async throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        for n in 0..<300 where n != 100 {
            let file = input.appendingPathComponent("route--\(n)--fcamera.hevc")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 8 * 1024 * 1024)
            try handle.close()
        }
        let model = CatalogModel(live: true, storageURL: root.appendingPathComponent("store"))
        let ids = try await model.ingest(input, copy: false)
        let id = try #require(ids.first)
        #expect(ids.count == 1)
        #expect(model.files(id).count == 299)
        #expect(model.records[id]?.hashes.isEmpty == true)
        #expect(model.records[id]?.integrity == .unchecked)
        #expect(model.records[id]?.completeness == .partial)
        #expect(model.duration(id) == 0)
        let bytes = try #require(model.records[id]?.bytes)
        #expect(bytes == Int64(model.files(id).count) * 8 * 1024 * 1024)
        do { _ = try await model.ingest(input, copy: false); Issue.record("Duplicate import succeeded") }
        catch CatalogIOError.duplicate {}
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
        #expect(model.records[id]?.integrity == .unchecked)
        #expect(model.records[id]?.hashes.isEmpty == true)
        do { try await model.relink(id, to: source); Issue.record("Unverified reference was relinked") }
        catch CatalogIOError.unverifiedRelink {}
        try await model.verify(ids)
        #expect(model.records[id]?.integrity == .baseline)
        try await model.verify(ids)
        #expect(model.records[id]?.integrity == .verified)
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


@MainActor struct CatalogPublicationTests {
    @Test func streamNotesCannotRestoreRemovedOrReplacedRecords() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let source=root.appendingPathComponent("drive--0")
        let store=root.appendingPathComponent("library")
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        try Data([1]).write(to:source.appendingPathComponent("rlog.zst"))
        let catalog=CatalogModel(live:true,storageURL:store)
        let ids=try await catalog.ingest(source,copy:false)
        let id=try #require(ids.first)
        let originals=catalog.files(id)
        catalog.recordDetails(id,for:[]){$0.seconds=99}
        #expect(catalog.records[id]?.seconds != 99)
        catalog.recordDetails(id,for:originals){$0.seconds=12}
        catalog.update(ids){$0.note="last edit"}
        let disk=CatalogModel(live:true,storageURL:store)
        #expect(disk.records[id]?.seconds==12 && disk.records[id]?.note=="last edit")
        catalog.recordDetails(id,for:originals){$0.seconds=15}
        catalog.remove(ids)
        catalog.recordDetails(id,for:originals){$0.seconds=18}
        let finish=CatalogModel(live:true,storageURL:store)
        #expect(finish.records[id]==nil && catalog.records[id]==nil)
    }
}

private extension CatalogModel {
    func appendFixture() {
        guard !isLive else { return }
        let id = (records.keys.max() ?? 0) + 1
        records[id] = CatalogRecord(id: id, connected: true, protected: false, indexed: false, audio: true, gps: true)
        scope = .all
        collection = nil
        query = ""
        select(id)
    }
}

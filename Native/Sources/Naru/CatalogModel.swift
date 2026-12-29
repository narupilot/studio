import SwiftUI
import Observation
import AppKit

enum CatalogScope: String, CaseIterable, Identifiable {
    case all = "전체 주행", offline = "연결 끊김", protected = "보호된 주행", selected = "선택한 주행"
    var id: Self { self }
    var icon: String {
        switch self {
        case .all: return "film.stack"
        case .offline: return "externaldrive.badge.exclamationmark"
        case .protected: return "lock.shield"
        case .selected: return "checkmark.circle"
        }
    }
}

enum CatalogColumn: String, CaseIterable, Identifiable {
    case name = "주행 이름", date = "기록 / 파일 일시", duration = "길이", size = "크기", status = "상태"
    var id: Self { self }
    var defaultWidth: CGFloat {
        switch self {
        case .name: return 240
        case .date: return 155
        case .duration: return 75
        case .size: return 85
        case .status: return 100
        }
    }
}

enum CatalogIntegrity: String, CaseIterable, Codable {
    case verified = "검증 완료", unchecked = "검증 대기", baseline = "기준 해시 저장됨", damaged = "손상 감지"
}
enum CatalogSync: String, CaseIterable, Codable {
    case synced = "동기화 완료", pending = "동기화 대기", conflict = "충돌"
}
enum CatalogCompleteness: String, CaseIterable, Codable {
    case complete = "완전함", partial = "일부 누락", unknown = "확인 전"
}

struct CatalogRecord: Identifiable, Codable {
    let id: Int
    var tags: Set<String> = []
    var collections: Set<String> = []
    var connected: Bool
    var protected: Bool
    var indexed: Bool
    var audio: Bool
    var gps: Bool
    var positionChecked:Bool?
    var video: Bool = true
    var integrity: CatalogIntegrity = .verified
    var sync: CatalogSync = .synced
    var completeness: CatalogCompleteness = .complete
    var relinkPath: String? = nil
    var note: String = ""
    var customName: String? = nil
    var sources: [SourceFile] = []
    var hashes: [String: String] = [:]
    var bookmarks: [String: Data] = [:]
    var origins: Set<String> = []
    var originalPaths: [String: String] = [:]
    var routeKey: String? = nil
    var recordedDate: Date? = nil
    var dateFromName: Bool? = nil

    // The device's initData clock is useful for grouping and sorting. It never
    // replaces the monotonic timestamps used for playback or analysis.
    var deviceDate: Date? {
        guard let raw = logDetails?["initWallTimeNS"], let value = Int64(raw), value > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1e9)
    }
    var displayDate: Date? { deviceDate ?? recordedDate }
    var seconds: Double? = nil
    var estimatedSeconds: Bool? = nil
    var bytes: Int64? = nil
    var segmentSeconds: [Int: Double] = [:]
    var width: Int? = nil
    var height: Int? = nil
    var fps: Double? = nil
    var logDetails: [String:String]? = nil
    var manuallyDisconnected: Bool? = nil
    var mountAdjustment: MountAdjustment? = nil
}

@MainActor @Observable final class CatalogModel {
    var query = ""
    var selected: Set<Int> = []
    var records: [Int: CatalogRecord] = [:] {
        didSet { revision &+= 1; videoCache.removeAll(keepingCapacity: true) }
    }
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var videoCache: [Int: URL?] = [:]
    private struct VisibilityKey: Equatable {
        let revision: Int
        let query: String
        let scope: CatalogScope
        let collection: String?
        let sort: CatalogColumn
        let ascending: Bool
        let grouped: Bool
        let selected: Set<Int>
    }
    @ObservationIgnored private var visibleCache: (VisibilityKey, [Int])?
    var scope: CatalogScope = .all
    var collection: String? = nil
    var collections: Set<String> = ["출퇴근", "주말 주행"]
    var gallery = false
    var sort: CatalogColumn = .date
    var ascending = true
    var grouped = false
    var rowHeight: Double = 52
    var columns: [CatalogColumn] = CatalogColumn.allCases
    var widths: [CatalogColumn: CGFloat] = [:]
    var anchor: Int?
    @ObservationIgnored private let live: Bool
    @ObservationIgnored private let storage: URL
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var accessURLs: [URL] = []
    @ObservationIgnored private var scopes: [String: Data] = [:]
    @ObservationIgnored private var writable = true
    var storageError: String?

    convenience init() { self.init(live: true) }
    init(live: Bool, storageURL: URL? = nil) {
        self.live = live
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        storage = storageURL ?? base.appendingPathComponent("Naru/Catalog", isDirectory: true)
        if live {
            collections = []
            restore()
        }
        #if DEBUG
        if !live { load(100) }
        #endif
    }
    deinit { for url in accessURLs { url.stopAccessingSecurityScopedResource() } }

    // Background metadata and explicit edits share one ordered writer. A late
    // stream completion cannot overwrite a newer user edit or a removed route.
    private let writer=DispatchQueue(label:"studio.narupilot.catalog",qos:.utility)
    private struct DiskState: Codable, Sendable {
        var records: [Int: CatalogRecord]
        var collections: Set<String>
        var nextID: Int
        var scopes: [String: Data]?
    }
    private var stateURL: URL { storage.appendingPathComponent("catalog.json") }
    private var backupURL: URL { storage.appendingPathComponent("catalog.backup.json") }
    private func restore() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stateURL.path) || fm.fileExists(atPath: backupURL.path) else { return }
        var state: DiskState?
        for url in [stateURL, backupURL] {
            if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(DiskState.self, from: data) {
                state = decoded
                if url == backupURL { storageError = "백업에서 라이브러리를 복구했습니다." }
                break
            }
        }
        guard let state else {
            writable = false
            storageError = "라이브러리와 백업을 읽을 수 없습니다. 기존 데이터를 보호하기 위해 저장을 중지했습니다."
            return
        }
        records = state.records
        collections = state.collections
        var resolvedScopes: [(old: String, url: URL)] = []
        for (path, bookmark) in state.scopes ?? [:] {
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                                           relativeTo: nil, bookmarkDataIsStale: &stale) else {
                scopes[path] = bookmark
                continue
            }
            if resolved.startAccessingSecurityScopedResource() { accessURLs.append(resolved) }
            scopes[resolved.path] = stale ? ((try? resolved.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)) ?? bookmark) : bookmark
            resolvedScopes.append((path, resolved))
        }
        resolvedScopes.sort { $0.old.count > $1.old.count }
        nextID = max(state.nextID, (records.keys.max() ?? 0) + 1)
        for id in Array(records.keys) {
            guard var r = records[id] else { continue }
            var restored: [SourceFile] = []
            for source in r.sources {
                var url = source.url
                if let bookmark = r.bookmarks[url.path] {
                    var stale = false
                    if let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope],
                                               relativeTo: nil, bookmarkDataIsStale: &stale) {
                        url = resolved
                        if url.startAccessingSecurityScopedResource() { accessURLs.append(url) }
                        if stale, let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                            r.bookmarks[url.path] = refreshed
                        }
                    }
                }
                if let scope = resolvedScopes.first(where: { source.url.path == $0.old || source.url.path.hasPrefix($0.old + "/") }) {
                    let suffix = String(source.url.path.dropFirst(scope.old.count))
                    url = URL(fileURLWithPath: scope.url.path + suffix)
                }
                if url.path != source.url.path {
                    r.hashes[url.path] = r.hashes.removeValue(forKey: source.url.path)
                    r.originalPaths[url.path] = r.originalPaths.removeValue(forKey: source.url.path)
                    r.bookmarks[url.path] = r.bookmarks.removeValue(forKey: source.url.path)
                }
                restored.append(SourceFile(url: url, segment: source.segment, name: source.name))
            }
            r.sources = restored
            r.connected = r.manuallyDisconnected != true && !restored.isEmpty && restored.allSatisfy { fm.fileExists(atPath: $0.url.path) }
            records[id] = r
        }
    }
    // Only at application termination, after outstanding edits are flushed.
    func finishQueuedWrites() {writer.sync {}}
    func persist() {
        guard live, writable else { return }
        do { try saveDisk() } catch { storageError = error.localizedDescription }
    }
    private var snapshot:DiskState {
        DiskState(records:records,collections:collections,nextID:nextID,scopes:scopes)
    }
    nonisolated private static func commit(_ snapshot:DiskState,to url:URL,backup:URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let data=try JSONEncoder().encode(snapshot)
        if let previous=try? Data(contentsOf:url),
           (try? JSONDecoder().decode(DiskState.self,from:previous)) != nil {
            try previous.write(to:backup,options:.atomic)
        }
        try data.write(to:url,options:.atomic)
    }
    private func saveDisk() throws {
        let data=snapshot,url=stateURL,backup=backupURL
        try writer.sync {try Self.commit(data,to:url,backup:backup)}
    }
    func recordDetails(_ id:Int,for sources:[SourceFile],_ change:(inout CatalogRecord)->Void) {
        guard live,writable,var record=records[id],record.sources==sources else{return}
        change(&record)
        records[id]=record
        let data=snapshot,url=stateURL,backup=backupURL
        writer.async { [weak self] in
            do {try Self.commit(data,to:url,backup:backup)}
            catch {
                let reason=error.localizedDescription
                Task { @MainActor [weak self] in self?.storageError="주행 정보 저장 실패 · "+reason }
            }
        }
    }
    var isLive: Bool { live }
    func videoURL(_ id: Int) -> URL? {
        guard records[id]?.connected == true else { return nil }
        if let cached = videoCache[id] { return cached }
        var best: URL?
        var priority = Int.max
        for file in files(id) where CatalogDisk.videos.contains(file.url.pathExtension.lowercased()) {
            let rank: Int
            switch mediaSource(file.name) {
            case "Road": rank = 0
            case "Wide": rank = 1
            case "QCamera": rank = 2
            case nil: rank = 3
            default: continue
            }
            if rank < priority { best = file.url; priority = rank }
            if rank == 0 { break }
        }
        videoCache[id] = .some(best)
        return best
    }
    func files(_ id: Int) -> [SourceFile] { records[id]?.sources ?? [] }
    func setDuration(_ seconds: Double, for id: Int) {
        guard seconds.isFinite, seconds >= 0 else { return }
        update([id]) { $0.seconds = seconds }
    }
    func ingest(_ url: URL, copy: Bool) async throws -> [Int] {
        guard live, writable else { throw CatalogIOError.storage(storageError ?? "읽기 전용") }
        let initialSelection = selected, initialAnchor = anchor, initialScope = scope
        let initialCollection = collection, initialQuery = query
        let storage = self.storage
        let worker = Task.detached(priority: .userInitiated) {
            try await CatalogDisk.probe(url, copy: copy, store: storage)
        }
        let probes = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        if Task.isCancelled {
            if copy || url.pathExtension.lowercased() == "zip" { CatalogDisk.discard(probes, store: storage) }
            throw CancellationError()
        }
        let previous = records, previousNext = nextID, previousScopes = scopes
        var touched = Set<Int>()
        var newScopes: [String: (URL, Data)] = [:]
        var routeIDs: [String: Int] = [:]
        var origins = Set<String>()
        struct Slot: Hashable { let route: String; let segment: Int; let name: String }
        var slots: [Slot: (path: String, digest: String?)] = [:]
        for r in records.values {
            if let route = r.routeKey {
                routeIDs[route] = r.id
                for source in r.sources {
                    slots[Slot(route: route, segment: source.segment, name: source.name)] =
                        (source.url.path, r.hashes[source.url.path])
                }
            }
            origins.formUnion(r.origins)
        }
        // Build each route in a local value and sort once, even for thousands of segments.
        var pending: [Int: CatalogRecord] = [:]
        for probe in probes {
            let slot = Slot(route: probe.route, segment: probe.source.segment, name: probe.source.name)
            if let existing = slots[slot] {
                if let digest = probe.digest, let expected = existing.digest, digest == expected { continue }
                if probe.digest == nil && existing.path == probe.source.url.path { continue }
                records = previous; nextID = previousNext
                if copy || url.pathExtension.lowercased() == "zip" { CatalogDisk.discard(probes, store: storage) }
                throw CatalogIOError.conflict
            }
            if origins.contains(probe.original) { continue }
            let id: Int
            if let existing = routeIDs[probe.route] { id = existing }
            else {
                id = nextID
                nextID += 1
                routeIDs[probe.route] = id
                pending[id] = CatalogRecord(id: id, connected: true, protected: false, indexed: false,
                    audio: false, gps: false, video: false, integrity: .unchecked, sync: .pending,
                    completeness: .unknown, customName: probe.route, routeKey: probe.route,
                    recordedDate: probe.date, dateFromName: probe.dateFromName, seconds: 0, bytes: 0)
            }
            if pending[id] == nil { pending[id] = records[id] }
            guard var r = pending.removeValue(forKey: id) else { continue }
            r.sources.append(probe.source)
            if CatalogDisk.logKind(probe.source.name) != nil {r.positionChecked=nil}
            if let digest = probe.digest { r.hashes[probe.source.url.path] = digest }
            if let scope = probe.scope, let bookmark = probe.bookmark {
                newScopes[scope.path] = (scope, bookmark)
            }
            r.origins.insert(probe.original)
            r.originalPaths[probe.source.url.path] = probe.original
            r.video = r.video || probe.video
            r.audio = r.audio || probe.audio
            r.connected = true
            r.bytes = (r.bytes ?? 0) + probe.bytes
            r.recordedDate = min(r.recordedDate ?? probe.date, probe.date)
            r.integrity = .unchecked
            r.sync = .pending
            r.completeness = .unknown
            pending[id] = r
            slots[slot] = (probe.source.url.path, probe.digest)
            origins.insert(probe.original)
            touched.insert(id)
        }
        for (id, var r) in pending {
            r.sources.sort { $0.segment == $1.segment ? $0.name < $1.name : $0.segment < $1.segment }
            let segments = Set(r.sources.map(\.segment)).sorted()
            let hasGap = zip(segments, segments.dropFirst()).contains { $1 - $0 > 1 }
            r.completeness = hasGap ? .partial : .unknown
            records[id] = r
        }
        guard !touched.isEmpty else {
            if copy || url.pathExtension.lowercased() == "zip" { CatalogDisk.discard(probes, store: storage) }
            throw CatalogIOError.duplicate
        }
        for (path, entry) in newScopes { scopes[path] = entry.1 }
        do { try saveDisk() } catch {
            records = previous
            nextID = previousNext
            scopes = previousScopes
            if copy || url.pathExtension.lowercased() == "zip" { CatalogDisk.discard(probes, store: storage) }
            throw CatalogIOError.storage(error.localizedDescription)
        }
        for (path, entry) in newScopes where previousScopes[path] == nil {
            if entry.0.startAccessingSecurityScopedResource() { accessURLs.append(entry.0) }
        }
        // Preserve navigation made while a source folder was being scanned.
        if selected == initialSelection && anchor == initialAnchor && scope == initialScope &&
            collection == initialCollection && query == initialQuery {
            scope = .all; collection = nil; query = ""
            selected = touched; anchor = touched.sorted().first
        }
        return touched.sorted()
    }
    func relink(_ id: Int, to url: URL) async throws {
        guard let record = records[id], !record.sources.isEmpty else { throw CatalogIOError.unreadable }
        guard record.sources.allSatisfy({ record.hashes[$0.url.path] != nil }) else { throw CatalogIOError.unverifiedRelink }
        let worker = Task.detached(priority: .userInitiated) { () throws -> [SourceFile] in
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            let directory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            var candidates = [URL]()
            if directory {
                guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { throw CatalogIOError.unreadable }
                while let f = en.nextObject() as? URL {
                    let v = try f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if v.isSymbolicLink == true { en.skipDescendants(); continue }
                    if v.isRegularFile == true { candidates.append(f) }
                }
            } else { candidates = [url] }
            var output: [SourceFile] = []
            for source in record.sources {
                try Task.checkCancellation()
                guard let expected = record.hashes[source.url.path] else { throw CatalogIOError.unreadable }
                var found: URL?
                let originalName = record.originalPaths[source.url.path].map { URL(fileURLWithPath: $0).lastPathComponent }
                for candidate in candidates where !directory || candidate.lastPathComponent == source.name || candidate.lastPathComponent == source.url.lastPathComponent || candidate.lastPathComponent == originalName {
                    if try CatalogDisk.digest(candidate) == expected { found = candidate; break }
                }
                guard let found else { throw CatalogIOError.unreadable }
                output.append(SourceFile(url: found, segment: source.segment, name: source.name))
            }
            return output
        }
        let matched = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard var r = records[id], r.sources == record.sources, r.hashes == record.hashes else { throw CatalogIOError.conflict }
        var hashes: [String: String] = [:], originalPaths: [String: String] = [:]
        for (old, new) in zip(r.sources, matched) {
            hashes[new.url.path] = r.hashes[old.url.path]
            originalPaths[new.url.path] = r.originalPaths[old.url.path]
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        let previous = r, previousScopes = scopes
        if let bookmark { scopes[url.path] = bookmark }
        r.sources = matched; r.hashes = hashes; r.bookmarks = [:]; r.originalPaths = originalPaths
        r.connected = true; r.manuallyDisconnected = false; r.integrity = .verified; r.relinkPath = url.path
        records[id] = r
        do { try saveDisk() } catch { records[id] = previous; scopes = previousScopes; throw CatalogIOError.storage(error.localizedDescription) }
        if bookmark != nil, previousScopes[url.path] == nil {
            if url.startAccessingSecurityScopedResource() { accessURLs.append(url) }
        }
    }
    func verify(_ ids: [Int]) async throws {
        let snapshots = ids.compactMap { records[$0] }
        let worker = Task.detached(priority: .userInitiated) {
            snapshots.map { r -> (Int, [SourceFile], Bool, CatalogIntegrity, [String: String]) in
                var connected = !r.sources.isEmpty
                var damaged = false
                var initial = false
                var hashes = r.hashes
                for source in r.sources {
                    if Task.isCancelled { break }
                    guard let hash = try? CatalogDisk.digest(source.url) else { connected = false; continue }
                    if let expected = r.hashes[source.url.path] {
                        if hash != expected { damaged = true }
                    } else {
                        hashes[source.url.path] = hash
                        initial = true
                    }
                }
                let integrity: CatalogIntegrity = damaged ? .damaged : !connected ? .unchecked : initial ? .baseline : .verified
                return (r.id, r.sources, connected, integrity, hashes)
            }
        }
        let results = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        for (id, sources, connected, integrity, hashes) in results {
            // A relink or import may have changed this record during the background read.
            guard var r = records[id], r.sources == sources else { continue }
            r.connected = connected && r.manuallyDisconnected != true
            r.integrity = integrity
            if integrity != .damaged { r.hashes = hashes }
            records[id] = r
        }
        persist()
        if results.contains(where: { !$0.2 || $0.3 == .damaged }) { throw CatalogIOError.unreadable }
    }

    #if DEBUG
    func load(_ count: Int) {
        guard !live else { return }
        let total = max(0, count)
        records = Dictionary(uniqueKeysWithValues: (0..<total).map { n in
            let id = n + 1
            return (id, CatalogRecord(id: id, tags: id % 4 == 0 ? ["주행"] : [],
                collections: id % 3 == 0 ? ["출퇴근"] : [],
                connected: id % 11 != 0, protected: id % 7 == 0,
                indexed: id % 5 != 0, audio: id % 4 != 0, gps: id % 3 != 0, video: id % 13 != 0,
                integrity: id % 17 == 0 ? .damaged : id % 6 == 0 ? .unchecked : .verified,
                sync: id % 19 == 0 ? .conflict : id % 8 == 0 ? .pending : .synced,
                completeness: id % 23 == 0 ? .partial : id % 10 == 0 ? .unknown : .complete))
        })
        selected = total > 0 ? [1] : []
        anchor = total > 0 ? 1 : nil
        scope = .all
        collection = nil
        query = ""
    }
    #endif
    private static let startDate = Date(timeIntervalSince1970: 1796076000)
    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = "yyyy.MM.dd HH:mm"
        return f
    }()
    private static let fileFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = TimeZone(secondsFromGMT: 32400)
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f
    }()
    private func date(_ id: Int) -> Date {
        Self.startDate.addingTimeInterval(Double(id - 1) * 7200 + Double((id * 7) % 60) * 60)
    }
    func dayKey(_ id: Int) -> Int {
        let d = records[id]?.displayDate ?? (live ? Date(timeIntervalSince1970: 0) : date(id))
        return Int(floor((d.timeIntervalSince1970 + Double(TimeZone.autoupdatingCurrent.secondsFromGMT(for: d))) / 86400))
    }
    func name(_ id: Int) -> String {
        if let custom = records[id]?.customName { return custom }
        if live { return records[id]?.routeKey ?? "주행 \(id)" }
        let routes = ["도심 주행", "고속도로 주행", "해안 도로 주행", "순환도로 주행", "교외 주행"]
        return String(format: "%@ %04d", routes[abs(id) % routes.count], id)
    }
    func filename(_ id: Int) -> String {
        if live { return files(id).first?.name ?? "" }
        return "CAM_" + Self.fileFormatter.string(from: date(id)) + String(format: "_%04d.mp4", id)
    }
    func duration(_ id: Int) -> Double {
        if live { return records[id]?.seconds ?? 0 }
        if let seconds = records[id]?.seconds { return seconds }
        if id == 1 { return 480 }
        if id == 2 { return 4200 }
        return id % 9 == 0 ? Double(3650 + (id * 31) % 2000) : Double(42 + (id * 17) % 179)
    }
    func size(_ id: Int) -> Double {
        if live { return Double(records[id]?.bytes ?? 0) / 1_048_576 }
        return duration(id) * (2.1 + Double(id % 5) * 0.17)
    }
    private static let byteFormatter = ByteCountFormatter()
    func sizeText(_ id: Int) -> String {
        if live {
            guard let bytes = records[id]?.bytes, bytes >= 0 else { return "미확인" }
            return Self.byteFormatter.string(fromByteCount: bytes)
        }
        return Self.byteFormatter.string(fromByteCount: Int64(size(id) * 1_048_576))
    }
    func durationText(_ id: Int) -> String {
        if live && duration(id)<=0 {return "미확인"}
        let s = Int(duration(id) + 0.000001)
        let prefix = records[id]?.estimatedSeconds == true ? "≈ " : ""
        if s >= 3600 { return prefix + String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return prefix + String(format: "%d:%02d", s / 60, s % 60)
    }
    func dateText(_ id: Int) -> String {
        let moment = records[id]?.displayDate ?? (live ? nil : date(id))
        guard let moment, moment.timeIntervalSince1970 > 0 else { return "미확인" }
        return Self.displayFormatter.string(from: moment)
    }
    func dateSource(_ id: Int) -> String {
        guard live, let record = records[id] else { return "기록 일시" }
        if record.deviceDate != nil { return "기기 기록 일시" }
        switch record.dateFromName {
        case .some(true): return "주행명 일시"
        case .some(false): return "파일 수정 일시"
        case nil: return "기록 / 파일 일시"
        }
    }
    func statusText(_ id: Int) -> String {
        guard let r = records[id] else { return "" }
        if !r.connected { return "연결 끊김" }
        if r.integrity == .damaged {return "무결성 오류"}
        if r.completeness == .partial { return "일부 누락" }
        if r.integrity == .unchecked { return "검증 대기" }
        if r.integrity == .baseline { return "기준 저장됨" }
        return "열기 가능"
    }
    func count(_ scope: CatalogScope) -> Int {
        records.values.filter { matches($0, scope) }.count
    }
    func matches(_ r: CatalogRecord, _ scope: CatalogScope) -> Bool {
        switch scope {
        case .all: return true
        case .offline: return !r.connected
        case .protected: return r.protected
        case .selected: return selected.contains(r.id)
        }
    }
    var visible: [Int] {
        let allRecords = records
        let key = VisibilityKey(revision: revision, query: query, scope: scope, collection: collection,
            sort: sort, ascending: ascending, grouped: grouped, selected: scope == .selected ? selected : [])
        if let (cachedKey, ids) = visibleCache, key == cachedKey { return ids }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = allRecords.values.filter { r in
            matches(r, scope) && (collection == nil || r.collections.contains(collection!)) &&
            (q.isEmpty || name(r.id).localizedCaseInsensitiveContains(q) || r.sources.contains { $0.name.localizedCaseInsensitiveContains(q) } || (!live && filename(r.id).localizedCaseInsensitiveContains(q)) || r.logDetails?.contains(where: { !$0.key.hasSuffix("TimeNS") && $0.value.localizedCaseInsensitiveContains(q) }) == true ||
             r.note.localizedCaseInsensitiveContains(q) || (q.first?.isNumber == true && dateText(r.id).contains(q)) || r.tags.contains { $0.localizedCaseInsensitiveContains(q) })
        }.map(\.id).sorted { a, b in
            if grouped && dayKey(a) != dayKey(b) {
                return ascending ? dayKey(a) < dayKey(b) : dayKey(a) > dayKey(b)
            }
            let result: ComparisonResult
            switch sort {
            case .name: result = name(a).localizedStandardCompare(name(b))
            case .date:
                let da = records[a]?.displayDate ?? (live ? .distantPast : date(a))
                let db = records[b]?.displayDate ?? (live ? .distantPast : date(b))
                result = da == db ? .orderedSame : (da < db ? .orderedAscending : .orderedDescending)
            case .duration: result = duration(a) == duration(b) ? .orderedSame : (duration(a) < duration(b) ? .orderedAscending : .orderedDescending)
            case .size: result = size(a) == size(b) ? .orderedSame : (size(a) < size(b) ? .orderedAscending : .orderedDescending)
            case .status: result = statusText(a).compare(statusText(b))
            }
            if result == .orderedSame { return a < b }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
        visibleCache = (key, ids)
        return ids
    }
    var selection: [Int] { selected.filter { records[$0] != nil }.sorted() }
    func select(_ id: Int, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let anchor, let a = visible.firstIndex(of: anchor), let b = visible.firstIndex(of: id) {
            let range = Set(visible[min(a,b)...max(a,b)])
            selected = modifiers.contains(.command) ? selected.union(range) : range
        } else if modifiers.contains(.command) {
            if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
            anchor = id
        } else {
            selected = [id]
            anchor = id
        }
    }
    func move(_ delta: Int, extending: Bool = false) {
        let ids = visible
        guard !ids.isEmpty else { return }
        let index = ids.firstIndex(of: anchor ?? -1) ?? (delta > 0 ? -1 : ids.count)
        let next = ids[min(max(0, index + delta), ids.count - 1)]
        select(next, modifiers: extending ? [.shift] : [])
    }
    func sortBy(_ col: CatalogColumn) {
        if sort == col { ascending.toggle() } else { sort = col; ascending = true }
    }
    func update(_ ids: [Int], _ change: (inout CatalogRecord) -> Void) {
        for id in ids {
            guard var r = records[id] else { continue }
            change(&r)
            records[id] = r
        }
        persist()
    }
    func remove(_ ids: [Int]) {
        for id in ids where records[id]?.protected == false {
            records.removeValue(forKey: id)
            selected.remove(id)
        }
        if let anchor, records[anchor] == nil { self.anchor = selected.sorted().first }
        persist()
    }
    func width(_ col: CatalogColumn) -> CGFloat { widths[col] ?? col.defaultWidth }
    func moveColumn(_ col: CatalogColumn, by delta: Int) {
        guard let i = columns.firstIndex(of: col) else { return }
        let j = i + delta
        guard columns.indices.contains(j) else { return }
        columns.swapAt(i, j)
    }
}

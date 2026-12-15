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
    case name = "주행 이름", date = "촬영 일시", duration = "길이", size = "크기", status = "상태"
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

enum CatalogIntegrity: String, CaseIterable {
    case verified = "검증 완료", unchecked = "검증 대기", damaged = "손상 감지"
}
enum CatalogSync: String, CaseIterable {
    case synced = "동기화 완료", pending = "동기화 대기", conflict = "충돌"
}
enum CatalogCompleteness: String, CaseIterable {
    case complete = "완전함", partial = "일부 누락", unknown = "확인 전"
}

struct CatalogRecord: Identifiable {
    let id: Int
    var tags: Set<String> = []
    var collections: Set<String> = []
    var connected: Bool
    var protected: Bool
    var indexed: Bool
    var audio: Bool
    var gps: Bool
    var video: Bool = true
    var integrity: CatalogIntegrity = .verified
    var sync: CatalogSync = .synced
    var completeness: CatalogCompleteness = .complete
    var relinkPath: String? = nil
    var note: String = ""
    var customName: String? = nil
}

@MainActor @Observable final class CatalogModel {
    var query = ""
    var selected: Set<Int> = []
    var records: [Int: CatalogRecord] = [:]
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
    init() { load(100) }

    func load(_ count: Int) {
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
    private static let startDate = Date(timeIntervalSince1970: 1796076000)
    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.timeZone = TimeZone(secondsFromGMT: 32400)
        f.dateFormat = "MM.dd  HH:mm"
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
        Int(floor((date(id).timeIntervalSince1970 + 32400) / 86400))
    }
    func name(_ id: Int) -> String {
        if let custom = records[id]?.customName { return custom }
        let routes = ["도심 주행", "고속도로 주행", "해안 도로 주행", "순환도로 주행", "교외 주행"]
        return String(format: "%@ %04d", routes[abs(id) % routes.count], id)
    }
    func filename(_ id: Int) -> String {
        "CAM_" + Self.fileFormatter.string(from: date(id)) + String(format: "_%04d.mp4", id)
    }
    func duration(_ id: Int) -> Double {
        if id == 1 { return 480 }
        if id == 2 { return 4200 }
        return id % 9 == 0 ? Double(3650 + (id * 31) % 2000) : Double(42 + (id * 17) % 179)
    }
    func size(_ id: Int) -> Double { duration(id) * (2.1 + Double(id % 5) * 0.17) }
    func durationText(_ id: Int) -> String {
        let s = Int(duration(id))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
    func dateText(_ id: Int) -> String { Self.displayFormatter.string(from: date(id)) }
    func appendFixture() {
        let id = (records.keys.max() ?? 0) + 1
        records[id] = CatalogRecord(id: id, connected: true, protected: false, indexed: false, audio: true, gps: true)
        scope = .all
        collection = nil
        query = ""
        select(id)
    }
    func statusText(_ id: Int) -> String {
        guard let r = records[id] else { return "" }
        if !r.connected { return "연결 끊김" }
        return r.indexed ? "준비됨" : "색인 대기"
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
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.values.filter { r in
            matches(r, scope) && (collection == nil || r.collections.contains(collection!)) &&
            (q.isEmpty || name(r.id).localizedCaseInsensitiveContains(q) || filename(r.id).localizedCaseInsensitiveContains(q) || r.tags.contains { $0.localizedCaseInsensitiveContains(q) })
        }.map(\.id).sorted { a, b in
            if grouped && dayKey(a) != dayKey(b) {
                return ascending ? dayKey(a) < dayKey(b) : dayKey(a) > dayKey(b)
            }
            let result: ComparisonResult
            switch sort {
            case .name: result = name(a).localizedStandardCompare(name(b))
            case .date: result = a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
            case .duration: result = duration(a) == duration(b) ? .orderedSame : (duration(a) < duration(b) ? .orderedAscending : .orderedDescending)
            case .size: result = size(a) == size(b) ? .orderedSame : (size(a) < size(b) ? .orderedAscending : .orderedDescending)
            case .status: result = statusText(a).compare(statusText(b))
            }
            if result == .orderedSame { return a < b }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        }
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
    }
    func remove(_ ids: [Int]) {
        for id in ids where records[id]?.protected == false {
            records.removeValue(forKey: id)
            selected.remove(id)
        }
        if let anchor, records[anchor] == nil { self.anchor = selected.sorted().first }
    }
    func width(_ col: CatalogColumn) -> CGFloat { widths[col] ?? col.defaultWidth }
    func moveColumn(_ col: CatalogColumn, by delta: Int) {
        guard let i = columns.firstIndex(of: col) else { return }
        let j = i + delta
        guard columns.indices.contains(j) else { return }
        columns.swapAt(i, j)
    }
}

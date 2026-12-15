import SwiftUI
import SQLite3

struct BenchStatusHUD: View {
    let clock: RouteClock
    let drive: DriveData
    @State private var values: [String: String] = [:]
    private var fields: [(String, String)] {
        let available = Set(drive.paths)
        var result: [(String, String)] = []
        if let p = ["selfdriveState.enabled", "controlsState.enabled"].first(where: available.contains) {
            result.append(("제어 활성", p))
        }
        if let p = ["selfdriveState.active", "controlsState.active"].first(where: available.contains) {
            result.append(("제어 동작", p))
        }
        for (title, path) in [("차량 속도", "carState.vEgo"), ("조향각", "carState.steeringAngleDeg"), ("가속도", "carState.aEgo")] where available.contains(path) {
            result.append((title, path))
        }
        for (label,path) in [("횡제어","carControl.latActive"),("종제어","carControl.longActive"),
                             ("좌측 방향지시등","carState.leftBlinker"),("우측 방향지시등","carState.rightBlinker"),
                             ("제동","carState.brakePressed"),("가속 페달","carState.gasPressed")] where available.contains(path) {
            result.append((label,path))
        }
        return result
    }
    private func value(_ title: String, _ path: String) -> String {
        guard let value = values[path] else { return "—" }
        return value
    }
    private func formatted(_ title: String, _ path: String, at time: Double) -> String {
        guard let value = drive.value(path, at: time) else { return "—" }
        if ["제어 활성","제어 동작","횡제어","종제어","좌측 방향지시등","우측 방향지시등","제동","가속 페달"].contains(title) { return value == 0 ? "꺼짐" : "켜짐" }
        return String(format: "%.1f %@", value, drive.unit(path))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("openpilot 상태").font(.system(size: 11, weight: .semibold))
            if fields.isEmpty {
                Text("상태 신호 없음").font(.caption2)
            } else {
                ForEach(fields, id: \.1) { title, path in
                    HStack(spacing: 8) {
                        Text(title).foregroundStyle(.white.opacity(0.72))
                        Spacer(minLength: 0)
                        Text(value(title, path)).monospacedDigit()
                    }.font(.system(size: 10))
                }
            }
        }
        .accessibilityElement(children:.combine)
        .foregroundStyle(.white)
        .padding(8)
        .frame(width: 168)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 8))
        .task(id: ObjectIdentifier(drive)) {
            let paths=fields
            while !Task.isCancelled {
                let time = clock.time
                values = Dictionary(uniqueKeysWithValues: paths.map { title, path in
                    (path, formatted(title, path, at: time))
                })
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }
}

private struct BenchCANFrame: Identifiable, Sendable {
    let id: Int64
    let time: Double?
    let direction: String
    let bus: Int64
    let address: Int64
    let data: String
}

private struct BenchCANPage: Sendable {
    var frames: [BenchCANFrame] = []
    var more = false
    var error: String?
}

private enum BenchCANReader {
    static func page(index: URL, query: String, after: Int64) -> BenchCANPage {
        var db: OpaquePointer?
        guard sqlite3_open_v2(index.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return BenchCANPage(error: "CAN 데이터를 열 수 없습니다.")
        }
        defer { sqlite3_close(db) }
        sqlite3_progress_handler(db, 10_000, { _ in Task<Never, Never>.isCancelled ? 1 : 0 }, nil)
        let sql = """
        SELECT rowid,t,direction,bus,address,hex(data) FROM can_frames
        WHERE rowid > ? AND (? = '' OR lower(direction) LIKE ? OR
        printf('%llX',address) LIKE ? OR hex(data) LIKE ? OR
        CAST(bus AS TEXT) LIKE ? OR printf('%.3f',t) LIKE ?)
        ORDER BY rowid LIMIT 101
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            return BenchCANPage(error: "현재 구간에 CAN 프레임이 없습니다.")
        }
        defer { sqlite3_finalize(statement) }
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let hexQuery = normalized.hasPrefix("0X") ? String(normalized.dropFirst(2)) : normalized
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int64(statement, 1, after)
        let terms = [normalized, "%" + normalized + "%", "%" + hexQuery + "%", "%" + hexQuery + "%", "%" + normalized + "%", "%" + normalized + "%"]
        for (i, term) in terms.enumerated() {
            sqlite3_bind_text(statement, Int32(i + 2), term, -1, transient)
        }
        func string(_ i: Int32) -> String {
            sqlite3_column_text(statement, i).map { String(cString: $0) } ?? ""
        }
        var result: [BenchCANFrame] = []
        while !Task.isCancelled {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { return BenchCANPage(error: "CAN 프레임을 읽을 수 없습니다.") }
            let time = sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 1)
            result.append(BenchCANFrame(id: sqlite3_column_int64(statement, 0), time: time,
                                        direction: string(2), bus: sqlite3_column_int64(statement, 3),
                                        address: sqlite3_column_int64(statement, 4), data: string(5)))
        }
        let more = result.count > 100
        return BenchCANPage(frames: Array(result.prefix(100)), more: more)
    }
}

private struct BenchCANRequest: Hashable {
    let index: URL?
    let query: String
    let after: Int64
}

struct BenchCANPanel: View {
    let clock: RouteClock
    @State private var query = ""
    @State private var cursors: [Int64] = [0]
    @State private var page = BenchCANPage()
    @State private var loading = false
    private var request: BenchCANRequest {
        BenchCANRequest(index: clock.drive?.index, query: query, after: cursors.last ?? 0)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Label("현재 세그먼트", systemImage: "square.stack.3d.up")
                    .font(.caption).foregroundStyle(.secondary)
                    .help(clock.drive?.index?.lastPathComponent ?? "현재 구간의 CAN 데이터")
                Spacer(minLength: 0)
                if loading || clock.drive?.pendingSignals == true {
                    ProgressView().controlSize(.mini)
                }
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("주소, 버스, 데이터 검색", text: $query).textFieldStyle(.roundedBorder)
            }
            if clock.drive?.index == nil {
                if clock.drive?.pendingSignals == true {
                    Text("현재 구간의 CAN 데이터 준비 중").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                } else {
                    ContentUnavailableView("CAN 데이터 없음", systemImage: "list.bullet.rectangle")
                }
            } else if let error = page.error {
                Text(error).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                HStack {
                    Text("시간").frame(width: 56, alignment: .leading)
                    Text("방향").frame(width: 42, alignment: .leading)
                    Text("버스").frame(width: 28, alignment: .leading)
                    Text("주소").frame(width: 65, alignment: .leading)
                    Text("데이터")
                }.font(.caption2).foregroundStyle(.secondary)
                if page.frames.isEmpty && !loading {
                    Text("검색 조건에 맞는 프레임이 없습니다.").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(page.frames) { frame in
                            Button {
                                if let time = frame.time { clock.seek(time) }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(frame.time.map { String(format: "%.2f", $0) } ?? "—").frame(width: 56, alignment: .leading)
                                    Text(frame.direction).frame(width: 42, alignment: .leading)
                                    Text("\(frame.bus)").frame(width: 28, alignment: .leading)
                                    Text(String(format: "%llX", frame.address)).frame(width: 65, alignment: .leading)
                                    Text(frame.data).lineLimit(1)
                                }
                                .font(.system(size: 10, design: .monospaced))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(frame.time == nil)
                        }
                    }
                }
                HStack {
                    Button("이전") { if cursors.count > 1 { cursors.removeLast() } }.disabled(cursors.count <= 1 || loading)
                    Spacer()
                    Text("\(cursors.count) 페이지").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("다음") { if let last = page.frames.last { cursors.append(last.id) } }.disabled(!page.more || loading)
                }.controlSize(.small)
            }
        }
        .padding(8)
        .onChange(of: query) { _, _ in cursors = [0] }
        .onChange(of: clock.drive?.index) { _, _ in
            cursors = [0]
            page = BenchCANPage()
        }
        .task(id: request) {
            let current = request
            guard let index = current.index else { page = BenchCANPage(); loading = false; return }
            loading = true
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let work = Task.detached(priority: .userInitiated) {
                BenchCANReader.page(index: index, query: current.query, after: current.after)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == current else { return }
            page = result
            loading = false
        }
    }
}

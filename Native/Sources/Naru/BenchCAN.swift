import SwiftUI

struct BenchStatusHUD: View {
    let clock: RouteClock
    let drive: DriveData
    @State private var values: [String: String] = [:]
    @State private var fields: [(String, String)] = []
    private func statusFields() -> [(String, String)] {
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
            let paths = statusFields()
            fields = paths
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
    let id: Int
    let packet: CANPacket
    var hex: String { packet.data.map { String(format: "%02X", $0) }.joined() }
    var direction: String { packet.sent ? "송신" : "수신" }
}

private struct BenchCANPage: Sendable {
    var frames: [BenchCANFrame] = []
    var next: Int?
}

private enum BenchCANReader {
    static func page(packets: [CANPacket], query: String, after: Int) -> BenchCANPage {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let hexQuery = normalized.hasPrefix("0X") ? String(normalized.dropFirst(2)) : normalized
        var frames: [BenchCANFrame] = []
        guard after >= 0, after < packets.count else { return BenchCANPage() }
        for i in after..<packets.count {
            if i % 256 == 0 && Task.isCancelled { return BenchCANPage() }
            let packet = packets[i]
            let frame = BenchCANFrame(id: i, packet: packet)
            if !normalized.isEmpty {
                let address = String(packet.address, radix: 16, uppercase: true)
                let direction = frame.direction
                let time = String(format: "%.3f", packet.t)
                guard address.contains(hexQuery) || frame.hex.contains(hexQuery)
                        || String(packet.bus).contains(normalized) || direction.contains(normalized)
                        || (packet.sent ? "SENDCAN" : "CAN").contains(normalized)
                        || time.contains(normalized) else { continue }
            }
            if frames.count == 100 { return BenchCANPage(frames: frames, next: i) }
            frames.append(frame)
        }
        return BenchCANPage(frames: frames)
    }
}

private struct BenchCANRequest: Hashable {
    let drive: ObjectIdentifier?
    let query: String
    let after: Int
}

struct BenchCANPanel: View {
    let clock: RouteClock
    @State private var query = ""
    @State private var cursors: [Int] = [0]
    @State private var page = BenchCANPage()
    @State private var loading = false
    private var request: BenchCANRequest {
        BenchCANRequest(drive: clock.drive.map(ObjectIdentifier.init), query: query, after: cursors.last ?? 0)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Label("현재 세그먼트", systemImage: "square.stack.3d.up")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if loading || clock.drive?.pendingSignals == true {
                    ProgressView().controlSize(.mini)
                }
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("주소, 버스, 데이터 검색", text: $query).textFieldStyle(.roundedBorder)
            }
            if clock.drive?.canPackets.isEmpty != false {
                if clock.drive?.pendingSignals == true {
                    Text("현재 구간의 CAN 데이터 준비 중").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                } else {
                    ContentUnavailableView("CAN 데이터 없음", systemImage: "list.bullet.rectangle")
                }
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
                                clock.seek(frame.packet.t)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(String(format: "%.2f", frame.packet.t)).frame(width: 56, alignment: .leading)
                                    Text(frame.direction).frame(width: 42, alignment: .leading)
                                    Text("\(frame.packet.bus)").frame(width: 28, alignment: .leading)
                                    Text(String(frame.packet.address, radix: 16, uppercase: true)).frame(width: 65, alignment: .leading)
                                    Text(frame.hex).lineLimit(1)
                                }
                                .font(.system(size: 10, design: .monospaced))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                HStack {
                    Button("이전") { if cursors.count > 1 { cursors.removeLast() } }.disabled(cursors.count <= 1 || loading)
                    Spacer()
                    Text("\(cursors.count) 페이지").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("다음") { if let next = page.next { cursors.append(next) } }.disabled(page.next == nil || loading)
                }.controlSize(.small)
            }
        }
        .padding(8)
        .onChange(of: query) { _, _ in cursors = [0] }
        .onChange(of: clock.drive.map(ObjectIdentifier.init)) { _, _ in
            cursors = [0]
            page = BenchCANPage()
        }
        .task(id: request) {
            let current = request
            guard let packets = clock.drive?.canPackets else { page = BenchCANPage(); loading = false; return }
            loading = true
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            let work = Task.detached(priority: .userInitiated) {
                BenchCANReader.page(packets: packets, query: current.query, after: current.after)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, request == current else { return }
            page = result
            loading = false
        }
    }
}

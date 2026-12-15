import SwiftUI
import AppKit

/// Read-only device browsing. Only a fully verified local copy is handed to the library.
@MainActor struct DeviceSheet: View {
    let importFolder: (URL) -> Void
    init(importFolder: @escaping (URL) -> Void) { self.importFolder = importFolder }
    @Environment(\.dismiss) private var dismiss
    @State private var endpoints: [DeviceEndpoint] = []
    @State private var endpointID: String?
    @State private var routes: [DeviceRoute] = []
    @State private var routeID: String?
    @State private var root = DeviceTransport.defaultRoot
    @State private var address = ""
    @State private var operation: DeviceCancellation?
    @State private var phase: String?
    @State private var problem: String?
    @State private var received: Int64 = 0
    @State private var total: Int64 = 0
    @State private var filename = ""

    private var endpoint: DeviceEndpoint? { endpoints.first { $0.id == endpointID } }
    private var route: DeviceRoute? { routes.first { $0.id == routeID } }
    private var busy: Bool { operation != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("기기에서 가져오기").font(.title2.weight(.semibold))
            Text("ADB 또는 SSH로 주행 폴더를 읽고 SHA-256을 검증한 뒤 라이브러리에 등록합니다.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Picker("연결", selection: $endpointID) {
                    Text("기기 선택").tag(nil as String?)
                    ForEach(endpoints) { device in
                        Text(device.kind.rawValue.uppercased() + " · " + device.address + (device.available ? "" : " · " + device.detail))
                            .tag(Optional(device.id))
                            .disabled(!device.available)
                    }
                }.disabled(busy)
                Button("새로 고침") { discover() }.disabled(busy)
            }
            HStack {
                TextField("SSH 호스트 또는 프로필", text: $address)
                    .textFieldStyle(.roundedBorder).disabled(busy)
                Button("추가") { addSSH() }
                    .disabled(busy || !DeviceTransport.safeAddress(address.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            HStack {
                TextField("기기 경로", text: $root).textFieldStyle(.roundedBorder)
                Button("주행 검색") { browse() }
                    .disabled(busy || endpoint?.available != true || !DeviceTransport.safeRoot(root))
            }
            .disabled(busy)
            Group {
                if routes.isEmpty {
                    ContentUnavailableView("주행 목록 없음", systemImage: "externaldrive",
                        description: Text("연결과 경로를 선택한 뒤 주행 검색을 누르세요."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(selection: $routeID) {
                        ForEach(routes) { item in
                            HStack {
                                Image(systemName: "film")
                                Text(item.name).textSelection(.enabled)
                                Spacer()
                                Text("\(item.segments.count)개 구간").foregroundStyle(.secondary)
                            }.tag(item.id)
                        }
                    }.frame(minHeight: 170)
                }
            }
            if let phase {
                VStack(alignment: .leading, spacing: 5) {
                    Text(phase + (filename.isEmpty ? "" : " · " + filename)).font(.callout)
                    if total > 0 {
                        ProgressView(value: Double(received), total: Double(total))
                        Text(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
                             + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else { ProgressView().controlSize(.small) }
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            Divider()
            HStack {
                Spacer()
                Button(busy ? "작업 취소" : "닫기") {
                    if let operation { operation.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button("선택 주행 가져오기") { transfer() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || endpoint?.available != true || route == nil)
            }
        }
        .padding(24).frame(width: 590, height: 500)
        .interactiveDismissDisabled(busy)
        .disabled(false)
        .onAppear { discover() }
        .onChange(of: endpointID) { _, _ in routes = []; routeID = nil }
        .onChange(of: root) { _, _ in routes = []; routeID = nil }
        .onDisappear { operation?.cancel() }
    }

    private func addSSH() {
        let host = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DeviceTransport.safeAddress(host) else { return }
        let item = DeviceEndpoint(kind: .ssh, address: host, detail: "SSH · 연결 시 확인")
        if !endpoints.contains(where: { $0.id == item.id }) { endpoints.append(item) }
        endpointID = item.id
        address = ""
    }
    private func begin(_ text: String) -> DeviceCancellation {
        let token = DeviceCancellation()
        operation = token; phase = text; problem = nil
        received = 0; total = 0; filename = ""
        return token
    }
    private func end(_ error: Error? = nil) {
        operation = nil; phase = nil
        if let error { problem = error.localizedDescription }
    }
    private func discover() {
        guard !busy else { return }
        let token = begin("연결 목록 확인 중")
        Task {
            do {
                let found = try await Task.detached { try DeviceTransport.devices(cancel: token) }.value
                endpoints = found
                if !found.contains(where: { $0.id == endpointID && $0.available }) { endpointID = found.first(where: { $0.available })?.id }
                routes = []; routeID = nil
                end()
                if found.isEmpty { problem = "사용 가능한 ADB 기기나 SSH 프로필이 없습니다. SSH 호스트를 직접 추가할 수 있습니다." }
            } catch {
                endpoints = DeviceTransport.sshProfiles().map { DeviceEndpoint(kind: .ssh, address: $0, detail: "SSH 프로필") }
                endpointID = endpoints.first?.id
                end(error)
            }
        }
    }
    private func browse() {
        guard let endpoint else { return }
        let path = root
        let token = begin("주행 목록 확인 중")
        routes = []; routeID = nil
        Task {
            do {
                let found = try await Task.detached {
                    try DeviceTransport.routes(endpoint, root: path, cancel: token)
                }.value
                routes = found; routeID = found.first?.id
                end()
                if found.isEmpty { problem = "지원하는 주행 구간 폴더를 찾지 못했습니다." }
            } catch { end(error) }
        }
    }
    private func transfer() {
        guard let endpoint, let route else { return }
        let path = root
        let token = begin("파일 목록과 체크섬 확인 중")
        Task {
            do {
                guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                    throw DeviceFailure.invalid("Application Support 경로를 찾을 수 없습니다.")
                }
                let base = support.appendingPathComponent("naru studio/Device Imports", isDirectory: true)
                let folder = try await Task.detached {
                    try DeviceTransport.download(endpoint, root: path, route: route, base: base, cancel: token) { done, maximum, name in
                        Task { @MainActor in
                            guard operation === token else { return }
                            phase = "복사 및 검증 중"; received = done; total = maximum; filename = name
                        }
                    }
                }.value
                end()
                importFolder(folder)
                dismiss()
            } catch { end(error) }
        }
    }
}

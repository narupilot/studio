import Foundation
import CryptoKit

enum DeviceFailure: LocalizedError {
    case invalid(String), command(String), cancelled, verification(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let s), .command(let s), .verification(let s): return s
        case .cancelled: return "작업을 취소했습니다. 받은 부분은 다음 연결에서 재사용합니다."
        }
    }
}

struct DeviceEndpoint: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable { case adb, ssh }
    let kind: Kind
    let address: String
    let detail: String
    var available = true
    var id: String { kind.rawValue + ":" + address }
}

struct DeviceRoute: Identifiable, Hashable, Sendable {
    let name: String
    let segments: [String]
    var id: String { name }
}

/// Cancellation also interrupts a blocked subprocess read.
final class DeviceCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if stopped { throw DeviceFailure.cancelled }
    }
    func register(_ p: Process) throws {
        lock.lock(); defer { lock.unlock() }
        if stopped { if p.isRunning { p.terminate() }; throw DeviceFailure.cancelled }
        process = p
    }
    func clear() { lock.lock(); process = nil; lock.unlock() }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let process, process.isRunning { process.terminate() }
    }
}

enum DeviceTransport {
    static let defaultRoot = "/data/media/0/realdata"
    static func safeName(_ s: String) -> Bool {
        !s.isEmpty && s != "." && s != ".." && s.count <= 255 &&
        s.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
    }
    static func safeRoot(_ s: String) -> Bool {
        s.hasPrefix("/") && s.count > 1 && !s.hasSuffix("/") && !s.contains("//") &&
        s.split(separator: "/").allSatisfy { safeName(String($0)) }
    }
    static func safeAddress(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 255 && s.first != "-" &&
        s.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95, 64, 58].contains($0) }
    }
    static func adbURL() -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/Library/Android/sdk/platform-tools"]
        return dirs.map { URL(fileURLWithPath: $0).appendingPathComponent("adb") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    /// Literal Host entries in the user's SSH configuration. OpenSSH resolves the profile.
    static func sshProfiles(config: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")) -> [String] {
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return [] }
        var result = Set<String>()
        for line in text.components(separatedBy: .newlines) {
            let parts = line.split(separator: "#", maxSplits: 1).first?.split(whereSeparator: { $0.isWhitespace }).map(String.init) ?? []
            guard parts.first?.lowercased() == "host" else { continue }
            for name in parts.dropFirst() where safeAddress(name) { result.insert(name) }
        }
        return result.sorted()
    }

    /// Reads stdout in chunks. Stderr goes to a temporary file to avoid pipe deadlocks.
    static func run(_ executable: URL, _ args: [String], cancel: DeviceCancellation,
                    consume: (Data) throws -> Void) throws {
        try cancel.check()
        let errURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: errURL.path, contents: nil) else {
            throw DeviceFailure.command("명령 오류 로그를 만들 수 없습니다.")
        }
        defer { try? FileManager.default.removeItem(at: errURL) }
        let err = try FileHandle(forWritingTo: errURL)
        defer { try? err.close() }
        let p = Process(), pipe = Pipe()
        p.executableURL = executable; p.arguments = args
        p.standardOutput = pipe; p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { throw DeviceFailure.command(error.localizedDescription) }
        defer {
            if p.isRunning { p.terminate() }
            p.waitUntilExit()
            cancel.clear()
        }
        try cancel.register(p)
        do {
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try cancel.check()
                try consume(chunk)
            }
            p.waitUntilExit()
            try cancel.check()
            guard p.terminationStatus == 0 else {
                let message = (try? String(contentsOf: errURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw DeviceFailure.command(message.isEmpty ? "명령이 종료 코드 \(p.terminationStatus)로 실패했습니다." : message)
            }
        } catch {
            if p.isRunning { p.terminate() }
            throw error
        }
    }
    static func output(_ executable: URL, _ args: [String], cancel: DeviceCancellation) throws -> String {
        var data = Data()
        try run(executable, args, cancel: cancel) { chunk in
            guard data.count + chunk.count <= 8 * 1024 * 1024 else { throw DeviceFailure.command("명령 출력이 너무 큽니다.") }
            data.append(chunk)
        }
        guard let text = String(data: data, encoding: .utf8) else { throw DeviceFailure.command("명령 출력을 해석할 수 없습니다.") }
        return text
    }
    static func devices(cancel: DeviceCancellation) throws -> [DeviceEndpoint] {
        var endpoints = sshProfiles().map { DeviceEndpoint(kind: .ssh, address: $0, detail: "SSH 프로필 · 연결 시 확인") }
        if let adb = adbURL() {
            let output = try self.output(adb, ["devices", "-l"], cancel: cancel)
            for line in output.components(separatedBy: .newlines) {
                let fields = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                guard fields.count >= 2, safeAddress(fields[0]), fields[0] != "List" else { continue }
                let state = fields[1]
                endpoints.insert(DeviceEndpoint(kind: .adb, address: fields[0], detail: ([state] + Array(fields.dropFirst(2))).joined(separator: " "), available: state == "device"), at: 0)
            }
        }
        return endpoints
    }
    static func command(_ endpoint: DeviceEndpoint, script: String) throws -> (URL, [String]) {
        guard safeAddress(endpoint.address) else { throw DeviceFailure.invalid("잘못된 기기 주소입니다.") }
        switch endpoint.kind {
        case .adb:
            guard let adb = adbURL() else { throw DeviceFailure.invalid("adb를 찾을 수 없습니다.") }
            return (adb, ["-s", endpoint.address, "exec-out", script])
        case .ssh:
            return (URL(fileURLWithPath: "/usr/bin/ssh"), ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ConnectTimeout=8", "-o", "ClearAllForwardings=yes", "--", endpoint.address, script])
        }
    }
    static func remote(_ endpoint: DeviceEndpoint, _ script: String, cancel: DeviceCancellation) throws -> String {
        let (exe, args) = try command(endpoint, script: script)
        return try output(exe, args, cancel: cancel)
    }
    static func routes(_ endpoint: DeviceEndpoint, root: String, cancel: DeviceCancellation) throws -> [DeviceRoute] {
        guard safeRoot(root) else { throw DeviceFailure.invalid("기기 경로는 안전한 절대 경로여야 합니다.") }
        let script = "test -d '\(root)' && test -r '\(root)' || exit 1; for p in '\(root)'/*; do if [ -d \"$p\" ] && [ ! -L \"$p\" ]; then printf '%s\\n' \"$p\"; fi; done"
        let listing = try remote(endpoint, script, cancel: cancel)
        return parseRoutes(listing, root: root)
    }
    static func parseRoutes(_ listing: String, root: String) -> [DeviceRoute] {
        guard safeRoot(root) else { return [] }
        var groups: [String: [String]] = [:]
        for line in listing.components(separatedBy: .newlines) {
            let segment = (line as NSString).lastPathComponent
            guard safeName(segment), line == root + "/" + segment,
                  let split = segment.range(of: "--", options: .backwards),
                  !segment[split.upperBound...].isEmpty,
                  segment[split.upperBound...].allSatisfy({ $0.isASCII && $0.isNumber }) else { continue }
            let name = String(segment[..<split.lowerBound])
            guard safeName(name) else { continue }
            groups[name, default: []].append(segment)
        }
        return groups.keys.sorted().map { DeviceRoute(name: $0, segments: groups[$0]!.sorted()) }
    }

    struct RemoteFile {
        let segment: String
        let name: String
        let size: Int64
        let hash: String
    }
    static func inventory(_ endpoint: DeviceEndpoint, root: String, route: DeviceRoute, cancel: DeviceCancellation) throws -> [RemoteFile] {
        guard safeRoot(root), safeName(route.name), !route.segments.isEmpty,
              route.segments.allSatisfy(safeName) else { throw DeviceFailure.invalid("잘못된 주행 경로입니다.") }
        var files: [RemoteFile] = []
        for segment in route.segments {
            let dir = root + "/" + segment
            let script = "test -d '\(dir)' && test ! -L '\(dir)' || exit 1; for p in '\(dir)'/*; do if [ -L \"$p\" ]; then exit 7; elif [ -f \"$p\" ]; then printf '%s\\n' \"$p\"; elif [ -e \"$p\" ]; then exit 7; fi; done"
            let listing = try remote(endpoint, script, cancel: cancel)
            for line in listing.components(separatedBy: .newlines) where !line.isEmpty {
                let name = (line as NSString).lastPathComponent
                guard safeName(name), line == dir + "/" + name else { throw DeviceFailure.invalid("지원하지 않는 파일 이름이 있습니다.") }
                let meta = try remote(endpoint, "wc -c < '\(line)' && sha256sum '\(line)'", cancel: cancel)
                    .split(whereSeparator: { $0.isWhitespace }).map(String.init)
                guard meta.count >= 2, let size = Int64(meta[0]), size >= 0, size < Int64.max,
                      meta[1].count == 64, meta[1].allSatisfy({ $0.isHexDigit }) else {
                    throw DeviceFailure.command("기기에서 파일 크기 또는 SHA-256을 확인할 수 없습니다.")
                }
                files.append(RemoteFile(segment: segment, name: name, size: size, hash: meta[1].lowercased()))
            }
        }
        guard !files.isEmpty else { throw DeviceFailure.invalid("주행에 복사할 파일이 없습니다.") }
        return files
    }

    static func hash(_ url: URL, cancel: DeviceCancellation) throws -> String {
        try cancel.check()
        let f = try FileHandle(forReadingFrom: url); defer { try? f.close() }
        var digest = SHA256()
        while let data = try f.read(upToCount: 1024 * 1024), !data.isEmpty {
            try cancel.check(); digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    /// A route is exposed only after every file has passed size and SHA-256 verification.
    static func download(_ endpoint: DeviceEndpoint, root: String, route: DeviceRoute,
                         base: URL, cancel: DeviceCancellation,
                         progress: @escaping (Int64, Int64, String) -> Void) throws -> URL {
        let files = try inventory(endpoint, root: root, route: route, cancel: cancel)
        let key = SHA256.hash(data: Data((endpoint.id + "|" + root + "|" + route.name).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let fm = FileManager.default
        let staging = base.appendingPathComponent("Staging", isDirectory: true).appendingPathComponent(key, isDirectory: true)
        let destination = base.appendingPathComponent("Routes", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        // Remove leftovers from an earlier inventory before promoting the route.
        let expected = Set(files.map { $0.segment + "/" + $0.name })
        let segments = Set(files.map(\.segment))
        for dir in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            let segment = dir.lastPathComponent
            let link = (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
            guard segments.contains(segment), !link else { try fm.removeItem(at: dir); continue }
            for child in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
                let childLink = (try? child.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
                if childLink || !expected.contains(segment + "/" + child.lastPathComponent) { try fm.removeItem(at: child) }
            }
        }
        var total: Int64 = 0
        for file in files {
            let (sum, overflow) = total.addingReportingOverflow(file.size)
            guard !overflow else { throw DeviceFailure.invalid("주행 파일 크기가 너무 큽니다.") }
            total = sum
        }
        var done: Int64 = 0
        for file in files {
            try cancel.check()
            let dir = staging.appendingPathComponent(file.segment, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let local = dir.appendingPathComponent(file.name)
            let remotePath = root + "/" + file.segment + "/" + file.name
            var size = ((try? fm.attributesOfItem(atPath: local.path)[.size]) as? NSNumber)?.int64Value ?? 0
            if size > file.size { try fm.removeItem(at: local); size = 0 }
            // A complete but stale file must be replaced before continuing.
            if size == file.size, fm.fileExists(atPath: local.path), try hash(local, cancel: cancel) != file.hash {
                try fm.removeItem(at: local); size = 0
            }
            if size < file.size || !fm.fileExists(atPath: local.path) {
                if !fm.fileExists(atPath: local.path) { fm.createFile(atPath: local.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: local)
                defer { try? handle.close() }
                try handle.seekToEnd()
                let (exe, args) = try command(endpoint, script: "tail -c +\(size + 1) '\(remotePath)'")
                try run(exe, args, cancel: cancel) { chunk in
                    guard Int64(chunk.count) <= file.size - size else { throw DeviceFailure.verification("원본 크기가 변경되었습니다.") }
                    try handle.write(contentsOf: chunk)
                    size += Int64(chunk.count)
                    progress(done + size, total, file.name)
                }
                try handle.close()
            }
            guard size == file.size, try hash(local, cancel: cancel) == file.hash else {
                try? fm.removeItem(at: local)
                throw DeviceFailure.verification("\(file.name) 검증에 실패했습니다. 다시 시도하세요.")
            }
            done += file.size
            progress(done, total, file.name)
        }
        try cancel.check()
        let final = destination.appendingPathComponent(route.name + "-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        try fm.moveItem(at: staging, to: final)
        return final
    }
}

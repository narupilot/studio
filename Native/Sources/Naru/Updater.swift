import SwiftUI
import AppKit
import CryptoKit

enum UpdateError: LocalizedError {
    case invalid(String), http(Int), verification(String)
    var errorDescription: String? {
        switch self {
        case .invalid(let s), .verification(let s): return s
        case .http(let code): return "GitHub 요청 실패 (HTTP \(code))."
        }
    }
}

struct UpdateAsset: Decodable, Sendable {
    let name: String
    let size: Int64
    let browser_download_url: URL
}

struct UpdateRelease: Decodable, Sendable {
    let tag_name: String
    let prerelease: Bool
    let draft: Bool
    let assets: [UpdateAsset]
    var runID: Int? {
        guard tag_name.hasPrefix("preview-") else { return nil }
        let digits = tag_name.dropFirst(8)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(digits), value > 0 else { return nil }
        return value
    }
    var zip: UpdateAsset? { assets.first { $0.name == "naru-studio.zip" } }
    var sums: UpdateAsset? { assets.first { $0.name == "SHA256SUMS" } }
}

/// Restrict both initial URLs and redirects to GitHub's release delivery hosts.
final class UpdateRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static func allowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil, let host = url.host?.lowercased() else { return false }
        return ["api.github.com", "github.com", "release-assets.githubusercontent.com",
                "objects.githubusercontent.com", "github-releases.githubusercontent.com"].contains(host)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allowed) == true ? request : nil)
    }
}

enum UpdateService {
    static let releases = URL(string: "https://api.github.com/repos/narupilot/studio/releases")!
    static func validAsset(_ asset: UpdateAsset, tag: String) -> Bool {
        let url = asset.browser_download_url
        guard UpdateRedirects.allowed(url),
              url.host?.lowercased() == "github.com", url.query == nil, url.fragment == nil,
              tag.hasPrefix("preview-"), !tag.dropFirst(8).isEmpty,
              tag.dropFirst(8).allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return url.path == "/narupilot/studio/releases/download/" + tag + "/" + asset.name
    }
    static func newest(_ releases: [UpdateRelease]) -> UpdateRelease? {
        releases.filter { !$0.draft && $0.prerelease && $0.runID != nil && $0.zip != nil && $0.sums != nil }
            .max { ($0.runID ?? 0) < ($1.runID ?? 0) }
    }
    static func checksum(_ text: String, filename: String = "naru-studio.zip") throws -> String {
        let matches = text.components(separatedBy: .newlines).compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            guard fields.count == 2, fields[1] == Substring(filename) || fields[1] == Substring("*" + filename),
                  fields[0].count == 64, fields[0].allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
            return String(fields[0]).lowercased()
        }
        guard matches.count == 1 else { throw UpdateError.verification("ZIP의 SHA-256 항목을 확인할 수 없습니다.") }
        return matches[0]
    }
    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation(); hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func verifyZIP(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        let magic = try file.read(upToCount: 4); try file.close()
        guard magic == Data([0x50, 0x4b, 0x03, 0x04]) else { throw UpdateError.verification("ZIP 형식이 아닙니다.") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-tq", url.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.verification("ZIP 무결성 검사에 실패했습니다.") }
    }
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.httpShouldSetCookies = false
        config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config, delegate: UpdateRedirects(), delegateQueue: nil)
    }
    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("naru-studio-updater", forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" { request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept") }
        return request
    }
    static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, let url = http.url, UpdateRedirects.allowed(url) else {
            throw UpdateError.invalid("허용되지 않는 응답 주소입니다.")
        }
        guard (200..<300).contains(http.statusCode) else { throw UpdateError.http(http.statusCode) }
    }
    static func check() async throws -> UpdateRelease? {
        let session = Self.session(); defer { session.invalidateAndCancel() }
        var all: [UpdateRelease] = []
        for page in 1...20 {
            var components = URLComponents(url: releases, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "per_page", value: "100"), URLQueryItem(name: "page", value: String(page))]
            let (data, response) = try await session.data(for: request(components.url!))
            try validate(response)
            let batch = try JSONDecoder().decode([UpdateRelease].self, from: data)
            all += batch
            if batch.count < 100 { return newest(all) }
        }
        throw UpdateError.invalid("릴리스 목록이 너무 길어 최신 버전을 확정할 수 없습니다.")
    }
    static func download(_ release: UpdateRelease) async throws -> URL {
        guard let zip = release.zip, let sums = release.sums, zip.size > 0, zip.size <= 2_147_483_648,
              sums.size > 0, sums.size <= 1_048_576, validAsset(zip, tag: release.tag_name),
              validAsset(sums, tag: release.tag_name) else { throw UpdateError.invalid("릴리스 파일 정보가 올바르지 않습니다.") }
        let session = Self.session(); defer { session.invalidateAndCancel() }
        let (sumData, sumResponse) = try await session.data(for: request(sums.browser_download_url))
        try validate(sumResponse)
        guard sumData.count <= 1_048_576, let text = String(data: sumData, encoding: .utf8) else {
            throw UpdateError.invalid("체크섬 파일을 읽을 수 없습니다.")
        }
        let expected = try checksum(text)
        let (temp, response) = try await session.download(for: request(zip.browser_download_url))
        defer { try? FileManager.default.removeItem(at: temp) }
        try validate(response)
        let verified = try await Task.detached {
            let actualSize = ((try FileManager.default.attributesOfItem(atPath: temp.path)[.size]) as? NSNumber)?.int64Value
            guard actualSize == zip.size, try sha256(temp) == expected else { throw UpdateError.verification("SHA-256 검증에 실패했습니다.") }
            try verifyZIP(temp)
            return true
        }.value
        guard verified else { throw UpdateError.verification("검증에 실패했습니다.") }
        try Task.checkCancellation()
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw UpdateError.invalid("Application Support 경로를 찾을 수 없습니다.")
        }
        let dir = support.appendingPathComponent("naru studio/Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let destination = dir.appendingPathComponent("naru-studio-" + release.tag_name + "-" + UUID().uuidString + ".zip")
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }
}

@MainActor @Observable final class UpdateCenter {
    static let shared = UpdateCenter()
    private var checkedAtLaunch = false
    var automatic: Bool {
        didSet { UserDefaults.standard.set(automatic, forKey: "updates.automatic") }
    }
    var busy = false
    var status = "업데이트를 확인하지 않았습니다."
    var release: UpdateRelease?
    var verifiedFile: URL?
    var currentVersion: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }
    init() { automatic = UserDefaults.standard.bool(forKey: "updates.automatic") }
    func checkIfEnabled() {
        guard automatic, !checkedAtLaunch else { return }
        checkedAtLaunch = true
        check()
    }
    func check() {
        guard !busy else { return }
        busy = true; status = "GitHub 릴리스 확인 중…"; release = nil; verifiedFile = nil
        Task {
            defer { busy = false }
            do {
                let latest = try await UpdateService.check()
                if let latest, let id = latest.runID, currentVersion == 0 || id > currentVersion {
                    release = latest
                    status = currentVersion == 0 ? "현재 빌드 번호를 확인할 수 없습니다. 최신 미리보기 · \(id)" : "새 미리보기 버전 · \(id)"
                } else if latest == nil {
                    status = "게시된 미리보기 릴리스가 없습니다."
                } else { status = "현재 버전이 최신입니다." }
            } catch { status = error.localizedDescription }
        }
    }
    func download() {
        guard !busy, let release else { return }
        busy = true; status = "ZIP 다운로드 및 무결성 검증 중…"
        Task {
            defer { busy = false }
            do {
                verifiedFile = try await UpdateService.download(release)
                status = "SHA-256 및 ZIP 검증 완료. Finder에서 파일을 확인하세요."
            } catch { status = error.localizedDescription }
        }
    }
    func reveal() {
        guard let verifiedFile else { return }
        NSWorkspace.shared.activateFileViewerSelecting([verifiedFile])
    }
}

@MainActor struct UpdateSettings: View {
    @Bindable private var center = UpdateCenter.shared
    var body: some View {
        Section("업데이트") {
            Toggle("실행 시 미리보기 업데이트 확인", isOn: $center.automatic)
                .onChange(of: center.automatic) { _, enabled in if enabled { center.checkIfEnabled() } }
            Text("활성화하면 GitHub에서 공개 릴리스 정보를 확인합니다.")
                .font(.caption).foregroundStyle(.secondary)
            Text(center.status).textSelection(.enabled)
            if center.busy { ProgressView().controlSize(.small) }
            Button("지금 확인") { center.check() }.disabled(center.busy)
            if center.release != nil {
                Button("다운로드 및 검증") { center.download() }.disabled(center.busy)
            }
            if center.verifiedFile != nil {
                Button("Finder에서 보기") { center.reveal() }
            }
        }
    }
}

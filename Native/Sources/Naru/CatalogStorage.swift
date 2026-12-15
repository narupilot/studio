import Foundation
import AVFoundation
import CryptoKit

struct SourceFile: Codable, Sendable, Equatable {
    let url: URL
    let segment: Int
    let name: String
}

enum CatalogIOError: LocalizedError {
    case unsupported, unsafeArchive, unreadable, storage(String), duplicate, conflict
    var errorDescription: String? {
        switch self {
        case .unsupported: return "지원하는 주행 파일을 찾지 못했습니다."
        case .unsafeArchive: return "안전하지 않거나 지원하지 않는 ZIP입니다."
        case .unreadable: return "원본 파일을 읽을 수 없습니다."
        case .storage(let message): return "라이브러리 저장 실패 · " + message
        case .duplicate: return "이미 가져온 원본입니다."
        case .conflict: return "같은 주행과 구간에 내용이 다른 원본이 있습니다. 기존 원본은 유지했습니다."
        }
    }
}

struct CatalogProbe: Sendable {
    let source: SourceFile
    let route: String
    let original: String
    let digest: String
    let bytes: Int64
    let duration: Double
    let date: Date
    let video: Bool
    let audio: Bool
    let width: Int?
    let height: Int?
    let fps: Double?
    let bookmark: Data?
}

enum CatalogDisk {
    static let videos: Set<String> = ["mp4", "mov", "m4v", "hevc", "h265", "h264", "ts"]
    static func supported(_ name: String) -> Bool {
        let lower = name.lowercased()
        return videos.contains((lower as NSString).pathExtension) ||
            lower == "rlog" || lower == "qlog" ||
            lower.hasSuffix(".rlog.zst") || lower.hasSuffix(".qlog.zst") ||
            lower == "rlog.zst" || lower == "qlog.zst" ||
            lower.hasSuffix("--rlog.zst") || lower.hasSuffix("--qlog.zst") ||
            lower.hasSuffix(".rlog.bz2") || lower.hasSuffix(".qlog.bz2") ||
            lower == "rlog.bz2" || lower == "qlog.bz2" ||
            lower.hasSuffix("--rlog.bz2") || lower.hasSuffix("--qlog.bz2")
    }
    static func splitSegment(_ s: String) -> (String, Int, String?)? {
        let re = try! NSRegularExpression(pattern: #"^(.+?)--([0-9]+)(?:--(.+))?$"#)
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)),
              let segment = Int(ns.substring(with: m.range(at: 2))) else { return nil }
        let suffix = m.range(at: 3).location == NSNotFound ? nil : ns.substring(with: m.range(at: 3))
        return (ns.substring(with: m.range(at: 1)), segment, suffix)
    }
    static func identity(_ file: URL, root: URL) -> (String, Int, String) {
        let basename = file.lastPathComponent
        let stem = (basename as NSString).deletingPathExtension
        if let p = splitSegment(stem), let suffix = p.2 {
            let ext = (basename as NSString).pathExtension
            return (p.0, p.1, suffix + (ext.isEmpty ? "" : "." + ext))
        }
        var parent = file.deletingLastPathComponent()
        while parent.path.count >= root.path.count && parent.path != "/" {
            let part = parent.lastPathComponent
            if let p = splitSegment(part), p.2 == nil { return (p.0, p.1, basename) }
            if let n = Int(part), n >= 0 {
                return (parent.deletingLastPathComponent().lastPathComponent, n, basename)
            }
            if parent.path == root.path { break }
            parent.deleteLastPathComponent()
        }
        // Standalone logs and videos each form an independent route.
        var route = stem
        for suffix in [".rlog", ".qlog"] where route.lowercased().hasSuffix(suffix) {
            route.removeLast(suffix.count)
        }
        return (route, 0, basename)
    }
    static func digest(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let data = try h.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func probe(_ url: URL, copy: Bool, store: URL) async throws -> [CatalogProbe] {
        let fm = FileManager.default
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let token = UUID().uuidString
        let staging = store.appendingPathComponent("Media", isDirectory: true).appendingPathComponent(token, isDirectory: true)
        var root = url
        var extracted = false
        var keep = false
        defer { if !keep && (copy || extracted) { try? fm.removeItem(at: staging) } }
        if url.pathExtension.lowercased() == "zip" {
            extracted = true
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try extract(url, to: staging)
            root = staging
        }
        let rootIsDirectory = (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        var candidates: [URL] = []
        if rootIsDirectory {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]) else { throw CatalogIOError.unreadable }
            while let f = enumerator.nextObject() as? URL {
                try Task.checkCancellation()
                let values = try f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
                if values.isRegularFile == true && supported(f.lastPathComponent) { candidates.append(f) }
            }
        } else if supported(root.lastPathComponent) { candidates = [root] }
        guard !candidates.isEmpty else { throw CatalogIOError.unsupported }
        if copy && !extracted { try fm.createDirectory(at: staging, withIntermediateDirectories: true) }
        var result: [CatalogProbe] = []
        for (ordinal, source) in candidates.sorted(by: { $0.path < $1.path }).enumerated() {
            try Task.checkCancellation()
            let (route, segment, name) = identity(source, root: rootIsDirectory ? root : root.deletingLastPathComponent())
            let destination: URL
            if copy && !extracted {
                destination = staging.appendingPathComponent("\(ordinal)-" + source.lastPathComponent)
                try fm.copyItem(at: source, to: destination)
            } else { destination = source }
            let values = try destination.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let hash = try digest(destination)
            let isVideo = videos.contains(source.pathExtension.lowercased())
            var seconds = 0.0, video = false, audio = false
            var width: Int?, height: Int?, fps: Double?
            if isVideo {
                let asset = AVURLAsset(url: destination)
                if let d = try? await asset.load(.duration), d.seconds.isFinite { seconds = max(0, d.seconds) }
                let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                video = !tracks.isEmpty
                if let track = tracks.first {
                    if let size = try? await track.load(.naturalSize), size.width.isFinite, size.height.isFinite,
                       size.width > 0, size.height > 0, size.width < 100000, size.height < 100000 {
                        width = Int(size.width); height = Int(size.height)
                    }
                    if let rate = try? await track.load(.nominalFrameRate), rate.isFinite, rate > 0 { fps = Double(rate) }
                }
                audio = !((try? await asset.loadTracks(withMediaType: .audio)) ?? []).isEmpty
            }
            let bookmark = (!copy && !extracted) ? try? source.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) : nil
            let routeDate = DateFormatter()
            routeDate.locale = Locale(identifier: "en_US_POSIX")
            routeDate.timeZone = TimeZone(secondsFromGMT: 0)
            routeDate.dateFormat = "yyyy-MM-dd--HH-mm-ss"
            result.append(CatalogProbe(source: SourceFile(url: destination, segment: segment, name: name),
                route: route, original: source.path, digest: hash, bytes: Int64(values.fileSize ?? 0),
                duration: seconds, date: routeDate.date(from: route) ?? values.contentModificationDate ?? Date(timeIntervalSince1970: 0),
                video: video, audio: audio, width: width, height: height, fps: fps, bookmark: bookmark))
        }
        keep = true
        return result
    }

    static func discard(_ probes: [CatalogProbe], store: URL) {
        let media = store.appendingPathComponent("Media", isDirectory: true).standardizedFileURL
        guard let path = probes.first?.source.url.standardizedFileURL.path,
              path.hasPrefix(media.path + "/") else { return }
        let suffix = String(path.dropFirst(media.path.count + 1))
        guard let token = suffix.split(separator: "/").first, UUID(uuidString: String(token)) != nil else { return }
        try? FileManager.default.removeItem(at: media.appendingPathComponent(String(token), isDirectory: true))
    }

    // Validate both central and local ZIP headers before invoking the system extractor.
    static func extract(_ archive: URL, to destination: URL) throws {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        func u16(_ i: Int) -> Int { Int(data[i]) | Int(data[i+1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i+2) << 16 }
        guard data.count >= 22 else { throw CatalogIOError.unsafeArchive }
        var end: Int?
        for i in stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1) {
            if u32(i) == 0x06054b50 && i + 22 + u16(i+20) == data.count { end = i; break }
        }
        guard let e = end, u16(e+4) == 0, u16(e+6) == 0, u16(e+8) == u16(e+10) else { throw CatalogIOError.unsafeArchive }
        let count = u16(e+10), centralSize = u32(e+12), offset = u32(e+16)
        guard count > 0, count < 65535, offset <= e, centralSize <= e-offset else { throw CatalogIOError.unsafeArchive }
        var pos = offset, total = 0
        var names = Set<String>()
        func safeExtras(_ start: Int, _ length: Int) -> Bool {
            var j = start
            while j < start + length {
                guard j + 4 <= start + length else { return false }
                let kind = u16(j), n = u16(j+2)
                guard kind != 0x0001, kind != 0x7075, j + 4 + n <= start + length else { return false }
                j += 4 + n
            }
            return true
        }
        for _ in 0..<count {
            guard pos + 46 <= e, u32(pos) == 0x02014b50 else { throw CatalogIOError.unsafeArchive }
            let flags = u16(pos+8), method = u16(pos+10), compressed = u32(pos+20), size = u32(pos+24)
            let n = u16(pos+28), x = u16(pos+30), c = u16(pos+32), local = u32(pos+42)
            let mode = (u32(pos+38) >> 16) & 0xF000
            guard flags & 1 == 0, [0,8].contains(method), [0,0x4000,0x8000].contains(mode),
                  pos + 46 + n + x + c <= e, local + 30 <= offset,
                  u32(local) == 0x04034b50, u16(local+6) == flags, u16(local+8) == method, u16(local+26) == n,
                  local + 30 + n + u16(local+28) + compressed <= offset,
                  data[(pos+46)..<(pos+46+n)] == data[(local+30)..<(local+30+n)],
                  safeExtras(pos+46+n, x), safeExtras(local+30+n, u16(local+28)),
                  let name = String(data: data[(pos+46)..<(pos+46+n)], encoding: .utf8) else { throw CatalogIOError.unsafeArchive }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0"),
                  !parts.contains(".."), !parts.contains("."), !parts.dropLast().contains(""),
                  !name.contains(":"), names.insert(name.lowercased()).inserted,
                  size <= max(1,compressed) * 1000 else { throw CatalogIOError.unsafeArchive }
            total += size
            guard total <= 20 * 1024 * 1024 * 1024 else { throw CatalogIOError.unsafeArchive }
            pos += 46 + n + x + c
        }
        guard pos == offset + centralSize else { throw CatalogIOError.unsafeArchive }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-q", archive.path, "-d", destination.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CatalogIOError.unsafeArchive }
    }
}

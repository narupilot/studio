import Foundation

/// Reads Annex B start codes in bounded blocks, including codes crossing block boundaries.
private final class AnnexBReader {
    private let file: FileHandle
    private let transport: ElementaryTransport?
    private var block = Data()
    private var cursor = 0
    private var position = 0
    private var zeros = 0
    private var previous: (start: Int, payload: Int)?
    private var ended = false

    init(url: URL, transport: ElementaryTransport? = nil) throws {
        file = try FileHandle(forReadingFrom: url)
        self.transport = transport
    }
    deinit { try? file.close() }

    private func startCode() throws -> (Int, Int)? {
        while true {
            if cursor == block.count {
                try Task.checkCancellation()
                if let transport { block = try transport.nextBlock() }
                else { block = try file.read(upToCount: 256 * 1024) ?? Data() }
                cursor = 0
                if block.isEmpty { return nil }
            }
            // Search for the byte terminating a start code, keeping zeros across blocks.
            if zeros == 0 {
                let found: Int? = block.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                    guard let base = bytes.baseAddress,
                          let p = memchr(base.advanced(by: cursor), 0, bytes.count - cursor) else { return nil }
                    return base.distance(to: UnsafeRawPointer(p))
                }
                if let found {
                    position += found - cursor
                    cursor = found
                } else {
                    position += block.count - cursor
                    cursor = block.count
                    continue
                }
            }
            let byte = block[cursor]
            cursor += 1
            position += 1
            if byte == 0 { zeros = min(zeros + 1, 3) }
            else {
                let count = zeros
                zeros = 0
                if byte == 1 && count >= 2 { return (position - count - 1, position) }
            }
        }
    }

    func next() throws -> Range<Int>? {
        if ended { return nil }
        if previous == nil { previous = try startCode() }
        guard let current = previous else { ended = true; return nil }
        if let following = try startCode() {
            previous = following
            return current.payload..<following.0
        }
        ended = true
        return current.payload..<position
    }
}

/// The index retains ranges and keyframe ordinals only; payloads are read on demand.
final class ElementaryStreamIndex {
    let codec: ElementaryCodec
    private let reader: AnnexBReader
    private let transport: ElementaryTransport?
    private let file: FileHandle
    private var units: [MediaUnit] = []
    private var pending: [Range<Int>] = []
    private var hasVCL = false
    private var key = false
    private var offset = 0
    private var params: [Int: Data] = [:]
    private var eof = false

    init(url: URL, codec: ElementaryCodec, isTransport: Bool = false) throws {
        self.codec = codec
        let transport = isTransport ? try ElementaryTransport(url: url) : nil
        self.transport = transport
        reader = try AnnexBReader(url: url, transport: transport)
        file = try FileHandle(forReadingFrom: url)
        guard try ensure(0) else { throw MediaError.invalid("영상 프레임이 없습니다.") }
        let needed = codec == .hevc ? [32, 33, 34] : [7, 8]
        guard needed.allSatisfy({ params[$0] != nil }) else {
            throw MediaError.invalid("코덱 설정이 없습니다.")
        }
    }

    deinit { try? file.close() }

    var parameters: [Data] {
        (codec == .hevc ? [32, 33, 34] : [7, 8]).compactMap { params[$0] }
    }

    func presentationTime(at ordinal: Int) -> Double? {
        guard units.indices.contains(ordinal) else { return nil }
        return transport?.presentationTime(at: units[ordinal].offset)
    }

    func read(_ range: Range<Int>) throws -> Data {
        if let transport { return try transport.read(range) }
        guard range.count <= 64 * 1024 * 1024 else { throw MediaError.invalid("NAL 크기 제한 초과") }
        try file.seek(toOffset: UInt64(range.lowerBound))
        let data = try file.read(upToCount: range.count) ?? Data()
        guard data.count == range.count else { throw MediaError.invalid("영상 파일이 변경되었습니다.") }
        return data
    }

    private func flush() {
        if hasVCL { units.append(MediaUnit(nals: pending, key: key, offset: offset)) }
        pending = []
        hasVCL = false
        key = false
    }

    func ensure(_ ordinal: Int) throws -> Bool {
        guard ordinal >= 0 else { return false }
        while units.count <= ordinal && !eof {
            try Task.checkCancellation()
            guard let range = try reader.next() else {
                flush()
                eof = true
                break
            }
            let headerSize = codec == .hevc ? 3 : 2
            guard range.count >= headerSize else { continue }
            let header = try read(range.lowerBound..<(range.lowerBound + headerSize))
            let type = codec == .hevc ? Int((header[0] >> 1) & 0x3f) : Int(header[0] & 0x1f)
            let vcl = codec == .hevc ? type <= 31 : (1...5).contains(type)
            let first = vcl && (header[headerSize - 1] & 0x80 != 0)
            let parameter = codec == .hevc ? (32...34).contains(type) : (type == 7 || type == 8)
            let prefix = codec == .hevc ? (parameter || type == 35 || type == 39) : (parameter || type == 9 || type == 6)
            if hasVCL && ((vcl && first) || prefix) { flush() }
            if parameter && params[type] == nil { params[type] = try read(range) }
            if vcl && !hasVCL { offset = range.lowerBound; hasVCL = true }
            if vcl && (codec == .hevc ? (16...23).contains(type) : type == 5) { key = true }
            pending.append(range)
        }
        return units.indices.contains(ordinal)
    }

    var indexedCount: Int { units.count }
    var isComplete: Bool { eof }
    func unit(_ ordinal: Int) -> MediaUnit { units[ordinal] }

    func allCount() throws -> Int {
        while !eof { _ = try ensure(units.count) }
        return units.count
    }
}

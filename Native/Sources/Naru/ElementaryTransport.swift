import Foundation

/// Incremental MPEG-TS video demux. The index maps elementary offsets to packet
/// payloads, so seeking never requires a second full demux or a copied movie.
final class ElementaryTransport {
    private struct Span {
        let logical: Range<Int>
        let physical: Int
    }
    private let input: FileHandle
    private let random: FileHandle
    private var spans: [Span] = []
    private var anchors: [(Int, Double)] = []
    private var logicalEnd = 0
    private var physicalEnd = 0
    private var initialized = false
    private var ended = false
    private var videoPID: Int?
    private var lastPTS: Int64?
    private var wrap: Int64 = 0

    init(url: URL) throws {
        input = try FileHandle(forReadingFrom: url)
        random = try FileHandle(forReadingFrom: url)
    }

    deinit {
        try? input.close()
        try? random.close()
    }

    func nextBlock() throws -> Data {
        while !ended {
            try Task.checkCancellation()
            let size = 188 * 1024
            let data = try input.read(upToCount: size) ?? Data()
            if data.isEmpty { ended = true; return Data() }
            var start = 0
            if !initialized {
                while start + 376 < data.count &&
                        !(data[start] == 0x47 && data[start + 188] == 0x47 && data[start + 376] == 0x47) {
                    start += 1
                }
                guard start + 376 < data.count else { throw MediaError.invalid("MPEG-TS 동기 바이트가 없습니다.") }
                initialized = true
            }
            var result = Data()
            while start + 188 <= data.count {
                guard data[start] == 0x47 else { throw MediaError.invalid("MPEG-TS 패킷 불연속") }
                let pid = (Int(data[start + 1] & 0x1f) << 8) | Int(data[start + 2])
                let payloadStart = data[start + 1] & 0x40 != 0
                let control = (data[start + 3] >> 4) & 3
                var p = start + 4
                if control == 2 || control == 3 { p += 1 + Int(data[p]) }
                if (control == 1 || control == 3) && p < start + 188 {
                    if payloadStart && p + 9 <= start + 188 && data[p] == 0 && data[p + 1] == 0 &&
                        data[p + 2] == 1 && (0xe0...0xef).contains(data[p + 3]) {
                        if videoPID == nil { videoPID = pid }
                        if videoPID == pid {
                            if data[p + 7] & 0x80 != 0 && p + 14 <= start + 188 {
                                let raw = (Int64(data[p + 9] & 0x0e) << 29) |
                                    (Int64(data[p + 10]) << 22) | (Int64(data[p + 11] & 0xfe) << 14) |
                                    (Int64(data[p + 12]) << 7) | Int64(data[p + 13] >> 1)
                                if let lastPTS, raw < lastPTS - (1 << 32) { wrap += 1 << 33 }
                                lastPTS = raw
                                anchors.append((logicalEnd, Double(raw + wrap) / 90_000))
                            }
                            p += 9 + Int(data[p + 8])
                            if p < start + 188 { append(data, range: p..<(start + 188), to: &result) }
                        }
                    } else if videoPID == pid && !payloadStart {
                        append(data, range: p..<(start + 188), to: &result)
                    }
                }
                start += 188
            }
            // FileHandle may return a short read. Keep packet alignment across reads.
            if start != data.count {
                let remainder = data.count - start
                try input.seek(toOffset: UInt64(physicalEnd + start))
                if data.count < size && remainder > 0 { ended = true }
            }
            physicalEnd += start
            // An audio-only block must not be mistaken for end of elementary stream.
            if !result.isEmpty { return result }
        }
        return Data()
    }

    private func append(_ data: Data, range: Range<Int>, to result: inout Data) {
        spans.append(Span(logical: logicalEnd..<(logicalEnd + range.count), physical: physicalEnd + range.lowerBound))
        logicalEnd += range.count
        result.append(contentsOf: data[range])
    }

    private func spanIndex(_ offset: Int) -> Int? {
        var lo = 0, hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if spans[mid].logical.upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo < spans.count && spans[lo].logical.contains(offset) ? lo : nil
    }

    func read(_ range: Range<Int>) throws -> Data {
        guard !range.isEmpty else { return Data() }
        guard range.count <= 64 * 1024 * 1024, let first = spanIndex(range.lowerBound),
              let last = spanIndex(range.upperBound - 1) else {
            throw MediaError.invalid("잘못된 전송 스트림 범위")
        }
        let begin = spans[first].physical + range.lowerBound - spans[first].logical.lowerBound
        let end = spans[last].physical + range.upperBound - spans[last].logical.lowerBound
        try random.seek(toOffset: UInt64(begin))
        guard let bytes = try random.read(upToCount: end - begin), bytes.count == end - begin else {
            throw MediaError.invalid("영상 파일이 변경되었습니다.")
        }
        var result = Data()
        result.reserveCapacity(range.count)
        for i in first...last {
            let span = spans[i]
            let lower = max(range.lowerBound, span.logical.lowerBound)
            let upper = min(range.upperBound, span.logical.upperBound)
            let p = span.physical + lower - span.logical.lowerBound - begin
            result.append(contentsOf: bytes[p..<(p + upper - lower)])
        }
        return result
    }

    func presentationTime(at offset: Int) -> Double? {
        var lo = 0, hi = anchors.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if anchors[mid].0 <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? anchors[lo - 1].1 : nil
    }
}

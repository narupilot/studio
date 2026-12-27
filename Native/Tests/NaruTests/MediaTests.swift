import CoreVideo
import Foundation
import Testing
@testable import Naru

struct MediaTests {
    @Test func nativeStreamSeeksToTheRequestedPixels() throws {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/levels.hevc")
        let file = SourceFile(url: url, segment: 0, name: "fcamera.hevc")
        let frames = (0...400).map {
            FrameStamp(source: "Road", segment: 0, ordinal: $0, t: Double($0)/20, frameID: $0 + 1)
        }
        let media = try DriveMedia(files: [file], frames: frames)
        // A distinct luma at each adjacent frame catches stale pixels even if
        // the renderer was handed the correct timestamp. Cross IDRs both ways.
        for i in [0, 1, 7, 22, 3, 399, 400, 0] {
            let image = try #require(try media.pixelBuffer("Road", at: frames[i].t))
            try #require(CVPixelBufferGetPlaneCount(image) == 2)
            try #require(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let start = try #require(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            let offset = CVPixelBufferGetBytesPerRowOfPlane(image, 0) * 48 + 80
            let y = Int(start.load(fromByteOffset: offset, as: UInt8.self))
            #expect(abs(y - (32 + (i * 11) % 180)) <= 4)
        }
    }

    @Test func coverageDoesNotBridgeMissingFrames() {
        let coverage = DriveMedia.intervals([0, 0.05, 0.10, 1, 1.05])
        #expect(coverage.count == 2)
        #expect(coverage[0] == 0...0.10)
        #expect(!coverage.contains { $0.contains(0.5) })
        let oneMissing=DriveMedia.intervals([0,0.05,0.10,0.20,0.25])
        #expect(oneMissing == [0...0.10,0.20...0.25])
    }

    @Test func queuedPlaybackNeverRunsAheadAcrossAHole() throws {
        let file=SourceFile(url:URL(fileURLWithPath:"/missing-naru-test/fcamera.hevc"),segment:0,name:"fcamera.hevc")
        let times=[0.0,0.05,0.1,0.42,0.47]
        let stamps=times.enumerated().map { i,t in FrameStamp(source:"Road",segment:0,ordinal:i,t:t,frameID:i) }
        let media=try DriveMedia(files:[file],frames:stamps)
        #expect(media.successors(of:stamps[0],limit:4)==Array(stamps[1...2]))
        #expect(media.successors(of:stamps[2],limit:4).isEmpty)
        #expect(media.nearestStamp("Road",at:0.25)==nil)
    }

    @Test func loggedMediaIsOpenedOnlyOnDemand() throws {
        let url = URL(fileURLWithPath: "/missing-naru-test/fcamera.hevc")
        let media = try DriveMedia(files: [SourceFile(url: url, segment: 0, name: "fcamera.hevc")],
            frames: [FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 1, frameID: 1)])
        #expect(!media.synchronized)
        #expect(media.issues.isEmpty)
        #expect(media.coverage["Road"] == [1...1])
        #expect(try media.frame("Road", at: 0) == nil)
        #expect(media.issues.isEmpty)
        do {
            _ = try media.frame("Road", at: 1)
            Issue.record("Expected the missing source to fail on demand")
        } catch {}
        #expect(!media.issues.isEmpty)
        #expect(!media.synchronized)
    }

    @Test func estimatesCanBeDisabledWithoutOpeningMedia() throws {
        let url = URL(fileURLWithPath: "/missing-naru-test/fcamera.hevc")
        let media = try DriveMedia(files: [SourceFile(url: url, segment: 9, name: "fcamera.hevc")],
            frames: [], firstSegment: 4, allowEstimates: false)
        #expect(media.times.isEmpty)
        #expect(media.duration == 0)
        #expect(media.issues.allSatisfy { !$0.contains("실패") })
        #expect(try media.frame("Road", at: 0) == nil)
    }

    @Test func missingSiblingDoesNotReceiveEstimatedStamps() throws {
        let road = SourceFile(url: URL(fileURLWithPath: "/missing-naru-test/fcamera.hevc"), segment: 0, name: "fcamera.hevc")
        let wide = SourceFile(url: URL(fileURLWithPath: "/missing-naru-test/ecamera.hevc"), segment: 0, name: "ecamera.hevc")
        let media = try DriveMedia(files: [road, wide],
            frames: [FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 1, frameID: 1)])
        #expect(media.nearestStamp("Wide", at: 1) == nil)
        #expect(try media.frame("Wide", at: 1) == nil)
        #expect(media.issues.allSatisfy { !$0.contains("실패") })
    }
}

private final class PoolProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0
    private var peak = 0
    private var busy: Set<URL> = []
    private var collision = false

    func opened() {
        lock.lock()
        live += 1
        peak = max(peak, live)
        lock.unlock()
    }
    func closed() {
        lock.lock()
        live -= 1
        lock.unlock()
    }
    func enter(_ url: URL) {
        lock.lock()
        if !busy.insert(url).inserted { collision = true }
        lock.unlock()
    }
    func leave(_ url: URL) {
        lock.lock()
        busy.remove(url)
        lock.unlock()
    }
    var result: (peak: Int, collision: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (peak, collision)
    }
}

private final class ProbeDecoder: @unchecked Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
}

extension MediaTests {
    @Test func decoderPoolBoundsAndExclusiveLeases() {
        let probe = PoolProbe()
        let pool = MediaDecoderPool<ProbeDecoder>(limit: 4, open: { url in
            probe.opened()
            return ProbeDecoder(url)
        }, close: { _ in probe.closed() })
        DispatchQueue.concurrentPerform(iterations: 80) { i in
            let url = URL(fileURLWithPath: "/test/\(i % 8)")
            _ = try? pool.withResource(for: url) { decoder in
                probe.enter(decoder.url)
                Thread.sleep(forTimeInterval: 0.002)
                probe.leave(decoder.url)
            }
        }
        #expect(probe.result.peak <= 4)
        #expect(!probe.result.collision)
    }

    @Test func decoderPoolAllowsIndependentResourcesToOverlap() {
        let pool = MediaDecoderPool<ProbeDecoder>(limit: 2, open: { ProbeDecoder($0) }, close: { _ in })
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        for i in 0..<2 {
            DispatchQueue.global().async(group: group) {
                _ = try? pool.withResource(for: URL(fileURLWithPath: "/overlap/\(i)")) { _ in
                    entered.signal()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
        }
        let first = entered.wait(timeout: .now() + 3)
        let second = entered.wait(timeout: .now() + 3)
        release.signal()
        release.signal()
        let finished = group.wait(timeout: .now() + 5)
        #expect(first == .success)
        #expect(second == .success)
        #expect(finished == .success)
    }

    @Test func decoderPoolRecoversAfterOpenFailure() throws {
        enum Failure: Error { case expected }
        let bad = URL(fileURLWithPath: "/bad")
        let good = URL(fileURLWithPath: "/good")
        let pool = MediaDecoderPool<ProbeDecoder>(limit: 1, open: { url in
            if url == bad { throw Failure.expected }
            return ProbeDecoder(url)
        }, close: { _ in })
        do {
            _ = try pool.withResource(for: bad) { $0.url }
            Issue.record("Expected opening to fail")
        } catch Failure.expected {}
        #expect(try pool.withResource(for: good) { $0.url } == good)
    }
}

extension MediaTests {
    @Test func elementaryIndexReadsOnDemandAcrossChunkBoundaries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".hevc")
        defer { try? FileManager.default.removeItem(at: url) }
        let start: [UInt8] = [0, 0, 0, 1]
        var data = Data()
        func nal(_ bytes: [UInt8]) {
            data.append(contentsOf: start)
            data.append(contentsOf: bytes)
        }
        nal([0x40, 1, 0x80]) // VPS
        nal([0x42, 1, 0x80]) // SPS
        nal([0x44, 1, 0x80]) // PPS
        data.append(contentsOf: start)
        data.append(contentsOf: [0x26, 1, 0x80]) // IDR
        // Put the following start code across the reader's block boundary.
        data.append(Data(repeating: 0x55, count: 256 * 1024 - data.count - 2))
        for _ in 0..<100 { nal([0x02, 1, 0x80, 0x55]) }
        try data.write(to: url)
        let index = try ElementaryStreamIndex(url: url, codec: .hevc)
        #expect(index.indexedCount == 1)
        #expect(!index.isComplete)
        #expect(index.unit(0).key)
        #expect(try index.ensure(3))
        #expect(index.indexedCount == 4)
        #expect(!index.unit(3).key)
        #expect(try index.allCount() == 101)
        #expect(index.isComplete)
        #expect(try !index.ensure(101))
    }

    @Test func partialTimingAcceptsAnIncompleteLogWithoutInventingFrames() throws {
        let url = URL(fileURLWithPath: "/missing-naru-test/fcamera.hevc")
        let stamp = FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 1, frameID: 5)
        let media = try DriveMedia(files: [SourceFile(url: url, segment: 0, name: "fcamera.hevc")],
                                   frames: [stamp], partialTiming: true)
        #expect(media.nearestStamp("Road", at: 1) == stamp)
        #expect(media.nearestStamp("Road", at: 1.05) == nil)
        #expect(!media.synchronized)
        #expect(media.issues.isEmpty)
    }
}

extension MediaTests {
    @Test func transportMapsPayloadAcrossPacketsWithoutCopyingTheMovie() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ts")
        defer { try? FileManager.default.removeItem(at: url) }
        func packet(_ payload: [UInt8], first: Bool) -> Data {
            let padding = 183 - payload.count
            var bytes: [UInt8] = [0x47, first ? 0x41 : 0x01, 0x00, 0x30, UInt8(padding)]
            bytes.append(contentsOf: repeatElement(UInt8(0xff), count: padding))
            bytes.append(contentsOf: payload)
            return Data(bytes)
        }
        var data = Data()
        data.append(packet([0, 0, 1, 0xe0, 0, 0, 0x80, 0, 0, 1, 2], first: true))
        data.append(packet([3, 4], first: false))
        data.append(packet([5, 6], first: false))
        try data.write(to: url)
        let transport = try ElementaryTransport(url: url)
        #expect(try transport.nextBlock() == Data([1, 2, 3, 4, 5, 6]))
        #expect(try transport.read(1..<5) == Data([2, 3, 4, 5]))
        #expect(try transport.nextBlock().isEmpty)
    }
}

import Foundation
import Testing
@testable import Naru

struct MediaTests {
    @Test func coverageDoesNotBridgeMissingFrames() {
        let coverage = DriveMedia.intervals([0, 0.05, 0.10, 1, 1.05])
        #expect(coverage.count == 2)
        #expect(coverage[0] == 0...0.10)
        #expect(!coverage.contains { $0.contains(0.5) })
    }

    @Test func malformedVideoDoesNotCreateCoverage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fcamera.hevc")
        try Data([0, 1, 2, 3]).write(to: url)
        let media = try DriveMedia(files: [SourceFile(url: url, segment: 0, name: "fcamera.hevc")],
            frames: [FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 0, frameID: 1)])
        #expect(!media.synchronized)
        #expect(media.coverage["Road"]?.isEmpty == true)
        #expect(!media.issues.isEmpty)
        #expect(try media.frame("Road", at: 0) == nil)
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

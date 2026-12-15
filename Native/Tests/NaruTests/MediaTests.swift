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

import Testing
import Foundation
import AVFoundation
@testable import Naru

struct ExportSceneTests {
    @Test func variableMovieHoldsItsPictureWithoutConcealingCaptureGaps() async throws {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/hold.mp4")
        let source = SourceFile(url: url, segment: 0, name: "fcamera.mp4")
        let movie = try DriveMedia(files: [source], frames: [])
        #expect(movie.times.count == 12)
        #expect(movie.coverage["Road"]?.count == 1)
        #expect(!movie.synchronized)
        let held = try #require(movie.nearestStamp("Road", at: 0.15))
        let next = try #require(movie.nearestStamp("Road", at: 0.9))
        #expect(held.ordinal == 3 && next.ordinal == 4)
        #expect(movie.nearestStamp("Road", at: 0.89999) == held)
        #expect(next.displayTime(after: held.t) == 0.9)
        #expect(movie.successors(of: held, limit: 1) == [next])
        #expect(movie.nearestStamp("Road", at: 1.3) == nil)
        for (t, expected) in [(0.89, 65), (0.9, 76), (0.57, 65)] {
            let pixel = try #require(try await movie.pixelBuffer("Road", at: t))
            try #require(CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixel, 0))
            let offset = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) * 48 + 80
            #expect(abs(Int(base.load(fromByteOffset: offset, as: UInt8.self)) - expected) <= 4)
        }
        let captures = movie.times.enumerated().map { i, time in
            FrameStamp(source: "Road", segment: 0, ordinal: i, t: time, frameID: i,
                       captureNS: Int64((time * 1e9).rounded()))
        }
        let recorded = try DriveMedia(files: [source], frames: captures)
        #expect(recorded.coverage["Road"]?.count == 2)
        #expect(recorded.nearestStamp("Road", at: 0.57) == nil)
        #expect(recorded.successors(of: captures[3], limit: 1).isEmpty)
        let later = SourceFile(url: url, segment: 2, name: "fcamera.mp4")
        let separate = try DriveMedia(files: [source, later], frames: [])
        #expect(separate.coverage["Road"]?.count == 2)
        #expect(separate.nearestStamp("Road", at: 60) == nil)
        #expect(separate.nearestStamp("Road", at: 120.8)?.ordinal == 3)
    }

    @Test func studioShowsRoundedZeroWithoutLosingNegativeNumbers() {
        #expect(StudioScene.formattedNumber(-0.31, digits: 0) == "0")
        #expect(StudioScene.formattedNumber(-0.31, digits: 1) == "-0.3")
        #expect(StudioScene.formattedNumber(-0.001, digits: 2) == "0.00")
        #expect(StudioScene.formattedNumber(-0.0, digits: 4) == "0.0000")
    }

    @Test func reorderedMovieUsesPresentationPixelsAcrossSeeks() async throws {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/reordered.mp4")
        let file = SourceFile(url: url, segment: 0, name: url.lastPathComponent)
        let media = try DriveMedia(files: [file], frames: [])
        #expect(media.times == (0..<40).map { Double($0) / 20 })
        #expect(media.duration == 2)
        #expect(media.nearestStamp("Road", at: 59.0 / 30)?.ordinal == 39)
        #expect(media.nearestStamp("Road", at: 47.0 / 24)?.ordinal == 39)
        #expect(media.nearestStamp("Road", at: 2) == nil)
        let timed = try DriveMedia(files: [file], frames: [
            FrameStamp(source: "Road", segment: 0, ordinal: 0, t: 1.95, frameID: 0, captureNS: 1_950_000_000)
        ])
        #expect(timed.nearestStamp("Road", at: 59.0 / 30) == nil)
        // The source has a two-frame edit offset and reordered B pictures.
        // A timestamp-only check would miss handing the wrong pixels to the layer.
        for i in [0, 1, 3, 21, 4, 39, 0] {
            let pixel = try #require(try await media.pixelBuffer("Road", at: Double(i) / 20))
            try #require(CVPixelBufferGetPlaneCount(pixel) == 2)
            try #require(CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixel, 0))
            let offset = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) * 48 + 80
            let y = Int(base.load(fromByteOffset: offset, as: UInt8.self))
            #expect(abs(y - (32 + (i * 11) % 180)) <= 4)
        }
        for i in [0, 1, 2, 3, 38, 39] {
            let frame = try #require(try await media.frame("Road", at: Double(i) / 20))
            #expect(frame.width == 160 && frame.height == 96)
        }
        #expect(media.issues.isEmpty)
        #expect(!media.synchronized)
    }

    @Test func lastPictureIsVisibleWhenIncreasingExportRate() async throws {
        let url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/reordered.mp4")
        let input = SourceFile(url: url, segment: 0, name: url.lastPathComponent)
        let drive = try await RoutePlan([input]).snapshot(at: 0, demand: .playback)
        let item = StudioItem(name: "Road", path: "Road", kind: "카메라", width: 1920, height: 1080)
        let scene = StudioScene(items: [item], drive: drive, duration: drive.duration)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for fps in [24, 30] {
            let output = dir.appendingPathComponent("sample-\(fps).mp4")
            let settings = StudioMovieSettings(url: output, range: 0...drive.duration, fps: fps, height: 180)
            try await StudioMovieExporter.write(scene: scene, settings: settings) { _ in }
            let file = SourceFile(url: output, segment: 0, name: output.lastPathComponent)
            let result = try DriveMedia(files: [file], frames: [])
            #expect(result.times.count == 2 * fps)
            let t = Double(2 * fps - 1) / Double(fps)
            let last = try #require(try await result.frame("Road", at: t))
            let reference = try await scene.image(at: 1.95, size: CGSize(width: 320, height: 180))
            func brightness(_ frame: CGImage) throws -> Int {
                let context = try #require(CGContext(data: nil, width: 32, height: 18, bitsPerComponent: 8,
                    bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: 32, height: 18))
                let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
                return Int(bytes[5 * 32 + 8])
            }
            let expected = try brightness(reference)
            let actual = try brightness(last)
            #expect(expected > 50)
            #expect(abs(actual - expected) <= 12)
        }
    }

    @Test func fractionalBoundaryDoesNotAppendBlackFrame() {
        #expect(StudioMovieExporter.frameCount(for: 0...925.1500000000001, fps: 20) == 18_503)
        #expect(StudioMovieExporter.frameCount(for: 923.95...924.1, fps: 20) == 3)
        #expect(StudioMovieExporter.frameCount(for: 923.95...924.100000001, fps: 20) == 4)
        #expect(StudioMovieExporter.frameCount(for: 0...0.001, fps: 20) == 1)
    }

    @Test func sceneHasFixedDocumentDimensions() async throws {
        let item = StudioItem(name: "제목", path: "", kind: "텍스트")
        let scene = StudioScene(items: [item], drive: nil, duration: 2)
        let image = try await scene.image(at: 0, size: CGSize(width: 160, height: 90))
        #expect(image.width == 160)
        #expect(image.height == 90)
        #expect(scene == StudioScene(items: [item], drive: nil, duration: 2))
    }
    @Test func exportsPlayableMovie() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("test.mp4")
        let scene = StudioScene(items: [StudioItem(name: "속도", path: "carState.vEgo")], drive: nil, duration: 1)
        let settings = StudioMovieSettings(url: url, range: 0...0.5, fps: 10, height: 90)
        try await StudioMovieExporter.write(scene: scene, settings: settings) { _ in }
        #expect(FileManager.default.fileExists(atPath: url.path))
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        #expect(duration.seconds > 0)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        #expect(tracks.count == 1)
        // The file a user just made must also work as a standalone source.
        let source = SourceFile(url: url, segment: 0, name: url.lastPathComponent)
        let plan = RoutePlan([source])
        let drive = try await plan.snapshot(at: 0, demand: .playback)
        #expect(drive.media.issues.isEmpty)
        #expect(drive.media.times.count == 5)
        #expect(drive.activeRange == 0...drive.duration)
        #expect(abs(drive.duration - 0.5) < 1e-9)
        #expect(try await drive.media.pixelBuffer("Road", at: 0) != nil)
        #expect(try await drive.media.pixelBuffer("Road", at: 0.4) != nil)
    }
    @Test func invalidExportPreservesExistingDestination() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("existing.mp4")
        let original = Data("original".utf8)
        try original.write(to: url)
        let scene = StudioScene(items: [], drive: nil, duration: 1)
        let settings = StudioMovieSettings(url: url, range: 0...2, fps: 10, height: 90)
        do {
            try await StudioMovieExporter.write(scene: scene, settings: settings) { _ in }
            Issue.record("Invalid range unexpectedly exported")
        } catch {
            #expect(try Data(contentsOf: url) == original)
        }
    }
}

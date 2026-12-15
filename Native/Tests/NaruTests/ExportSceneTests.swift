import Testing
import Foundation
import AVFoundation
@testable import Naru

struct ExportSceneTests {
    @Test func sceneHasFixedDocumentDimensions() throws {
        let item = StudioItem(name: "제목", path: "", kind: "텍스트")
        let scene = StudioScene(items: [item], drive: nil, duration: 2)
        let image = try scene.image(at: 0, size: CGSize(width: 160, height: 90))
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

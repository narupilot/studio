import AVFoundation
import VideoToolbox
import Foundation

@main struct ReaderProbe {
    static func read(_ id: Int, _ name: String, _ mode: String) throws {
        let url = URL(fileURLWithPath: "Tests/NaruTests/Fixtures/\(name).mp4")
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let track = asset.tracks(withMediaType: .video).first!
        let reader = try AVAssetReader(asset: asset)
        let start = name == "hold" ? CMTime(value: 3, timescale: 20) : .zero
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        var settings: [String:Any] = [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        if mode != "cpu" { settings[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        if mode == "share" { output.alwaysCopiesSampleData = false }
        reader.add(output)
        guard reader.startReading() else { fatalError(reader.error?.localizedDescription ?? "failed to start") }
        let n = name == "hold" ? 9 : 40
        var cache: [CVPixelBuffer] = []
        for i in 0..<n {
            if i < 10 || i % 5 == 0 { print("stream \(id) requesting \(i)") }
            guard let sample = output.copyNextSampleBuffer(), let pixel = CMSampleBufferGetImageBuffer(sample) else {
                print("stream \(id) ended \(i), \(String(describing: reader.error))")
                throw CocoaError(.fileReadCorruptFile)
            }
            if mode != "discard" {
                cache.append(pixel)
                if cache.count > 8 { cache.removeFirst() }
            }
        }
        reader.cancelReading()
        print("stream \(id) finished")
    }
    static func main() async throws {
        setbuf(stdout, nil)
        let mode = CommandLine.arguments[1]
        let workers = Int(CommandLine.arguments[2])!
        print(mode, workers, "cores", ProcessInfo.processInfo.activeProcessorCount, "hardware", VTIsHardwareDecodeSupported(kCMVideoCodecType_H264), VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<workers {
                group.addTask {
                    let name = i % 3 == 2 || workers == 1 && mode == "hold" ? "hold" : "reordered"
                    if mode == "thread" {
                        try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<Void,Error>) in
                            Thread.detachNewThread {
                                continuation.resume(with:Result { try read(i,name,mode) })
                            }
                        }
                    } else {
                        try await MediaWorkers.playback.run { try read(i,name,mode) }
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}

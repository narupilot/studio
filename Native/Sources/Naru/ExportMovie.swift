import SwiftUI
import AVFoundation
import CoreVideo
import UniformTypeIdentifiers
import Darwin

enum StudioMovieCodec: String, CaseIterable, Sendable {
    case h264 = "H.264"
    case hevc = "HEVC"
    var avType: AVVideoCodecType { self == .h264 ? .h264 : .hevc }
}

enum StudioMovieQuality: String, CaseIterable, Sendable {
    case compact = "용량 절약"
    case standard = "표준"
    case high = "고화질"
    var bitsPerPixel: Double {
        switch self { case .compact: return 0.055; case .standard: return 0.11; case .high: return 0.22 }
    }
}

struct StudioMovieSettings: Sendable {
    let url: URL
    let range: ClosedRange<Double>
    let fps: Int
    let height: Int
    var codec: StudioMovieCodec = .h264
    var quality: StudioMovieQuality = .high
    var width: Int { height * 16 / 9 }
}

enum StudioMovieExporter {
    // A one-ULP difference after subtracting In/Out points must not
    // produce an extra frame. Preserve genuine fractional frame intervals.
    static func frameCount(for range: ClosedRange<Double>, fps: Int) -> Int {
        let frames = (range.upperBound - range.lowerBound) * Double(fps)
        let nearest = frames.rounded()
        let tolerance = max(frames.ulp, range.upperBound.ulp * Double(fps)) * 4
        return max(1, Int(abs(frames - nearest) <= tolerance ? nearest : ceil(frames)))
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "Naru.MovieExport", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func draw(_ scene: StudioScene, into buffer: CVPixelBuffer, time: Double, width: Int, height: Int) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw failure("영상 버퍼를 잠글 수 없습니다.") }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: address, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            throw failure("영상 그리기 버퍼를 만들 수 없습니다.")
        }
        try scene.draw(in: context, size: CGSize(width: width, height: height), time: time)
    }
    /// Writes alongside the destination and commits with an atomic rename after successful finalization.
    static func write(scene: StudioScene, settings: StudioMovieSettings, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await withTaskExecutorPreference(MediaWorkers.export, isolation: nil) {
            try await writeFile(scene: scene, settings: settings, progress: progress)
        }
    }

    private static func writeFile(scene: StudioScene, settings: StudioMovieSettings,
                                  progress: @escaping @Sendable (Double) -> Void) async throws {
        let span = settings.range.upperBound - settings.range.lowerBound
        guard settings.fps > 0, settings.height > 0, span.isFinite, span > 0,
              settings.range.lowerBound >= 0, settings.range.upperBound <= scene.duration,
              span * Double(settings.fps) < Double(Int32.max) else { throw failure("내보내기 범위가 올바르지 않습니다.") }
        try Task.checkCancellation()
        let destination = settings.url.standardizedFileURL.resolvingSymlinksInPath()
        if let drive = scene.drive, drive.sourceURLs.contains(where: {
            $0.standardizedFileURL.resolvingSymlinksInPath() == destination
        }) { throw failure("원본 파일 위치에는 저장할 수 없습니다.") }
        let scoped = settings.url.startAccessingSecurityScopedResource()
        defer { if scoped { settings.url.stopAccessingSecurityScopedResource() } }
        guard !FileManager.default.fileExists(atPath: settings.url.path) else {
            throw failure("기존 파일은 덮어쓰지 않습니다. 새 파일 이름을 선택하세요.")
        }
        let temp = settings.url.deletingLastPathComponent()
            .appendingPathComponent(".naru-\(UUID().uuidString).partial.mp4")
        defer { try? FileManager.default.removeItem(at: temp) }
        let writer = try AVAssetWriter(outputURL: temp, fileType: .mp4)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let bitrate = Int(Double(settings.width * settings.height * settings.fps) * settings.quality.bitsPerPixel *
                          (settings.codec == .hevc ? 0.7 : 1))
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: settings.codec.avType,
            AVVideoWidthKey: settings.width,
            AVVideoHeightKey: settings.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate]
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: settings.width,
            kCVPixelBufferHeightKey as String: settings.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        guard writer.canAdd(input) else { throw failure("영상 코덱 입력을 구성할 수 없습니다.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? failure("영상 인코더를 시작할 수 없습니다.") }
        writer.startSession(atSourceTime: .zero)
        let count = frameCount(for: settings.range, fps: settings.fps)
        let plan = scene.drive.map { RoutePlan($0.plan.files,dbc:$0.plan.dbcURL) }
        let demand=StreamDemand(paths:StudioScene.channels(scene.items),model:StudioScene.needsModels(scene.items),browse:false,positions:false,
                                traceSeconds:StudioScene.traceLength(scene.items))
        if let plan, let end=try await plan.extent(), settings.range.upperBound>end+0.001 {
            throw DriveFailure("출력 범위가 확인된 주행 길이를 초과합니다. 종료 시각을 확인하세요.")
        }
        var current=scene
        var loaded:ClosedRange<Double>?
        progress(0)
        for frame in 0..<count {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing { throw writer.error ?? failure("영상 인코더가 중단되었습니다.") }
                try await Task.sleep(for: .milliseconds(10))
            }
            guard let pool = adaptor.pixelBufferPool else { throw failure("영상 버퍼 풀이 없습니다.") }
            var pixel: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else {
                throw failure("영상 버퍼를 할당할 수 없습니다.")
            }
            let time = settings.range.lowerBound + Double(frame)/Double(settings.fps)
            if let plan, loaded?.contains(time) != true {
                let window=try await plan.snapshot(at:time,demand:demand,neighbors:true)
                current=StudioScene(items:scene.items,drive:window,duration:scene.duration,mount:scene.mount)
                if let active=window.activeRange,active.contains(time) {loaded=active}
                else if !window.hasLogs {loaded=time...max(time,floor(time/60)*60+60-0.000001)}
                else {loaded=time...max(time,min(time+0.5,window.media.times.first(where:{$0>time}) ?? time+0.5))}
            }
            // The async job may process many thousands of frames before its
            // executor drains Objective-C temporaries from file reads and CI.
            // Keep only the pixel buffer retained by AVAssetWriter across frames.
            try autoreleasepool {
                try draw(current, into: pixel, time: time, width: settings.width, height: settings.height)
                guard adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(frame), timescale: Int32(settings.fps))) else {
                    throw writer.error ?? failure("영상 프레임을 기록하지 못했습니다.")
                }
            }
            if frame % max(1, settings.fps/4) == 0 { progress(Double(frame)/Double(count)) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: Int32(settings.fps)))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting { continuation.resume() }
        }
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? failure("영상 파일 마무리에 실패했습니다.") }
        let result = temp.withUnsafeFileSystemRepresentation { from in
            settings.url.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { return Int32(-1) }
                return renamex_np(from, to, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else { throw failure("대상 파일이 이미 있거나 저장 위치에 쓸 수 없습니다. 새 위치를 선택하세요.") }
        progress(1)
    }
}

struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: StudioModel
    let clock: RouteClock
    let submit: (String, @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> Void) -> Void
    @State private var start = 0.0
    @State private var end = 0.0
    @State private var fps = 20
    @State private var height = 1080
    @State private var codec = StudioMovieCodec.h264
    @State private var quality = StudioMovieQuality.high
    @State private var initialized = false
    @State private var issue: String?

    private var valid: Bool {
        start.isFinite && end.isFinite && start >= 0 && end <= clock.duration && end > start
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("영상 내보내기", systemImage: "film").font(.title2.weight(.semibold))
            Text("미리보기와 동일한 장면을 MP4 파일로 저장합니다.").font(.callout).foregroundStyle(.secondary)
            Form {
                Picker("해상도", selection: $height) {
                    Text("1920 × 1080").tag(1080)
                    Text("1280 × 720").tag(720)
                }
                Picker("프레임률", selection: $fps) {
                    ForEach([10, 20, 24, 30], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("코덱", selection: $codec) {
                    ForEach(StudioMovieCodec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("화질", selection: $quality) {
                    ForEach(StudioMovieQuality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                LabeledContent("컨테이너", value: "MP4")
                TextField("시작 (초)", value: $start, format: .number.precision(.fractionLength(0...3)))
                TextField("끝 (초)", value: $end, format: .number.precision(.fractionLength(0...3)))
            }
            if model.items.contains(where:{$0.visible && $0.activeOverlay != nil}) {
                Text("촬영 시각, 모델 또는 장착 보정을 확인할 수 없는 프레임은 카메라 오버레이 없이 저장합니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if !valid { Text("주행 길이 안에서 시작과 끝 시간을 지정하세요.").foregroundStyle(.orange).font(.caption) }
            if let issue { Text(issue).foregroundStyle(.red).font(.caption) }
            HStack {
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장 위치 선택…") { chooseDestination() }
                    .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(24).frame(width: 430)
        .onAppear {
            if !initialized {
                start = clock.output.lowerBound; end = clock.output.upperBound; initialized = true
            }
        }
    }
    private func chooseDestination() {
        guard valid else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "Naru 영상.mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let target = url.standardizedFileURL.resolvingSymlinksInPath()
        if clock.drive?.sourceURLs.contains(where: { $0.standardizedFileURL.resolvingSymlinksInPath() == target }) == true {
            issue = "원본 파일 위치에는 저장할 수 없습니다."
            return
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            issue = "기존 파일은 덮어쓰지 않습니다. 새 파일 이름을 선택하세요."
            return
        }
        let scene = StudioScene(items: model.items, drive: clock.drive, duration: clock.duration, mount:clock.mount.adjustment)
        let settings = StudioMovieSettings(url: url, range: start...end, fps: fps, height: height, codec: codec, quality: quality)
        submit(url.lastPathComponent) { progress in
            try await StudioMovieExporter.write(scene:scene,settings:settings,progress:progress)
        }
        dismiss()
    }
}

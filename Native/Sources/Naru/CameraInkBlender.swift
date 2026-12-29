import CoreGraphics
import CoreVideo
import Metal

/// Composites a top-left, premultiplied sRGB RGBA8 ink image into an NV12
/// camera frame. The source surface is never written. GPU work completes before
/// the returned surface is made available to its consumer.
final class CameraInkBlender: @unchecked Sendable {
    private struct GPU {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let cache: CVMetalTextureCache
        let pipeline: MTLComputePipelineState
    }
    private struct Pool {
        let width: Int
        let height: Int
        let format: OSType
        let value: CVPixelBufferPool
    }
    private let lock = NSLock()
    private var gpu: GPU?
    private var pool: Pool?
    private var inkTexture: MTLTexture?

    init() {}

    private func prepareGPU() throws -> GPU {
        if let gpu { return gpu }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw DriveFailure("Metal을 사용할 수 없습니다.")
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw DriveFailure("카메라 텍스처 캐시를 만들 수 없습니다.")
        }
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        guard let function = library.makeFunction(name: "blendCameraInk") else {
            throw DriveFailure("카메라 합성 셰이더를 만들 수 없습니다.")
        }
        let result = GPU(device: device, queue: queue, cache: cache,
                         pipeline: try device.makeComputePipelineState(function: function))
        gpu = result
        return result
    }

    private func destination(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        if pool?.width != width || pool?.height != height || pool?.format != format {
            let settings: [String: Any] = [
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            var value: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(nil, nil, settings as CFDictionary, &value) == kCVReturnSuccess,
                  let value else { throw DriveFailure("카메라 합성 버퍼 풀을 만들 수 없습니다.") }
            pool = Pool(width: width, height: height, format: format, value: value)
        }
        guard let pool else { throw DriveFailure("카메라 합성 버퍼가 없습니다.") }
        // Four scheduled frames, current image, renderer handoff and seek.
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 9] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool.value, limit, &buffer) == kCVReturnSuccess,
              let buffer else { throw DriveFailure("카메라 합성 버퍼가 사용 중입니다.") }
        return buffer
    }

    func composite(_ buffer: CVPixelBuffer, overlay: CGImage) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard width == overlay.width, height == overlay.height, width > 0, height > 0,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              CVPixelBufferGetPlaneCount(buffer) == 2,
              format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetWidthOfPlane(buffer, 0) == width,
              CVPixelBufferGetHeightOfPlane(buffer, 0) == height,
              CVPixelBufferGetWidthOfPlane(buffer, 1) == width / 2,
              CVPixelBufferGetHeightOfPlane(buffer, 1) == height / 2 else {
            throw DriveFailure("카메라와 오버레이 크기 또는 픽셀 형식이 맞지 않습니다.")
        }
        let expected = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue |
                                    CGBitmapInfo.byteOrder32Big.rawValue)
        guard overlay.bitsPerComponent == 8, overlay.bitsPerPixel == 32,
              overlay.bitmapInfo.intersection([.byteOrderMask, CGBitmapInfo(rawValue: 0x1f)]) == expected,
              overlay.colorSpace?.name == CGColorSpace.sRGB,
              let data = overlay.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
              overlay.bytesPerRow >= width * 4, CFDataGetLength(data) >= overlay.bytesPerRow * height else {
            throw DriveFailure("오버레이는 premultiplied sRGB RGBA8 이미지여야 합니다.")
        }
        let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        guard matrix == nil || is601 || matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) else {
            throw DriveFailure("지원하지 않는 카메라 색상 행렬입니다.")
        }

        try Task.checkCancellation()
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        let gpu = try prepareGPU()
        let output = try destination(width: width, height: height, format: format)
        func texture(_ surface: CVPixelBuffer, _ plane: Int, _ pixelFormat: MTLPixelFormat,
                     _ usage: MTLTextureUsage) throws -> (CVMetalTexture, MTLTexture) {
            var link: CVMetalTexture?
            let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
            let status = CVMetalTextureCacheCreateTextureFromImage(nil, gpu.cache, surface, attributes, pixelFormat,
                CVPixelBufferGetWidthOfPlane(surface, plane), CVPixelBufferGetHeightOfPlane(surface, plane), plane, &link)
            guard status == kCVReturnSuccess, let link, let texture = CVMetalTextureGetTexture(link) else {
                throw DriveFailure("카메라 평면을 Metal에서 열 수 없습니다. (\(status))")
            }
            return (link, texture)
        }
        let sy = try texture(buffer, 0, .r8Unorm, .shaderRead)
        let sc = try texture(buffer, 1, .rg8Unorm, .shaderRead)
        let dy = try texture(output, 0, .r8Unorm, .shaderWrite)
        let dc = try texture(output, 1, .rg8Unorm, .shaderWrite)
        if inkTexture?.width != width || inkTexture?.height != height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            desc.usage = .shaderRead
            inkTexture = gpu.device.makeTexture(descriptor: desc)
        }
        guard let ink = inkTexture, let command = gpu.queue.makeCommandBuffer(),
              let encoder = command.makeComputeCommandEncoder() else {
            throw DriveFailure("카메라 합성을 위한 GPU 메모리가 부족합니다.")
        }
        withExtendedLifetime(data) {
            ink.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: overlay.bytesPerRow)
        }
        var flags = SIMD2<UInt32>(format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 1 : 0, is601 ? 1 : 0)
        encoder.setComputePipelineState(gpu.pipeline)
        encoder.setTexture(sy.1, index: 0); encoder.setTexture(sc.1, index: 1)
        encoder.setTexture(ink, index: 2); encoder.setTexture(dy.1, index: 3); encoder.setTexture(dc.1, index: 4)
        encoder.setBytes(&flags, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 0)
        let x = gpu.pipeline.threadExecutionWidth
        let y = min(8, gpu.pipeline.maxTotalThreadsPerThreadgroup / x)
        encoder.dispatchThreads(MTLSize(width: width / 2, height: height / 2, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: x, height: y, depth: 1))
        encoder.endEncoding()
        withExtendedLifetime((sy, sc, dy, dc, ink, buffer, output)) {
            command.commit()
            command.waitUntilCompleted()
        }
        guard command.status == .completed else {
            throw DriveFailure(command.error?.localizedDescription ?? "카메라 합성에 실패했습니다.")
        }
        CVBufferRemoveAllAttachments(output)
        CVBufferPropagateAttachments(buffer, output)
        return output
    }

    // One thread owns a 2x2 luma block and its shared chroma sample. Keeping
    // untouched samples as their original UNORM values preserves their bytes.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void blendCameraInk(texture2d<float, access::read> sy [[texture(0)]],
                               texture2d<float, access::read> sc [[texture(1)]],
                               texture2d<float, access::read> ink [[texture(2)]],
                               texture2d<float, access::write> dy [[texture(3)]],
                               texture2d<float, access::write> dc [[texture(4)]],
                               constant uint2& flags [[buffer(0)]],
                               uint2 block [[thread_position_in_grid]]) {
        if (block.x >= sc.get_width() || block.y >= sc.get_height()) return;
        bool full = flags.x != 0;
        bool rec601 = flags.y != 0;
        float kr = rec601 ? .299f : .2126f;
        float kb = rec601 ? .114f : .0722f;
        float kg = 1.0f - kr - kb;
        float yOffset = full ? 0.0f : 16.0f / 255.0f;
        float yScale = full ? 1.0f : 255.0f / 219.0f;
        float cScale = full ? 1.0f : 255.0f / 224.0f;
        float center = 128.0f / 255.0f;
        float2 sourceC = sc.read(block).rg;
        float2 c = (sourceC - center) * cScale;
        float2 sumDelta = 0.0f;
        bool painted = false;
        for (uint j = 0; j < 2; ++j) for (uint i = 0; i < 2; ++i) {
            uint2 p = block * 2 + uint2(i,j);
            float sourceY = sy.read(p).r;
            float4 over = ink.read(p);
            if (over.a == 0.0f) {
                dy.write(float4(sourceY, 0, 0, 1), p);
                continue;
            }
            painted = true;
            float l = (sourceY - yOffset) * yScale;
            float3 rgb = saturate(float3(l + 2.0f*(1.0f-kr)*c.y,
                l - 2.0f*kb*(1.0f-kb)/kg*c.x - 2.0f*kr*(1.0f-kr)/kg*c.y,
                l + 2.0f*(1.0f-kb)*c.x));
            float3 mixed = saturate(over.rgb + rgb * (1.0f - over.a));
            float outY = dot(mixed, float3(kr, kg, kb));
            float2 outC = float2((mixed.b - outY)/(2.0f*(1.0f-kb)),
                                 (mixed.r - outY)/(2.0f*(1.0f-kr)));
            sumDelta += outC / cScale + center - sourceC;
            dy.write(float4(saturate(outY / yScale + yOffset), 0, 0, 1), p);
        }
        float2 resultC = painted ? saturate(sourceC + sumDelta * .25f) : sourceC;
        dc.write(float4(resultC, 0, 1), block);
    }
    """
}

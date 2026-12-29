import CoreGraphics
import CoreVideo
import Metal
import simd

/// One inverse lookup per output pixel. Decode surfaces stay in their original
/// NV12 IOSurfaces. The command owns the input textures until completion.
final class GroundRenderer: @unchecked Sendable {
    struct Input {
        let buffer: CVPixelBuffer
        let lens: RoadLens
    }
    private struct Planes {
        let y, uv: CVMetalTexture
        let yTexture, uvTexture: MTLTexture
        let projection: simd_float3x3
        let color: SIMD4<Float>
    }
    private struct Parameters {
        var road, wide: simd_float3x3
        var roadColor, wideColor: SIMD4<Float>
        var extent: SIMD4<Float>
        var roadStart: Float
    }
    static let shared = Result { try GroundRenderer() }
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache

    private init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw DriveFailure("Metal을 사용할 수 없습니다.")
        }
        self.device=device; self.queue=queue
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&cache) == kCVReturnSuccess, let cache else {
            throw DriveFailure("카메라 텍스처를 준비할 수 없습니다.")
        }
        self.cache=cache
        let library=try device.makeLibrary(source: Self.shader, options:nil)
        guard let kernel=library.makeFunction(name:"roadPlane") else { throw DriveFailure("도로 투영을 준비할 수 없습니다.") }
        pipeline=try device.makeComputePipelineState(function:kernel)
    }

    private func planes(_ input: Input) throws -> Planes {
        let buffer=input.buffer
        guard input.lens.accepts(width:CVPixelBufferGetWidth(buffer), height:CVPixelBufferGetHeight(buffer)) else {
            throw DriveFailure("센서와 영상 해상도가 다릅니다.")
        }
        let format=CVPixelBufferGetPixelFormatType(buffer)
        guard CVPixelBufferGetPlaneCount(buffer)==2,
              format==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format==kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            throw DriveFailure("지원하지 않는 카메라 픽셀 형식입니다.")
        }
        func map(_ plane:Int,_ format:MTLPixelFormat) throws -> (CVMetalTexture,MTLTexture) {
            var link: CVMetalTexture?
            let code=CVMetalTextureCacheCreateTextureFromImage(nil,cache,buffer,nil,format,
                CVPixelBufferGetWidthOfPlane(buffer,plane),CVPixelBufferGetHeightOfPlane(buffer,plane),plane,&link)
            guard code==kCVReturnSuccess, let link, let value=CVMetalTextureGetTexture(link) else {
                throw DriveFailure("원본 픽셀을 Metal에서 열 수 없습니다. (\(code))")
            }
            return (link,value)
        }
        let y=try map(0,.r8Unorm),uv=try map(1,.rg8Unorm)
        let matrix=CVBufferCopyAttachment(buffer,kCVImageBufferYCbCrMatrixKey,nil) as? String
        let full = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let rec601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let m = input.lens.projection
        let projection = simd_float3x3(columns:(SIMD3<Float>(m[0]), SIMD3<Float>(m[1]), SIMD3<Float>(m[2])))
        return Planes(y:y.0,uv:uv.0,yTexture:y.1,uvTexture:uv.1,projection:projection,
                      color: SIMD4(full ? 0:16/255, full ? 1:255/219, full ? 1:255/224,rec601 ? 1:0))
    }

    struct Output {
        let image: CGImage
        let source: RoadSource
    }

    func draw(road: Input?, wide: Input?, plane: RoadPlane, roadStart:Double=0) throws -> Output {
        try Task.checkCancellation()
        var failures = [String]()
        func resolve(_ input:Input?) -> Planes? {
            guard let input else {return nil}
            do {return try planes(input)}
            catch {failures.append(error.localizedDescription);return nil}
        }
        let a=resolve(road), b=resolve(wide)
        guard let first = a ?? b, let second = b ?? a else {
            throw DriveFailure(failures.first ?? "현재 시각의 보정된 전방 영상이 없습니다.")
        }
        guard plane.size.width.isFinite,plane.size.height.isFinite,
              (1...2048).contains(plane.size.width),(1...2048).contains(plane.size.height),
              plane.distance.isFinite, plane.distance > 0, (0...10).contains(roadStart) else { throw DriveFailure("버드아이 크기가 잘못되었습니다.") }
        let width=Int(plane.size.width),height=Int(plane.size.height), length=width*height*4
        guard let buffer=device.makeBuffer(length:length,options:.storageModeShared),
              let command=queue.makeCommandBuffer(),let encoder=command.makeComputeCommandEncoder() else {
            throw DriveFailure("도로 투영을 위한 GPU 메모리가 부족합니다.")
        }
        var params=Parameters(road:first.projection,wide:second.projection,
                              roadColor:first.color,wideColor:second.color,
                              extent:SIMD4(Float(width),Float(height),Float(plane.distance),a == nil ? 2 : b == nil ? 1 : 3),
                              roadStart:Float(roadStart))
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(first.yTexture,index:0); encoder.setTexture(first.uvTexture,index:1)
        encoder.setTexture(second.yTexture,index:2); encoder.setTexture(second.uvTexture,index:3)
        encoder.setBytes(&params,length:MemoryLayout<Parameters>.stride,index:0)
        encoder.setBuffer(buffer,offset:0,index:1)
        let x=pipeline.threadExecutionWidth, y=min(8,pipeline.maxTotalThreadsPerThreadgroup/x)
        encoder.dispatchThreads(MTLSize(width:width,height:height,depth:1),threadsPerThreadgroup:MTLSize(width:x,height:y,depth:1))
        encoder.endEncoding()
        withExtendedLifetime((road,wide,first,second)) {
            command.commit()
            command.waitUntilCompleted()
        }
        try Task.checkCancellation()
        guard command.status == .completed else {
            throw DriveFailure(command.error?.localizedDescription ?? "도로 투영 실패")
        }
        // Share the finished buffer with Core Graphics, without a readback copy.
        let owner=Unmanaged.passRetained(buffer as AnyObject).toOpaque()
        guard let provider=CGDataProvider(dataInfo:owner,data:buffer.contents(),size:length,releaseData:{ info,_,_ in
            if let info { Unmanaged<AnyObject>.fromOpaque(info).release() }
        }) else {
            Unmanaged<AnyObject>.fromOpaque(owner).release()
            throw DriveFailure("도로 영상을 열 수 없습니다.")
        }
        guard let image=CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,
            space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),provider:provider,
            decode:nil,shouldInterpolate:true,intent:.defaultIntent) else { throw DriveFailure("도로 영상 생성 실패") }
        return Output(image:image,source:a == nil ? .wide : b == nil ? .road : .blend)
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params { float3x3 road, wide; float4 roadColor, wideColor, extent; float roadStart; };
    float4 camera(texture2d<float> y, texture2d<float> uv, float3 p, float4 spec) {
        if (p.z <= 0.0f) return 0.0f;
        float2 q = p.xy / p.z;
        float2 edge = min(q, 1.0f-q);
        if (min(edge.x, edge.y) <= 0.0f) return 0.0f;
        constexpr sampler sampleAt(coord::normalized, address::clamp_to_edge, filter::linear);
        float l = (y.sample(sampleAt,q).r - spec.x) * spec.y;
        float2 c = (uv.sample(sampleAt,q).rg - 128.0f/255.0f) * spec.z;
        float3 rgb = spec.w > .5f ?
            float3(l+1.402f*c.y, l-.344136f*c.x-.714136f*c.y, l+1.772f*c.x) :
            float3(l+1.5748f*c.y, l-.187324f*c.x-.468124f*c.y, l+1.8556f*c.x);
        return float4(saturate(rgb),min(edge.x,edge.y));
    }
    kernel void roadPlane(texture2d<float> y0 [[texture(0)]], texture2d<float> uv0 [[texture(1)]],
                          texture2d<float> y1 [[texture(2)]], texture2d<float> uv1 [[texture(3)]],
                          constant Params& p [[buffer(0)]], device uchar4* out [[buffer(1)]],
                          uint2 i [[thread_position_in_grid]]) {
        float2 wh=p.extent.xy;
        float metre=p.extent.z / wh.y;
        float3 ground=float3((wh.y-i.y-.5f)*metre,(i.x+.5f-.5f*wh.x)*metre,1.0f);
        float4 a=p.extent.w==2.0f ? float4(0) : camera(y0,uv0,p.road*ground,p.roadColor);
        float4 b=p.extent.w==1.0f ? float4(0) : camera(y1,uv1,p.wide*ground,p.wideColor);
        float4 pixel=0.0f;
        if (a.w>0.0f || b.w>0.0f) {
            // Preserve detail in the centre and feather only the boundary.
            float weight = b.w<=0.0f ? 1.0f : smoothstep(0.0f,.09f,a.w);
            pixel=float4(mix(b.rgb,a.rgb,weight),1.0f);
            if (p.roadStart>0) pixel*=smoothstep(p.roadStart,p.roadStart+1.25f,ground.x);
        }
        out[uint(wh.x)*i.y+i.x]=uchar4(pixel*255.0f+.5f);
    }
    """
}

import CoreGraphics
import CoreVideo
import Foundation
import Metal
import Testing
@testable import Naru

struct CameraInkBlenderTests {
    private func frame(_ format: OSType) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let surfaceStatus = CVPixelBufferCreate(nil, 8, 8, format, attributes as CFDictionary, &buffer)
        if surfaceStatus != kCVReturnSuccess {
            // Validation tests also run on hosts without an IOSurface service.
            try #require(CVPixelBufferCreate(nil, 8, 8, format, nil, &buffer) == kCVReturnSuccess)
        }
        let result = try #require(buffer)
        CVBufferSetAttachment(result, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try #require(CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(result, []) }
        for plane in 0..<2 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(result, plane))
            let stride = CVPixelBufferGetBytesPerRowOfPlane(result, plane)
            let height = CVPixelBufferGetHeightOfPlane(result, plane)
            for row in 0..<height {
                memset(base.advanced(by: row * stride), plane == 0 ? 100 : 128, stride)
            }
        }
        return result
    }

    private func overlay(width: Int = 8, height: Int = 8, painted: Bool) throws -> CGImage {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        if painted {
            // Opaque red at the top left and half-alpha green at bottom right.
            for y in 0..<2 {
                for x in 0..<2 {
                    let p = (y * width + x) * 4
                    data[p] = 255
                    data[p + 3] = 255
                }
            }
            for y in (height - 2)..<height {
                for x in (width - 2)..<width {
                    let p = (y * width + x) * 4
                    data[p + 1] = 128
                    data[p + 3] = 128
                }
            }
        }
        let provider = try #require(CGDataProvider(data: Data(data) as CFData))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: space, bitmapInfo: info,
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func sample(_ buffer: CVPixelBuffer, plane: Int, x: Int, y: Int) throws -> UInt8 {
        try #require(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
        return base.load(fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) + x, as: UInt8.self)
    }

    @Test func transparentAndPaintedNV12() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let blender = CameraInkBlender()
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
            let source = try frame(format)
            let clear = try blender.composite(source, overlay: overlay(painted: false))
            #expect(CVPixelBufferGetPixelFormatType(clear) == format)
            for plane in 0..<2 {
                let size = plane == 0 ? 8 : 4
                for y in 0..<size {
                    for x in 0..<8 {
                        #expect(try sample(clear, plane: plane, x: x, y: y) == sample(source, plane: plane, x: x, y: y))
                    }
                }
            }
            let result = try blender.composite(source, overlay: overlay(painted: true))
            #expect(try sample(result, plane: 0, x: 0, y: 0) < sample(result, plane: 0, x: 7, y: 7))
            #expect(try sample(result, plane: 1, x: 1, y: 0) > 220)
            #expect(try sample(result, plane: 1, x: 0, y: 0) < 110)
            #expect(try sample(result, plane: 1, x: 6, y: 3) < 128)
            #expect(try sample(result, plane: 0, x: 4, y: 3) == 100)
            #expect(try sample(result, plane: 1, x: 4, y: 1) == 128)
            #expect(try sample(source, plane: 0, x: 0, y: 0) == 100)
            #expect(try sample(source, plane: 1, x: 1, y: 0) == 128)
            #expect(CVBufferCopyAttachment(result, kCVImageBufferYCbCrMatrixKey, nil) as? String ==
                    (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String))
        }
    }

    @Test func rejectsMismatchedDimensionsBeforeUsingGPU() throws {
        let source = try frame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let image = try overlay(width: 6, height: 8, painted: false)
        #expect(throws: DriveFailure.self) { try CameraInkBlender().composite(source, overlay: image) }
    }
}

import CoreMedia
import CoreVideo
import Foundation
import simd

@main
enum VideoColorTests {
    static func main() throws {
        testColorTags()
        try testReferenceHDR()
        testYUVMatrix()
    }

    static func testColorTags() {
        let pq = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_TransferFunction: pq,
            kCMFormatDescriptionExtension_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        var format: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_AV1, width: 3840, height: 2160,
            extensions: extensions as CFDictionary, formatDescriptionOut: &format
        ) == noErr)
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(
            nil, 64, 64, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, nil, &buffer
        ) == kCVReturnSuccess)
        let frame = buffer!
        let hdr = VideoColorInfo(isPQ: true, primariesType: 1, matrixType: 1)
        let sdr = VideoColorInfo(isPQ: false, primariesType: 0, matrixType: 0)
        func resolve() -> VideoColorInfo {
            resolveVideoColor(frame, format: format, hdr10Bit: true)
        }
        func attach(_ key: CFString, _ value: CFString) {
            CVBufferSetAttachment(frame, key, value, .shouldPropagate)
        }

        // A 10-bit surface alone does not establish HDR. An AV1 sequence header can.
        precondition(resolveVideoColor(frame, format: nil, hdr10Bit: true) == sdr)
        precondition(resolve() == hdr)
        attach(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
        precondition(resolve() == VideoColorInfo(isPQ: false, primariesType: 1, matrixType: 1))
        attach(kCVImageBufferTransferFunctionKey, pq)
        precondition(resolve() == hdr)
        precondition(resolveVideoColor(frame, format: nil, hdr10Bit: true) == hdr)

        // Even when only one attachment changes, keep the other fields independent.
        attach(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2)
        precondition(resolve() == VideoColorInfo(isPQ: true, primariesType: 0, matrixType: 1))
        attach(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        precondition(resolve() == VideoColorInfo(isPQ: true, primariesType: 0, matrixType: 0))
        attach(kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2)
        precondition(resolve() == sdr)
        attach(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_SMPTE_C)
        attach(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        precondition(resolve() == VideoColorInfo(isPQ: false, primariesType: 2, matrixType: 2))
        attach(kCVImageBufferTransferFunctionKey, pq)
        attach(kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020)
        attach(kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        precondition(resolveVideoColor(frame, format: nil, hdr10Bit: true) == hdr)
        print("PASS AV1 HDR10 format fallback, partial frame tags and explicit SDR overrides")
    }

    static func testYUVMatrix() {
        let coefficients: [(Float, Float)] = [(1.5748, 1.8556), (1.4746, 1.8814), (1.402, 1.772)]
        for (index, pair) in coefficients.enumerated() {
            for ten in [false, true] {
                for full in [false, true] {
                    let (matrix, offset) = buildYUVMatrix(
                        matrixType: UInt32(index), isFullRange: full, is10Bit: ten
                    )
                    let black: Float = full ? 0 : (ten ? 64 : 16)
                    let white: Float = full ? (ten ? 1023 : 255) : (ten ? 940 : 235)
                    let center: Float = ten ? 512 : 128
                    let span: Float = full ? white : (ten ? 896 : 224)
                    func decode(_ y: Float, _ cb: Float, _ cr: Float) -> SIMD3<Float> {
                        let code = SIMD3<Float>(y, cb, cr)
                        let sample = ten ? (code * 64) / 65535 : code / 255
                        return matrix * (sample - offset)
                    }
                    for step in 0...16 {
                        let t = Float(step) / 16
                        let y = black + (white - black) * t
                        let gray = decode(y, center, center)
                        precondition(simd_length(gray - SIMD3(repeating: t)) < 0.00001)
                        let chroma = center + (t - 0.5) * span
                        let red = decode(y, center, chroma).x
                        let blue = decode(y, chroma, center).z
                        precondition(abs(red - (t + pair.0 * (t - 0.5))) < 0.00001)
                        precondition(abs(blue - (t + pair.1 * (t - 0.5))) < 0.00001)
                    }
                    if ten && !full && index == 1 {
                        let rgb = decode(502, 512, 790)
                        precondition(simd_length(rgb - SIMD3(0.957521, 0.322728, 0.5)) < 0.00001)
                    }
                }
            }
        }
        print("PASS 8/10-bit BT.601, BT.709 and BT.2020 gray and chroma ramps, full and video range")
    }
}

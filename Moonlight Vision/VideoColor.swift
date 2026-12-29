import CoreMedia
import CoreVideo
import Foundation
import simd

struct VideoColorInfo: Equatable {
    let isPQ: Bool
    let primariesType: UInt32 // 0 = BT.709, 1 = BT.2020, 2 = SMPTE-C
    let matrixType: UInt32    // 0 = BT.709, 1 = BT.2020, 2 = BT.601
}

/// VideoToolbox may propagate only some stream tags onto a decoded frame.
/// Resolve each field independently. Primaries and matrix do not specify the transfer function.
func resolveVideoColor(_ frame: CVImageBuffer, format: CMFormatDescription?, hdr10Bit: Bool) -> VideoColorInfo {
    func tag(_ key: CFString, _ extensionKey: CFString) -> CFString? {
        if let value = CVBufferCopyAttachment(frame, key, nil), CFGetTypeID(value) == CFStringGetTypeID() {
            return (value as! CFString)
        }
        guard let format,
              let value = CMFormatDescriptionGetExtension(format, extensionKey: extensionKey),
              CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
        return (value as! CFString)
    }

    let transfer = tag(kCVImageBufferTransferFunctionKey, kCMFormatDescriptionExtension_TransferFunction)
    let primaries = tag(kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries)
    let matrix = tag(kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix)
    let isPQ = transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
    let fallback: UInt32 = hdr10Bit && isPQ ? 1 : 0

    let primariesType: UInt32
    switch primaries {
    case kCVImageBufferColorPrimaries_ITU_R_2020: primariesType = 1
    case kCVImageBufferColorPrimaries_SMPTE_C: primariesType = 2
    case nil: primariesType = fallback
    default: primariesType = 0
    }
    let matrixType: UInt32
    switch matrix {
    case kCVImageBufferYCbCrMatrix_ITU_R_2020: matrixType = 1
    case kCVImageBufferYCbCrMatrix_ITU_R_601_4: matrixType = 2
    case nil: matrixType = fallback
    default: matrixType = 0
    }
    return VideoColorInfo(isPQ: isPQ, primariesType: primariesType, matrixType: matrixType)
}

/// Converts Metal's normalized Y′CbCr texture samples to nonlinear R′G′B′.
/// Scale the two chroma columns independently of the luma range.
func buildYUVMatrix(matrixType: UInt32, isFullRange: Bool, is10Bit: Bool) -> (simd_float3x3, simd_float3) {
    // P010 stores each 10-bit code in the high bits of an R16/RG16Unorm texel.
    let sampleScale: Float = is10Bit ? 65535.0 / 64.0 : 255
    let fullSpan: Float = is10Bit ? 1023 : 255
    let black: Float = isFullRange ? 0 : (is10Bit ? 64 : 16)
    let center: Float = is10Bit ? 512 : 128
    let ySpan: Float = isFullRange ? fullSpan : (is10Bit ? 876 : 219)
    let cSpan: Float = isFullRange ? fullSpan : (is10Bit ? 896 : 224)
    let yScale = sampleScale / ySpan
    let cScale = sampleScale / cSpan

    let kr: Float
    let kb: Float
    switch matrixType {
    case 1: (kr, kb) = (0.2627, 0.0593)  // BT.2020 non-constant luminance
    case 2: (kr, kb) = (0.2990, 0.1140)  // BT.601
    default: (kr, kb) = (0.2126, 0.0722) // BT.709
    }
    let kg = 1 - kr - kb
    let red = 2 * (1 - kr) * cScale
    let blue = 2 * (1 - kb) * cScale
    let matrix = simd_float3x3(columns: (
        simd_float3(repeating: yScale),
        simd_float3(0, -kb * blue / kg, blue),
        simd_float3(red, -kr * red / kg, 0)
    ))
    return (matrix, simd_float3(black, center, center) / sampleScale)
}

// MARK: - HDR uniforms shared by the drawable renderer and Metal regression tests

struct HDRParams {
    var boost: Float
    var contrast: Float
    var saturation: Float
    var brightness: Float
    var pqExposure: Float  // PQ-only exposure trim; 1.0 = neutral
    var mode: Int32
    /// Matches FullHDRParams.hdrGradeFlags in Shaders.metal.
    static let reference: UInt32 = 1
    static let linearEDR: UInt32 = 2
    static let protectHighlights: UInt32 = 4
    var hdrGradeFlags: UInt32 = 0
}

struct ColorEnhancementUniforms {
    var saturation: Float
    var contrast: Float
    var warmth: Float
    var padding1: Float
}

// Must match ShaderHDRParams in Shaders.metal exactly (field order + alignment).
// Metal float3x3 is stored as 3 × float4 columns (48 bytes); float3 is 16 bytes (padded).
struct ShaderHDRParams {
    var isPQ:           UInt32         // 1 = PQ/HDR path, 0 = SDR / extended
    var primariesType: UInt32         // 0=709/P3, 1=2020, 2=SMPTE-C (gamut selector)
    var extendedScene: UInt32        // 1 = Moonlight HDR + non-PQ (matches `Shaders.metal` ShaderHDRParams.extendedScene)
    var reserved0:      UInt32 = 0
    var edrHeadroom:    Float          // Tone map ceiling (2.0 on visionOS)
    var pad:            Float = 0
    var alignPad:       SIMD2<Float> = .zero
    /// Sunshine maxCLL / maxFALL (nits); 0 = omit CLL-driven shoulder (see `Shaders.metal` hdrUchimuraShoulderP).
    var maxContentNits: Float = 0
    var maxFrameAvgNits: Float = 0
    var padHdrMeta:     SIMD2<Float> = .zero
    var yuvMatrix:      simd_float3x3  // Precomputed YUV→RGB matrix (CPU-selected)
    var yuvOffset:      simd_float3    // Subtract before matrix multiply
}

// Must match FullHDRParams in Shaders.metal exactly.
struct ShaderFullHDRParams {
    var boost:       Float
    var contrast:    Float
    var saturation:  Float
    var brightness:  Float
    var pqExposure:  Float
    var mode:        Int32
    var hdrGradeFlags: UInt32
}

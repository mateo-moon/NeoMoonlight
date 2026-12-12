import simd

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

import simd

@main
enum VideoColorTests {
    static func main() {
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

import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// A local PQ signal, generated once per comparison and supplied to either
/// renderer in place of the decoded frame. No PC, encoder or network involved.
enum HDRTestChart {
    static let width = 1280
    static let height = 720
    static let shadows: [Double] = [0, 0.1, 0.5, 1, 2, 5, 10, 20]
    static let highlights: [Double] = [80, 100, 150, 203, 300, 400, 600, 1000]

    /// ST 2084 neutral signal, video range (64–940), left aligned in P010.
    static func luma(_ nits: Double) -> UInt16 {
        let p = pow(nits / 10_000, 2610.0 / 16384)
        let pq = pow((3424.0 / 4096 + 2413.0 / 128 * p) / (1 + 2392.0 / 128 * p), 2523.0 / 32)
        return UInt16((64 + 876 * pq).rounded()) << 6
    }

    static func make() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let yPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvPlane = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
        let y = yPlane.assumingMemoryBound(to: UInt16.self)
        let uv = uvPlane.assumingMemoryBound(to: UInt16.self)
        y.update(repeating: luma(0.01), count: yStride * height)
        uv.update(repeating: 512 << 6, count: uvStride * height / 2)

        // Keep the bottom clear for the floating controls. Draw labels into a
        // mask so system font rasterization can't alter the test signal.
        guard let mask = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                   bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        func label(_ text: String, center: Int, baseline: Int, size: CGFloat) {
            let font = CTFontCreateWithName("HelveticaNeue-Medium" as CFString, size, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorFromContextAttributeName as String): true
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            let length = CTLineGetTypographicBounds(line, nil, nil, nil)
            mask.setFillColor(gray: 1, alpha: 1)
            mask.textPosition = CGPoint(x: Double(center) - length / 2, y: Double(height - baseline))
            CTLineDraw(line, mask)
        }
        label("HDR10    /    PQ    /    SOURCE NITS", center: width / 2, baseline: 52, size: 23)
        for (row, values) in [shadows, highlights].enumerated() {
            let top = 84 + 154 * row
            for (column, nits) in values.enumerated() {
                let left = 60 + column * 146
                let value = luma(nits)
                for py in top..<(top + 94) {
                    (y + py * yStride + left).update(repeating: value, count: 138)
                }
                let text = nits > 0 && nits < 1 ? String(nits) : String(Int(nits))
                label(text, center: left + 69, baseline: top + 126, size: 24)
            }
        }
        guard let data = mask.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let ink = luma(80)
        for py in 0..<height {
            for px in 0..<width where data[py * mask.bytesPerRow + px] >= 100 {
                y[py * yStride + px] = ink
            }
        }
        return buffer
    }
}

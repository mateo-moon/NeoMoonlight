import CoreVideo
import Foundation
import Metal

/// 4K HDR10 frame with a bright center and distinct red, green, blue and white edges.
func glowTestFrame(black: Bool = false) -> CVPixelBuffer {
    let w = 3840, h = 2160
    let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                 kCVPixelBufferMetalCompatibilityKey: true]
    var image: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                      attrs as CFDictionary, &image) == kCVReturnSuccess)
    let frame = image!
    precondition(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt16.self)
    let uv = CVPixelBufferGetBaseAddressOfPlane(frame, 1)!.assumingMemoryBound(to: UInt16.self)
    let ys = CVPixelBufferGetBytesPerRowOfPlane(frame, 0) / 2
    let uvs = CVPixelBufferGetBytesPerRowOfPlane(frame, 1) / 2
    for row in stride(from: 0, to: h, by: 2) {
        for col in stride(from: 0, to: w, by: 2) {
            let code: SIMD3<UInt16>
            if black { code = [64, 512, 512] }
            else if col < w / 8 { code = [407, 460, 606] }
            else if col > 7 * w / 8 { code = [523, 445, 471] }
            else if row < h / 8 { code = [345, 632, 509] }
            else if row > 7 * h / 8 { code = [723, 512, 512] }
            else { code = [940, 512, 512] }
            let offset = row * ys + col
            for i in 0...1 {
                y[offset + i] = code.x << 6
                y[offset + i + ys] = code.x << 6
            }
            uv[(row / 2) * uvs + col] = code.y << 6
            uv[(row / 2) * uvs + col + 1] = code.z << 6
        }
    }
    return frame
}

func testVideoGlow() throws {
    var gate = GlowCadence()
    precondition(gate.admit(at: 0, thermal: .nominal))
    precondition(!gate.admit(at: 0.049, thermal: .nominal))
    precondition(gate.admit(at: 0.051, thermal: .fair))
    precondition(!gate.admit(at: 0.15, thermal: .fair))
    precondition(gate.admit(at: 0.152, thermal: .serious))
    precondition(!gate.admit(at: 0.35, thermal: .serious))
    precondition(!gate.admit(at: 0.36, thermal: .critical))
    precondition(gate.admit(at: 1, thermal: .nominal))
    print("PASS Reactive update limits and thermal throttling")

    guard let device = MTLCreateSystemDefaultDevice() else {
        print("SKIP GPU glow checks (Metal unavailable)")
        return
    }
    let source = try String(contentsOfFile: "Moonlight Vision/Shaders.metal", encoding: .utf8)
    let library = try device.makeLibrary(source: source, options: nil)
    let gpu = VideoGlowGPU(library: library)!
    let w = VideoGlowGPU.width, h = VideoGlowGPU.height
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead, .shaderWrite]
    desc.storageMode = .shared
    let target = device.makeTexture(descriptor: desc)!
    let signal = VideoColorInfo(isPQ: true, primariesType: 1, matrixType: 1)
    let pattern = glowTestFrame(), black = glowTestFrame(black: true)
    var now: Double = 0
    func render(_ input: CVPixelBuffer, _ reach: Float, step: Double = 0.05) throws -> Double {
        now += step
        let command = gpu.encode(input, color: signal, scale: reach, at: now, into: target)!
        command.commit()
        command.waitUntilCompleted()
        if let error = command.error { throw error }
        return (command.gpuEndTime - command.gpuStartTime) * 1000
    }
    func pixel(_ u: Float, _ v: Float) -> SIMD4<Float> {
        var value = SIMD4<Float16>.zero
        let region = MTLRegionMake2D(Int(Float(w)*u), Int(Float(h)*v), 1, 1)
        target.getBytes(&value, bytesPerRow: 8, from: region, mipmapLevel: 0)
        return SIMD4<Float>(value)
    }
    for reach in Reactive1ChromosphereReach.haloScales {
        _ = try render(pattern, reach)
        let edge = (1 - 1 / reach) * 0.45
        let left = pixel(edge, 0.5), right = pixel(1 - edge, 0.5)
        let top = pixel(0.5, edge), bottom = pixel(0.5, 1 - edge)
        precondition(left.x > 1 && left.y < 0.15 && left.z < 0.15)
        precondition(right.y > 1 && right.x < 0.35 && right.z < 0.35)
        precondition(top.z > 1 && top.x < 0.15 && top.y < 0.15)
        precondition(bottom.x > 1 && bottom.x < 1.66 && abs(bottom.x - bottom.z) < 0.01)
        precondition(pixel(0.5, 0.5) == .zero && pixel(0, 0.5) == .zero)
    }
    _ = try render(black, 1.55)
    let fading = pixel(0.16, 0.5)
    precondition(fading.x > 0.1 && fading.x < 1)
    _ = try render(black, 1.55, step: 0.5)
    precondition(pixel(0.16, 0.5).x == 0)
    print("PASS 4K P010 glow, four edge colors and reach levels, transparent center, smoothing and pause")
    if ProcessInfo.processInfo.environment["NEO_GLOW_BENCHMARK"] == "1" {
        let times = try (0..<120).map { i in try render(i.isMultiple(of: 2) ? pattern : black, 2.08) }.sorted()
        print(String(format: "GPU lighting passes only (%@), median %.3f ms, p95 %.3f ms",
                     device.name, times[60], times[113]))
    }
}

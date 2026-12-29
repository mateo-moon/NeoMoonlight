import Foundation
import Metal
import simd

/// Render 10-bit video-range samples through the curved screen's actual shader pair.
func testReferenceHDR() throws {
    guard let device = MTLCreateSystemDefaultDevice() else {
        print("SKIP Reference HDR shader test (Metal unavailable)")
        return
    }

    // Expected linear P3 values computed independently from the quantized Y′CbCr
    // codes using BT.2020 NCL, ST 2084, 203-nit white and XYZ D65.
    let patches: [(code: SIMD3<UInt16>, expected: SIMD3<Float>)] = [
        ([491, 512, 512], [0.400464, 0.400464, 0.400464]),
        ([520, 507, 515], [0.599815, 0.550387, 0.501633]),
        ([525, 411, 526], [0.806195, 0.648488, 0.049423]),
        ([544, 408, 526], [0.992724, 0.805600, 0.059247]),
        ([345, 632, 509], [0.010015, 0.039980, 0.941466]),
        ([407, 460, 606], [0.938280, 0.040787, 0.040476]),
        ([523, 445, 471], [0.147073, 0.882166, 0.119446]),
        ([556, 380, 556], [1.997586, 0.754791, 0.030123])
    ]
    // Increasing PQ levels for neutral whites (0–1500 nits), yellow UI
    // (80–1000 nits) and warm lights (250–1000 nits). Each ramp is independent.
    let ramps: [[SIMD3<UInt16>]] = [
        [64, 490, 545, 562, 571, 573, 580, 592, 609, 618, 636, 657, 674, 701, 723, 761]
            .map { SIMD3<UInt16>($0, 512, 512) },
        [
            [470, 424, 521], [524, 418, 521], [541, 416, 521], [550, 415, 521],
            [552, 415, 521], [570, 414, 522], [587, 412, 522], [614, 410, 522],
            [634, 409, 522], [652, 408, 522], [679, 407, 522], [700, 406, 522]
        ],
        [[562, 482, 524], [605, 481, 524], [643, 481, 524], [691, 480, 524]]
    ]
    let codes = patches.map(\.code) + ramps.flatMap { $0 }
    let source = try String(contentsOfFile: "Moonlight Vision/Shaders.metal", encoding: .utf8)
    let library = try device.makeLibrary(source: source, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "copyVertexShader")
    descriptor.fragmentFunction = library.makeFunction(name: "copyFragmentShaderHDR_HDRUnified")
    descriptor.colorAttachments[0].pixelFormat = .rgba16Float
    let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    let queue = device.makeCommandQueue()!

    // Use one pixel per patch in both planes to avoid mixing adjacent chroma samples.
    let region = MTLRegionMake2D(0, 0, codes.count, 1)
    func texture(_ format: MTLPixelFormat, _ usage: MTLTextureUsage) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format, width: codes.count, height: 1, mipmapped: false
        )
        desc.storageMode = .shared
        desc.usage = usage
        return device.makeTexture(descriptor: desc)!
    }
    let y = texture(.r16Unorm, .shaderRead)
    let uv = texture(.rg16Unorm, .shaderRead)
    let luma = codes.map { $0.x << 6 }
    let chroma = codes.flatMap { [$0.y << 6, $0.z << 6] }
    y.replace(region: region, mipmapLevel: 0, withBytes: luma, bytesPerRow: codes.count * 2)
    uv.replace(region: region, mipmapLevel: 0, withBytes: chroma, bytesPerRow: codes.count * 4)
    let (matrix, offset) = buildYUVMatrix(matrixType: 1, isFullRange: false, is10Bit: true)
    var frame = ShaderHDRParams(
        isPQ: 1, primariesType: 1, extendedScene: 0, edrHeadroom: 2, yuvMatrix: matrix, yuvOffset: offset
    )

    func render(saturation: Float, flags: UInt32) throws -> [SIMD4<Float16>] {
        var hdr = ShaderFullHDRParams(
            boost: 1, contrast: 1, saturation: saturation, brightness: 0, pqExposure: 1,
            mode: 1, hdrGradeFlags: flags
        )
        var enhancement = ColorEnhancementUniforms(saturation: saturation, contrast: 1, warmth: 0, padding1: 0)
        let output = texture(.rgba16Float, .renderTarget)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].storeAction = .store
        let buffer = queue.makeCommandBuffer()!
        let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)!
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(y, index: 0)
        encoder.setFragmentTexture(uv, index: 1)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<ShaderHDRParams>.stride, index: 0)
        encoder.setFragmentBytes(&hdr, length: MemoryLayout<ShaderFullHDRParams>.stride, index: 1)
        encoder.setFragmentBytes(&enhancement, length: MemoryLayout<ColorEnhancementUniforms>.stride, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { throw error }
        var pixels = [SIMD4<Float16>](repeating: .zero, count: codes.count)
        output.getBytes(&pixels, bytesPerRow: codes.count * 8, from: region, mipmapLevel: 0)
        return pixels
    }

    let linearFlags = HDRParams.reference | HDRParams.linearEDR
    let reference = try render(saturation: 1, flags: linearFlags)
    let vivid = try render(saturation: 1.4, flags: linearFlags)
    precondition(reference == vivid, "Saturation adjustments leaked into Reference HDR")
    for (pixel, patch) in zip(reference, patches) {
        let rgb = SIMD3<Float>(Float(pixel.x), Float(pixel.y), Float(pixel.z))
        precondition(simd_reduce_max(abs(rgb - patch.expected)) < 0.003,
                     "HDR10 \(patch.code) rendered as \(rgb), expected \(patch.expected)")
    }
    print("PASS Reference HDR PQ to linear Display P3, EDR highlights and saturation bypass")

    let protectedFlags = linearFlags | HDRParams.protectHighlights
    let protected = try render(saturation: 1, flags: protectedFlags)
    let protectedVivid = try render(saturation: 1.4, flags: protectedFlags)
    precondition(protected == protectedVivid)
    func rgb(_ pixel: SIMD4<Float16>) -> SIMD3<Float> {
        SIMD3<Float>(Float(pixel.x), Float(pixel.y), Float(pixel.z))
    }
    var index = patches.count
    for ramp in ramps {
        var previousPeak: Float = -1
        for code in ramp {
            let before = rgb(reference[index])
            let after = rgb(protected[index])
            let peak = simd_reduce_max(before)
            let mapped = simd_reduce_max(after)
            precondition(mapped > previousPeak && mapped <= frame.edrHeadroom, "Clipped ramp at \(code)")
            if peak <= 1 {
                precondition(before == after, "Changed a color below reference white at \(code)")
            } else {
                precondition(mapped > 1 && mapped <= peak)
                precondition(simd_reduce_max(abs(before / peak - after / mapped)) < 0.002,
                             "Shifted highlight hue at \(code)")
            }
            previousPeak = mapped
            index += 1
        }
    }
    let flat = try render(saturation: 1, flags: HDRParams.reference)
    let flatWithFlag = try render(saturation: 1, flags: HDRParams.reference | HDRParams.protectHighlights)
    precondition(flat == flatWithFlag, "Highlight protection affected the non-curved path")
    print("PASS Curved highlight protection, neutral, yellow and warm ramps, unchanged flat mode")
}

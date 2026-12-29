import CoreVideo
import Foundation
import Metal
import QuartzCore
import RealityKit

/// Separate from the display clock. Skip lighting work under thermal pressure.
struct GlowCadence {
    private var nextUpdate: TimeInterval = 0

    mutating func admit(at now: TimeInterval, thermal: @autoclosure () -> ProcessInfo.ThermalState) -> Bool {
        guard now >= nextUpdate else { return false }
        switch thermal() {
        case .nominal: nextUpdate = now + 1.0 / 20
        case .fair: nextUpdate = now + 1.0 / 10
        case .serious: nextUpdate = now + 1.0 / 5
        default:
            nextUpdate = now + 0.5
            return false
        }
        return true
    }
}

/// Only created for the Reactive preset on Apple Video. The decoder never
/// waits for lighting, even if the shell is offscreen or its queue is full.
// The texture stays on the main actor, the GPU state on worker, and the slot
// serializes cadence checks across concurrent VideoToolbox callbacks.
final class AppleVideoGlow: @unchecked Sendable {
    @MainActor let texture: TextureResource
    private let drawables: TextureResource.DrawableQueue
    private let worker = DispatchQueue(label: "NeoMoonlight.video-glow", qos: .utility)
    // One permit covers the entire job, including the GPU completion handler.
    private let slot = DispatchSemaphore(value: 0)
    private var cadence = GlowCadence()
    private var gpu: VideoGlowGPU?

    @MainActor init?() {
        let w = VideoGlowGPU.width, h = VideoGlowGPU.height
        guard let queue = try? TextureResource.DrawableQueue(.init(
            pixelFormat: .rgba16Float, width: w, height: h,
            usage: [.shaderRead, .shaderWrite, .renderTarget], mipmapsMode: .none
        )), let texture = try? TextureResource(
            dimensions: .dimensions(width: w, height: h), format: .raw(pixelFormat: .rgba16Float),
            contents: .init(mipmapLevels: [.mip(data: Data(count: w * h * 8), bytesPerRow: w * 8)])
        ) else { return nil }
        queue.allowsNextDrawableTimeout = true
        texture.replace(withDrawables: queue)
        self.drawables = queue
        self.texture = texture
        worker.async { [weak self] in
            guard let self, let library = MTLCreateSystemDefaultDevice()?.makeDefaultLibrary(),
                  let gpu = VideoGlowGPU(library: library) else { return }
            self.gpu = gpu
            self.slot.signal()
        }
    }

    func offer(_ image: CVPixelBuffer, color: VideoColorInfo, scale: Float) {
        guard slot.wait(timeout: .now()) == .success else { return }
        let now = CACurrentMediaTime()
        guard cadence.admit(at: now, thermal: ProcessInfo.processInfo.thermalState) else {
            slot.signal()
            return
        }
        worker.async { [weak self] in
            guard let self else { return }
            guard let drawable = try? self.drawables.nextDrawable(),
                  let buffer = self.gpu?.encode(image, color: color, scale: scale, at: now, into: drawable.texture)
            else {
                self.slot.signal()
                return
            }
            buffer.addCompletedHandler { [slot = self.slot] finished in
                if finished.status == .completed { drawable.present() }
                slot.signal()
            }
            buffer.commit()
        }
    }
}

/// Reads the two decoded planes in place. The only history is four short
/// color strips, independent of resolution. Calls are serialized by the slot.
final class VideoGlowGPU {
    static let width = 192, height = 108
    private let queue: MTLCommandQueue
    private let cache: CVMetalTextureCache
    private let sample: MTLComputePipelineState
    private let paint: MTLComputePipelineState
    private var previous: MTLTexture
    private var current: MTLTexture
    private var lastTime: TimeInterval?

    init?(library: MTLLibrary) {
        let device = library.device
        let strips = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: 96, height: 4, mipmapped: false
        )
        strips.storageMode = .private
        strips.usage = [.shaderRead, .shaderWrite]
        var cache: CVMetalTextureCache?
        guard let queue = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache,
              let sample = library.makeFunction(name: "sampleVideoEdges"),
              let paint = library.makeFunction(name: "paintVideoGlow"),
              let sampleState = try? device.makeComputePipelineState(function: sample),
              let paintState = try? device.makeComputePipelineState(function: paint),
              let a = device.makeTexture(descriptor: strips), let b = device.makeTexture(descriptor: strips)
        else { return nil }
        self.queue = queue
        self.cache = cache
        self.sample = sampleState
        self.paint = paintState
        previous = a
        current = b
    }

    private func plane(_ image: CVPixelBuffer, _ index: Int, _ format: MTLPixelFormat) -> CVMetalTexture? {
        var view: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, image, nil, format, CVPixelBufferGetWidthOfPlane(image, index),
            CVPixelBufferGetHeightOfPlane(image, index), index, &view
        ) == kCVReturnSuccess else { return nil }
        return view
    }

    func encode(_ image: CVPixelBuffer, color: VideoColorInfo, scale: Float,
                at time: TimeInterval, into target: MTLTexture) -> MTLCommandBuffer? {
        let tenBit: Bool, full: Bool
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: (tenBit, full) = (true, false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: (tenBit, full) = (true, true)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: (tenBit, full) = (false, false)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: (tenBit, full) = (false, true)
        default: return nil
        }
        guard let y = plane(image, 0, tenBit ? .r16Unorm : .r8Unorm),
              let uv = plane(image, 1, tenBit ? .rg16Unorm : .rg8Unorm),
              let luma = CVMetalTextureGetTexture(y), let chroma = CVMetalTextureGetTexture(uv),
              let buffer = queue.makeCommandBuffer(), let read = buffer.makeComputeCommandEncoder()
        else { return nil }
        buffer.label = "Apple Video · Reactive"
        let (matrix, offset) = buildYUVMatrix(matrixType: color.matrixType, isFullRange: full, is10Bit: tenBit)
        var params = ShaderHDRParams(isPQ: color.isPQ ? 1 : 0, primariesType: color.primariesType,
                                     extendedScene: 0, edrHeadroom: 1, yuvMatrix: matrix, yuvOffset: offset)
        // Smooth changes over ~65 ms. Start clean after a pause.
        let elapsed = lastTime.map { time - $0 } ?? 1
        var response: Float = elapsed >= 0.35 ? 1 : 1 - exp(-Float(elapsed) / 0.065)
        read.setComputePipelineState(sample)
        read.setTexture(luma, index: 0)
        read.setTexture(chroma, index: 1)
        read.setTexture(previous, index: 2)
        read.setTexture(current, index: 3)
        read.setBytes(&params, length: MemoryLayout<ShaderHDRParams>.stride, index: 0)
        read.setBytes(&response, length: MemoryLayout<Float>.size, index: 1)
        read.dispatchThreads(.init(width: current.width, height: current.height, depth: 1),
                             threadsPerThreadgroup: .init(width: 32, height: 1, depth: 1))
        read.endEncoding()

        guard let draw = buffer.makeComputeCommandEncoder() else { return nil }
        var reach = scale
        draw.setComputePipelineState(paint)
        draw.setTexture(current, index: 0)
        draw.setTexture(target, index: 1)
        draw.setBytes(&reach, length: MemoryLayout<Float>.size, index: 0)
        draw.dispatchThreads(.init(width: target.width, height: target.height, depth: 1),
                             threadsPerThreadgroup: .init(width: 8, height: 8, depth: 1))
        draw.endEncoding()
        swap(&previous, &current)
        lastTime = time
        buffer.addCompletedHandler { _ in
            withExtendedLifetime((image, y, uv)) {}
        }
        return buffer
    }
}

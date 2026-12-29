//
//  DrawableVideoDecoder.swift
//  Moonlight
//
//  Created by tht7 on 30/12/2024. Updated 12/09/2025 by NeoVector X
//  Copyright © 2025 Moonlight Game Streaming Project. All rights reserved.
//

import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Metal
import MetalKit
import QuartzCore
import RealityKit
import SwiftUI
import UIKit
import VideoToolbox
import CoreFoundation
import simd

// Add these constants after your existing constants
let kCVPixelBufferYCbCrMatrixKey = "YCbCrMatrix" as CFString
let kCVPixelBufferColorPrimariesKey = "ColorPrimaries" as CFString
let kCVPixelBufferTransferFunctionKey = "TransferFunction" as CFString

/// ChromaHalo / Chromosphere: halo drawable / RealityKit texture size is full frame `>> mipShift`.
/// Rim pass samples **mip 0**; a **separable 13-tap blur** on the halo buffer spreads that into a smooth wash (GPU-heavy, quality-first).
enum ChromaHaloDownsample {
    /// `1` → half resolution per axis (vs stream). Pairs with separable blur for Hue-like gradients.
    static let mipShift: Int = 1
}

private let chromaHaloSourceMipLevel = 0

/// Multiplies halo texel step in separable blur (wider bleed ≈ Ambilight wall wash).
private let chromaHaloAmbilightBlurSpread: Float = 1.45

/// Buffer 0 for TestFlight SDR fragments (`copyFragmentShaderHDR_EDR` / `_HEVC_EDR`) — matches `LegacySDRFrameParams` in Shaders.metal.
private struct LegacySDRFrameParams {
    var presetIndex: UInt32 = 0
    var isPQ: UInt32
    var isBT2020Matrix: UInt32
    var isBT2020Primaries: UInt32
}

/// Buffer 1 for legacy SDR fragments — matches `LegacySDRFullParams` in Shaders.metal (no pqExposure).
private struct LegacySDRFullParams {
    var boost: Float
    var contrast: Float
    var saturation: Float
    var brightness: Float
    var mode: Int32
}

// MARK: - VideoDecoderRenderer

@objc
class DrawableVideoDecoder: NSObject, AnyVideoDecoderRenderer {
    // MARK: - Properties

    private var callbacks: ConnectionCallbacks
    private var streamAspectRatio: Float

    let callbackToRender: @MainActor (TextureResource.DrawableQueue, TextureResource.DrawableQueue?, (Int, Int)?) -> Void
    private var hdrSettingsProvider: (() -> HDRParams)? = nil
    private let hdrVideoRoute: HDRVideoRoute?

    /// Format and frame info
    private var videoFormat: Int32 = 0
    private var frameRate: Int32 = 0
    private var videoWidth: Int = 0
    private var videoHeight: Int = 0

    private var metalFormat: MTLPixelFormat
    private var decodingFormat: OSType

    /// If true, we'll do pacing logic in displayLink
    private var framePacing: Bool = false

    /// Store parameter set data for H.264 / HEVC
    private var parameterSetBuffers: [NSData] = []

    // HDR mode notifications, keyframes and decoded frames arrive on different queues.
    private let formatLock = NSLock()
    private var hdrTags = HDRStreamTags()
    private let input = VideoFramePump()
    private let videoSession = VideoDecodeSession()
    private let progressLock = NSLock()
    private var progress = VideoProgress()
    private var metrics = VideoMeasurements()
    private var stallWatchdogSource: DispatchSourceTimer?
    private let guestStream: Bool
    private let onFirstOutput: (@MainActor (DrawableVideoDecoder) -> Void)?
    private let outputLock = NSLock()
    private let resourceLock = NSLock()
    private var metalReady = false
    @MainActor private var configured = false

    var resolution: (Int, Int) { (videoWidth, videoHeight) }

    /// Display link for pacing decode submissions
    private var displayLink: CADisplayLink?

    private var outTexture: MTLTexture?
    private var region = MTLRegionMake2D(0, 0, 1000, 1000)
    var textureCache: CVMetalTextureCache?
    var drawableQueue: TextureResource.DrawableQueue?

    // Limits GPU command buffer depth to 3 in-flight frames.
    // Prevents memory pressure and watchdog kills when the decoder runs faster than the GPU.
    private let inflightSemaphore = DispatchSemaphore(value: 3)

    lazy var mtlDevice: MTLDevice = {
        guard let device = MTLCreateSystemDefaultDevice() else {
            fatalError()
        }
        return device
    }()

    private lazy var commandQueue: MTLCommandQueue? = mtlDevice.makeCommandQueue()

    private var imagePlaneVertexBuffer: MTLBuffer?

    private var hdrEnabled: Bool

    private var enhancementsProvider: (() -> (Float, Float, Float))? = nil

    private var copyPipelineState: MTLRenderPipelineState?
    private var copyPipelineFormat: MTLPixelFormat?
    private var copyPipelineStateYUV: MTLRenderPipelineState?
    private var lastCopyFragment: String?

    // ChromaHalo: downsampled drawable queue for the edge bloom layer
    var chromaHaloQueue: TextureResource.DrawableQueue?
    private var chromaHaloRimPipelineState: MTLRenderPipelineState?
    private var chromaHaloBlurHPipelineState: MTLRenderPipelineState?
    private var chromaHaloBlurVPipelineState: MTLRenderPipelineState?
    /// Ping-pong scratch: rim → A, horizontal blur → B, vertical blur (+ temporal) → drawable.
    private var chromaHaloScratchA: MTLTexture?
    private var chromaHaloScratchB: MTLTexture?
    private var prevChromaHaloTexture: MTLTexture?

    private var loggedMetalFormat = false

    private static let ambientEngine: AmbientLightEngine? = AmbientLightEngine()

    // Flag to control whether we spawn the ambient analysis task (zone colors for dome modes)
    var isReactiveDimmingEnabled: Bool = false
    // ChromaHalo intensity for edge bloom (0.0 = off, 1.0 = normal)
    var chromaHaloIntensity: Float = 0.0
    // ChromaHalo scale (how much larger than video the halo mesh is)
    /// Geometric margin for bloom vs display — keep equal to `_CurvedDisplayStreamView.chromosphereDiameterScale`.
    var chromaHaloScale: Float = 1.55
    /// Reactive 2: wider rim + stronger emission in `chromaHaloRimFragment`.
    var chromaHaloCoronaMode: UInt32 = 0

    // MARK: - Initialization

    init(
        texture _: TextureResource,
        callbacks: ConnectionCallbacks,
        aspectRatio: Float,
        useFramePacing: Bool,
        enableHDR: Bool = false,
        hdrVideoRoute: HDRVideoRoute? = nil,
        hdrSettingsProvider: (() -> HDRParams)? = nil,
        enhancementsProvider: (() -> (Float, Float, Float))? = nil,
        guestStream: Bool = false,
        onFirstOutput: (@MainActor (DrawableVideoDecoder) -> Void)? = nil,
        callbackToRender: @MainActor @escaping (TextureResource.DrawableQueue, TextureResource.DrawableQueue?, (Int, Int)?) -> Void
    ) {
        metalFormat = enableHDR ? .rgba16Float : .bgra8Unorm_srgb

        // Format setup based on HDR
        decodingFormat = enableHDR ?
            kCVPixelFormatType_64RGBAHalf :
            kCVPixelFormatType_Lossless_32BGRA

        self.callbacks = callbacks
        streamAspectRatio = aspectRatio
        framePacing = useFramePacing
        hdrEnabled = enableHDR
        self.hdrVideoRoute = enableHDR ? hdrVideoRoute : nil
        self.hdrSettingsProvider = hdrSettingsProvider
        self.enhancementsProvider = enhancementsProvider
        self.callbackToRender = callbackToRender

        self.guestStream = guestStream
        self.onFirstOutput = onFirstOutput
        super.init()
    }

    private func decoded(status: OSStatus, flags: VTDecodeInfoFlags, image: CVImageBuffer?,
                         time: CMTime, format: CMFormatDescription, started: TimeInterval) {
        guard input.active else { return }
        let now = CACurrentMediaTime()
        guard status == noErr else {
            progressLock.withLock {
                metrics.errors += 1
                progress.failed()
            }
            return
        }
        guard let image, !flags.contains(.frameDropped) else {
            progressLock.withLock { metrics.empty += 1 }
            return
        }
        progressLock.withLock {
            progress.decoded()
            metrics.decoded += 1
            metrics.decode.append((now - started) * 1000)
        }

        // Do not block VideoToolbox callbacks or race the Metal pipeline cache.
        guard outputLock.try() else {
            progressLock.withLock { metrics.busy += 1 }
            return
        }
        defer { outputLock.unlock() }
        guard inflightSemaphore.wait(timeout: .now()) == .success else {
            progressLock.withLock { metrics.backpressure += 1 }
            return
        }
        autoreleasepool {
            renderFrame(imageBuffer: image, time: time, formatDesc: format, decodedAt: now)
        }
    }

    private func renderFrame(imageBuffer source: CVImageBuffer, time: CMTime,
                             formatDesc: CMFormatDescription, decodedAt: TimeInterval) {
        var hdrMetadata = SS_HDR_METADATA()
        if hdrEnabled { _ = LiGetHdrMetadata(&hdrMetadata) }
        let liveTenBit = pixelFormatIs10Bit(CVPixelBufferGetPixelFormatType(source))
        let liveColor = resolveVideoColor(source, format: formatDesc, hdr10Bit: hdrEnabled && liveTenBit)
        let selection = hdrVideoRoute?.receive(HDRStreamSignal(
            color: liveColor, tenBit: liveTenBit,
            displayPeak: hdrMetadata.maxDisplayLuminance > 0 ? hdrMetadata.maxDisplayLuminance : nil
        ))
        let imageBuffer = selection?.chart ?? source
        // The local chart is already tagged. Never inherit the game's HDR metadata on it.
        let usingChart = selection?.chart != nil
        let apple = selection?.video
        progressLock.withLock {
            metrics.renderer = apple == nil ? "Neo" : "Apple Video"
            if metrics.pixelFormat == "–" {
                let code = CVPixelBufferGetPixelFormatType(source)
                metrics.pixelFormat = code == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    ? "P010" : String(format: "%08X", code)
            }
        }
        if let video = apple {
            defer { inflightSemaphore.signal() }
            switch video.submit(imageBuffer, source: usingChart ? nil : formatDesc, time: time) {
            case .accepted:
                noteOutput(decodedAt: decodedAt)
                if !usingChart, let selection {
                    selection.glow?.offer(source, color: liveColor, scale: selection.glowScale)
                }
            case .busy: progressLock.withLock { metrics.busy += 1 }
            case .backpressure: progressLock.withLock { metrics.backpressure += 1 }
            case .failed: progressLock.withLock { metrics.failedOutput += 1 }
            }
            return
        }

        guard resourceLock.withLock({ metalReady }) else {
            inflightSemaphore.signal()
            progressLock.withLock { metrics.backpressure += 1 }
            DispatchQueue.main.async { [weak self] in self?.prepareMetalIfNeeded() }
            return
        }
        guard
            let commandBuffer = commandQueue?.makeCommandBuffer(),
            let textureCache  = textureCache
        else {
            progressLock.withLock { metrics.failedOutput += 1 }
            inflightSemaphore.signal()
            return
        }

        commandBuffer.addCompletedHandler { [weak self] _ in
            self?.inflightSemaphore.signal()
        }

        let pf         = CVPixelBufferGetPixelFormatType(imageBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(imageBuffer)

        let is10Bit = pixelFormatIs10Bit(pf) ? UInt32(1) : 0
        let color = usingChart ? resolveVideoColor(imageBuffer, format: nil, hdr10Bit: true) : liveColor
        let isPQ = color.isPQ
        let primariesType = color.primariesType
        let matrixType = color.matrixType
        let isFullRange = pixelFormatIsFullRange(pf) ? UInt32(1) : 0

        // --- Texture Format Selection ---
        // When HDR is off, use the same CV→Metal mapping as pre–HDR-overhaul builds (and as
        // MetalVideoDecoderRenderer): 10-bit SDR stays on r16/rg16 (or packed YCbCr), not r8/rg8.
        var isBiPlanar  = false
        var yFormat:    MTLPixelFormat = .invalid
        var cbcrFormat: MTLPixelFormat = .invalid

        if planeCount >= 2 {
            let srcMetalFormats = CVMetalHelpers.getTextureTypesForFormat(pf)
            if srcMetalFormats.count > 0 { yFormat = srcMetalFormats[0] }
            if srcMetalFormats.count > 1 { cbcrFormat = srcMetalFormats[1] }
            isBiPlanar = (cbcrFormat != .invalid)

            if hdrEnabled {
                yFormat = .r16Unorm
                cbcrFormat = .rg16Unorm
                isBiPlanar = true
            }
        }

        if !loggedMetalFormat {
            loggedMetalFormat = true
            let fmtStr = CVMetalHelpers.coreVideoPixelFormatToStr[pf] ?? "\(pf)"
            let tfDesc: String = {
                guard let tfAny = CMFormatDescriptionGetExtension(formatDesc, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
                else { return "-" }
                if let s = tfAny as? String { return s }
                if CFGetTypeID(tfAny) == CFStringGetTypeID() { return (tfAny as! CFString) as String }
                return "-"
            }()
            let cllLog = hdrEnabled ? " maxCLL=\(hdrMetadata.maxContentLightLevel) maxFALL=\(hdrMetadata.maxFrameAverageLightLevel)" : ""
            print("[DrawableVideoDecoder] PF=\(fmtStr), planes=\(planeCount), hdr=\(hdrEnabled), isPQ=\(isPQ), tfDesc=\(tfDesc), fullRange=\(isFullRange==1), 10bit=\(is10Bit==1), matrix=\(matrixType), primaries=\(primariesType)\(cllLog)")
        }

        guard let drawable = try? drawableQueue?.nextDrawable() else {
            progressLock.withLock { metrics.backpressure += 1 }
            commandBuffer.commit()
            return
        }

        // SDR uses default TestFlight entry points; HDR uses separate Metal symbols (never shares SDR shader body).
        let fragment: String = {
            if hdrEnabled {
                return isBiPlanar ? "copyFragmentShaderHDR_HDRUnified" : "copyFragmentShaderHEVC_HDRUnified"
            }
            return isBiPlanar ? "copyFragmentShaderHDR_EDR" : "copyFragmentShaderHEVC_EDR"
        }()

        if isBiPlanar {
            if copyPipelineStateYUV == nil || lastCopyFragment != fragment {
                copyPipelineStateYUV = buildCopyPipeline(fragment: fragment)
                lastCopyFragment = fragment
                guard copyPipelineStateYUV != nil else {
                    print("DrawableVideoDecoder: Failed to build YUV pipeline")
                    progressLock.withLock { metrics.failedOutput += 1 }
                    commandBuffer.commit()
                    return
                }
            }
        } else {
            if copyPipelineState == nil || lastCopyFragment != fragment {
                copyPipelineState = buildCopyPipeline(fragment: fragment)
                lastCopyFragment = fragment
                guard copyPipelineState != nil else {
                    print("DrawableVideoDecoder: Failed to build single-plane pipeline")
                    progressLock.withLock { metrics.failedOutput += 1 }
                    commandBuffer.commit()
                    return
                }
            }
        }

        let renderPassDescriptor = MTLRenderPassDescriptor()
        renderPassDescriptor.colorAttachments[0].texture    = drawable.texture
        renderPassDescriptor.colorAttachments[0].loadAction  = .clear
        renderPassDescriptor.colorAttachments[0].storeAction = .store

        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            progressLock.withLock { metrics.failedOutput += 1 }
            commandBuffer.commit()
            return
        }

        if isBiPlanar {
            let w0 = CVPixelBufferGetWidthOfPlane(imageBuffer, 0)
            let h0 = CVPixelBufferGetHeightOfPlane(imageBuffer, 0)
            let w1 = CVPixelBufferGetWidthOfPlane(imageBuffer, 1)
            let h1 = CVPixelBufferGetHeightOfPlane(imageBuffer, 1)

            var yRef:    CVMetalTexture?
            var cbcrRef: CVMetalTexture?
            let r0 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, imageBuffer, nil, yFormat,    w0, h0, 0, &yRef)
            let r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, imageBuffer, nil, cbcrFormat, w1, h1, 1, &cbcrRef)
            guard r0 == 0, r1 == 0,
                  let yTex   = yRef.flatMap(CVMetalTextureGetTexture),
                  let uvTex  = cbcrRef.flatMap(CVMetalTextureGetTexture) else {
                renderEncoder.endEncoding()
                progressLock.withLock { metrics.failedOutput += 1 }
                commandBuffer.commit()
                return
            }
            renderEncoder.setRenderPipelineState(copyPipelineStateYUV!)
            renderEncoder.setFragmentTexture(yTex,  index: 0)
            renderEncoder.setFragmentTexture(uvTex, index: 1)
        } else {
            var imgRef: CVMetalTexture?
            let w = CVPixelBufferGetWidthOfPlane(imageBuffer, 0)
            let h = CVPixelBufferGetHeightOfPlane(imageBuffer, 0)
            let srcFmt = CVMetalHelpers.getTextureTypesForFormat(pf)[0]
            let result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, imageBuffer, nil, srcFmt, w, h, 0, &imgRef)
            guard result == 0, let srcTex = imgRef.flatMap(CVMetalTextureGetTexture) else {
                renderEncoder.endEncoding()
                progressLock.withLock { metrics.failedOutput += 1 }
                commandBuffer.commit()
                return
            }
            renderEncoder.setRenderPipelineState(copyPipelineState!)
            renderEncoder.setFragmentTexture(srcTex, index: 0)
        }

        // Buffer 0: ShaderHDRParams — frame signal description
        // visionOS has fixed EDR headroom (Vision Pro's micro-OLED peak capability).
        // On other platforms, query UIScreen dynamically.
        // Only use HDR slider values when HDR is actually enabled.
        let userParams: HDRParams = hdrEnabled
            ? (hdrSettingsProvider?() ?? HDRParams(boost: 1.0, contrast: 1.0, saturation: 1.0, brightness: 0.0, pqExposure: 1.0, mode: 0))
            : HDRParams(boost: 1.0, contrast: 1.0, saturation: 1.0, brightness: 0.0, pqExposure: 1.0, mode: 0)

        // Always compute once so first-frame logging (and HDR shader params) share the same binding.
        let edrHeadroom: Float = {
            #if os(visionOS)
            return 2.0
            #else
            let raw = UIScreen.main.currentEDRHeadroom
            return Float(raw > 1.0 ? raw : UIScreen.main.potentialEDRHeadroom)
            #endif
        }()

        if hdrEnabled {
            let is10BitBool = is10Bit == 1
            let isFullRangeBool = isFullRange == 1
            let (yuvMatrix, yuvOffset) = buildYUVMatrix(matrixType: matrixType, isFullRange: isFullRangeBool, is10Bit: is10BitBool)
            let extendedScene: UInt32 = (hdrEnabled && !isPQ) ? 1 : 0
            var shaderHDR = ShaderHDRParams(
                isPQ:              isPQ ? 1 : 0,
                primariesType:     primariesType,
                extendedScene:     extendedScene,
                reserved0:         0,
                edrHeadroom:       edrHeadroom,
                pad:               0,
                alignPad:          .zero,
                maxContentNits:    usingChart ? 0 : Float(hdrMetadata.maxContentLightLevel),
                maxFrameAvgNits:   usingChart ? 0 : Float(hdrMetadata.maxFrameAverageLightLevel),
                padHdrMeta:        .zero,
                yuvMatrix:         yuvMatrix,
                yuvOffset:         yuvOffset
            )
            renderEncoder.setFragmentBytes(&shaderHDR, length: MemoryLayout<ShaderHDRParams>.size, index: 0)

            var fullParams = ShaderFullHDRParams(
                boost:      userParams.boost,
                contrast:   userParams.contrast,
                saturation: userParams.saturation,
                brightness: userParams.brightness,
                pqExposure: userParams.pqExposure,
                mode:       userParams.mode,
                hdrGradeFlags: userParams.hdrGradeFlags
            )
            renderEncoder.setFragmentBytes(&fullParams, length: MemoryLayout<ShaderFullHDRParams>.size, index: 1)
        } else {
            var legacyFrame = LegacySDRFrameParams(
                presetIndex: 0,
                isPQ: isPQ ? 1 : 0,
                isBT2020Matrix: matrixType == 1 ? 1 : 0,
                isBT2020Primaries: primariesType == 1 ? 1 : 0
            )
            renderEncoder.setFragmentBytes(&legacyFrame, length: MemoryLayout<LegacySDRFrameParams>.size, index: 0)

            var legacyFull = LegacySDRFullParams(
                boost: userParams.boost,
                contrast: userParams.contrast,
                saturation: userParams.saturation,
                brightness: userParams.brightness,
                mode: userParams.mode
            )
            renderEncoder.setFragmentBytes(&legacyFull, length: MemoryLayout<LegacySDRFullParams>.size, index: 1)
        }

        // Buffer 2: ColorEnhancementUniforms — warmth / per-renderer adjustments
        let satConWarm = enhancementsProvider?() ?? (1.0, 1.0, 0.0)
        var enh = ColorEnhancementUniforms(saturation: satConWarm.0, contrast: satConWarm.1, warmth: satConWarm.2, padding1: 0)
        renderEncoder.setFragmentBytes(&enh, length: MemoryLayout<ColorEnhancementUniforms>.size, index: 2)

        renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        renderEncoder.endEncoding()

        // Mipmap generation — used by both ChromaHalo bloom and ambient zone sampling
        if let blitEncoder = commandBuffer.makeBlitCommandEncoder() {
            blitEncoder.generateMipmaps(for: drawable.texture)
            blitEncoder.endEncoding()
        }

        // ChromaHalo: rim (mip 0) → two rounds separable blur (Ambilight diffusion) → temporal on final V-pass.
        if chromaHaloIntensity > 0.0,
           let haloQueue = chromaHaloQueue,
           let haloDrawable = try? haloQueue.nextDrawable() {

            let sampleMip = min(chromaHaloSourceMipLevel, drawable.texture.mipmapLevelCount - 1)

            if chromaHaloRimPipelineState == nil {
                chromaHaloRimPipelineState = buildCopyPipeline(fragment: "chromaHaloRimFragment")
            }
            if chromaHaloBlurHPipelineState == nil {
                chromaHaloBlurHPipelineState = buildCopyPipeline(fragment: "chromaHaloBlurHFragment")
            }
            if chromaHaloBlurVPipelineState == nil {
                chromaHaloBlurVPipelineState = buildCopyPipeline(fragment: "chromaHaloBlurVFragment")
            }

            var didAllocatePrevChroma = false
            if prevChromaHaloTexture == nil
                || prevChromaHaloTexture!.width != haloDrawable.texture.width
                || prevChromaHaloTexture!.height != haloDrawable.texture.height {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: haloDrawable.texture.pixelFormat,
                    width: haloDrawable.texture.width,
                    height: haloDrawable.texture.height,
                    mipmapped: false)
                desc.usage = [.shaderRead, .renderTarget]
                prevChromaHaloTexture = mtlDevice.makeTexture(descriptor: desc)
                didAllocatePrevChroma = prevChromaHaloTexture != nil
            }

            if didAllocatePrevChroma, let freshPrev = prevChromaHaloTexture {
                let clearDesc = MTLRenderPassDescriptor()
                clearDesc.colorAttachments[0].texture = freshPrev
                clearDesc.colorAttachments[0].loadAction = .clear
                clearDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                clearDesc.colorAttachments[0].storeAction = .store
                if let clearEnc = commandBuffer.makeRenderCommandEncoder(descriptor: clearDesc) {
                    clearEnc.endEncoding()
                }
            }

            ensureChromaHaloBlurScratchMatches(haloDrawable.texture)

            if let mipView = drawable.texture.makeTextureView(
                pixelFormat: drawable.texture.pixelFormat,
                textureType: .type2D,
                levels: sampleMip..<(sampleMip + 1),
                slices: 0..<1),
               let rimPS = chromaHaloRimPipelineState,
               let blurHPS = chromaHaloBlurHPipelineState,
               let blurVPS = chromaHaloBlurVPipelineState,
               let scratchA = chromaHaloScratchA,
               let scratchB = chromaHaloScratchB,
               let prevTex = prevChromaHaloTexture {

                let w = Float(scratchA.width)
                let h = Float(scratchA.height)
                var texelUV = simd_float2(
                    chromaHaloAmbilightBlurSpread / max(w, 1),
                    chromaHaloAmbilightBlurSpread / max(h, 1))

                // Pass 1 — rim → scratch A
                let passRim = MTLRenderPassDescriptor()
                passRim.colorAttachments[0].texture = scratchA
                passRim.colorAttachments[0].loadAction = .clear
                passRim.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                passRim.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passRim) {
                    enc.setRenderPipelineState(rimPS)
                    enc.setFragmentTexture(mipView, index: 0)
                    var scale = chromaHaloScale
                    var intensity = chromaHaloIntensity
                    var coronaMode = chromaHaloCoronaMode
                    enc.setFragmentBytes(&scale, length: MemoryLayout<Float>.size, index: 1)
                    enc.setFragmentBytes(&intensity, length: MemoryLayout<Float>.size, index: 2)
                    enc.setFragmentBytes(&coronaMode, length: MemoryLayout<UInt32>.size, index: 3)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    enc.endEncoding()
                }

                // Pass 2 — horizontal blur A → B
                let passH = MTLRenderPassDescriptor()
                passH.colorAttachments[0].texture = scratchB
                passH.colorAttachments[0].loadAction = .clear
                passH.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                passH.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passH) {
                    enc.setRenderPipelineState(blurHPS)
                    enc.setFragmentTexture(scratchA, index: 0)
                    enc.setFragmentBytes(&texelUV, length: MemoryLayout<simd_float2>.size, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    enc.endEncoding()
                }

                // Pass 3 — first vertical blur → scratch A (Ambilight diffusion pass 2/4)
                let passV1 = MTLRenderPassDescriptor()
                passV1.colorAttachments[0].texture = scratchA
                passV1.colorAttachments[0].loadAction = .clear
                passV1.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                passV1.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passV1) {
                    enc.setRenderPipelineState(blurVPS)
                    enc.setFragmentTexture(scratchB, index: 0)
                    enc.setFragmentTexture(prevTex, index: 1)
                    enc.setFragmentBytes(&texelUV, length: MemoryLayout<simd_float2>.size, index: 0)
                    var vTemporalOff: UInt32 = 0
                    enc.setFragmentBytes(&vTemporalOff, length: MemoryLayout<UInt32>.size, index: 1)
                    var mixPlaceholder: Float = 0
                    enc.setFragmentBytes(&mixPlaceholder, length: MemoryLayout<Float>.size, index: 2)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    enc.endEncoding()
                }

                // Pass 4 — horizontal blur scratch A → B
                let passH2 = MTLRenderPassDescriptor()
                passH2.colorAttachments[0].texture = scratchB
                passH2.colorAttachments[0].loadAction = .clear
                passH2.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                passH2.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passH2) {
                    enc.setRenderPipelineState(blurHPS)
                    enc.setFragmentTexture(scratchA, index: 0)
                    enc.setFragmentBytes(&texelUV, length: MemoryLayout<simd_float2>.size, index: 0)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    enc.endEncoding()
                }

                // Pass 5 — vertical blur + temporal → halo drawable
                let passV2 = MTLRenderPassDescriptor()
                passV2.colorAttachments[0].texture = haloDrawable.texture
                passV2.colorAttachments[0].loadAction = .clear
                passV2.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
                passV2.colorAttachments[0].storeAction = .store
                if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: passV2) {
                    enc.setRenderPipelineState(blurVPS)
                    enc.setFragmentTexture(scratchB, index: 0)
                    enc.setFragmentTexture(prevTex, index: 1)
                    enc.setFragmentBytes(&texelUV, length: MemoryLayout<simd_float2>.size, index: 0)
                    var vTemporalOn: UInt32 = 1
                    enc.setFragmentBytes(&vTemporalOn, length: MemoryLayout<UInt32>.size, index: 1)
                    var mix = chromaHaloTemporalFrameMix()
                    enc.setFragmentBytes(&mix, length: MemoryLayout<Float>.size, index: 2)
                    enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                    enc.endEncoding()
                }

                if let blitEnc = commandBuffer.makeBlitCommandEncoder() {
                    blitEnc.copy(from: haloDrawable.texture, to: prevTex)
                    blitEnc.endEncoding()
                }
            }

            haloDrawable.present()
        }

        let outTextureForAmbient = drawable.texture

        commandBuffer.addCompletedHandler { [weak self] buffer in
            guard let self, self.input.active else { return }
            guard buffer.status == .completed else {
                self.progressLock.withLock { self.metrics.failedOutput += 1 }
                return
            }
            drawable.present()
            self.noteOutput(decodedAt: decodedAt)
        }
        commandBuffer.commit()

        if isReactiveDimmingEnabled, let engine = Self.ambientEngine {
            Task.detached {
                await engine.analyze(texture: outTextureForAmbient)
            }
        }

    }

    // MARK: - Pixel Format Helpers

    private func pixelFormatIs10Bit(_ pf: OSType) -> Bool {
        switch pf {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10PackedBiPlanarFullRange:
            return true
        default:
            return false
        }
    }

    private func pixelFormatIsFullRange(_ pf: OSType) -> Bool {
        switch pf {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10PackedBiPlanarFullRange:
            return true
        // Studio (limited) range is fixed by the OSType. Some streams incorrectly set FullRangeVideo on the
        // CMFormatDescription; trusting that here used full-range YUV offsets on limited buffers → lifted blacks
        // and the milky HDR desktop look (PQ path and extended path both start from the same decode).
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossy_422YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_422YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10PackedBiPlanarVideoRange:
            return false
        default:
            // Match MetalVideoDecoderRenderer: unknown layouts default to studio (limited) range.
            // Relying on CMFormatDescription FullRangeVideo has produced false positives for Moonlight HDR
            // (washed desktop); only OSTypes in the explicit `true` branch above are treated as full range.
            return false
        }
    }

    /// Apple Video needs no drawables. Material switches and automatic
    /// fallback both prepare the full-resolution Metal path on the main actor.
    @MainActor func prepareMetalIfNeeded() {
        guard configured, input.active, hdrVideoRoute?.output == nil,
              drawableQueue == nil, videoWidth > 0, videoHeight > 0 else { return }
        let primary: TextureResource.DrawableQueue? = {
            let descriptor = TextureResource.DrawableQueue.Descriptor(
                pixelFormat: metalFormat,
                width: Int(videoWidth),
                height: Int(videoHeight),
                usage: [.renderTarget, .shaderRead],
                // FIX: Must allocate mipmaps for them to be generated later
                mipmapsMode: .allocateAll
            )
            do {
                let queue = try TextureResource.DrawableQueue(descriptor)
                queue.allowsNextDrawableTimeout = true
                return queue
            } catch {
                print("Could not create DrawableQueue: \(error)")
                return nil
            }
        }()

        guard let primary else { return }
        drawableQueue = primary

        // ChromaHalo: downsampled queue (see `ChromaHaloDownsample.mipShift`)
        self.chromaHaloQueue = {
            let mipShift = ChromaHaloDownsample.mipShift
            let cw = max(1, videoWidth  >> mipShift)
            let ch = max(1, videoHeight >> mipShift)
            let descriptor = TextureResource.DrawableQueue.Descriptor(
                pixelFormat: metalFormat,
                width: cw,
                height: ch,
                usage: [.renderTarget, .shaderWrite, .shaderRead],
                mipmapsMode: .none
            )
            do {
                let q = try TextureResource.DrawableQueue(descriptor)
                q.allowsNextDrawableTimeout = true
                return q
            } catch {
                print("DrawableVideoDecoder: Could not create ChromaHalo queue: \(error)")
                return nil
            }
        }()

        self.chromaHaloScratchA = nil
        self.chromaHaloScratchB = nil

        region = MTLRegionMake2D(0, 0, videoWidth, videoHeight)

        callbackToRender(primary, chromaHaloQueue, resolution)
        resourceLock.withLock { metalReady = true }
    }

    /// Basic setup for the decoder
    func setup(withVideoFormat videoFormat: Int32, width videoWidth: Int32, height videoHeight: Int32, frameRate: Int32) {
        self.videoFormat = videoFormat
        self.frameRate = frameRate
        self.videoWidth = Int(videoWidth)
        self.videoHeight = Int(videoHeight)
        print("DrawableVideoDecoder: setup format=\(videoFormat) \(videoWidth)x\(videoHeight)@\(frameRate)")

        // Configure cache attributes with HDR support if enabled
        let cacheAttributes: [String: Any] = [
            kCVMetalTextureCacheMaximumTextureAgeKey as String: 1,
        ]

        let textureAttributes: [String: Any] = {
            var attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferWidthKey as String: videoWidth,
                kCVPixelBufferHeightKey as String: videoHeight,
            ]
            if hdrEnabled {
                attrs[kCVPixelBufferPixelFormatTypeKey as String] = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else {
                attrs[kCVPixelBufferPixelFormatTypeKey as String] = decodingFormat
            }
            return attrs
        }()

        let res = CVMetalTextureCacheCreate(
            kCFAllocatorDefault,
            cacheAttributes as CFDictionary,
            mtlDevice,
            textureAttributes as CFDictionary,
            &textureCache
        )

        if res != kCVReturnSuccess {
            print("Creating texture cache failed \(res)")
        }

        DispatchQueue.main.sync {
            self.configured = true
            self.prepareMetalIfNeeded()
        }
    }

    private func noteOutput(decodedAt: TimeInterval) {
        let first = progressLock.withLock {
            metrics.accepted += 1
            metrics.handoff.append((CACurrentMediaTime() - decodedAt) * 1000)
            return progress.accepted()
        }
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.input.active else { return }
            self.onFirstOutput?(self)
            self.callbacks.videoContentShown()
        }
    }

    @objc func performanceSummary() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        let stats = progressLock.withLock { metrics.sample(at: now) }
        return stats.summary(at: now, rendererDrops: hdrVideoRoute?.output?.sampleDrops())
    }

    private func recoverIfNeeded(startedAt: TimeInterval? = nil) {
        guard input.active else { return }
        let now = CACurrentMediaTime()
        let request = progressLock.withLock {
            let startup = startedAt.map { progress.requestStartup(after: now - $0, guest: guestStream) } ?? false
            guard startup || progress.requestRecovery(at: now) else { return false }
            metrics.recoveries += 1
            return true
        }
        guard request else { return }
        LiRequestIdrFrame()
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: input.queue)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        let startedAt = CACurrentMediaTime()
        timer.setEventHandler { [weak self] in self?.recoverIfNeeded(startedAt: startedAt) }
        stallWatchdogSource = timer
        timer.resume()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.input.active else { return }
            let link = CADisplayLink(target: self, selector: #selector(self.displayLinkCallback(_:)))
            let fps = Float(self.frameRate)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: fps, maximum: fps, preferred: fps)
            self.displayLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    func stop() {
        stallWatchdogSource?.cancel()
        stallWatchdogSource = nil
        // DrStop runs before the native decode queue is destroyed. Drain
        // polling and VT callbacks before dropping their buffers.
        input.stop {
            videoSession.close()
            parameterSetBuffers.removeAll()
            formatLock.withLock { hdrTags = HDRStreamTags() }
            textureCache = nil
            copyPipelineState = nil
            copyPipelineStateYUV = nil
            copyPipelineFormat = nil
            chromaHaloRimPipelineState = nil
            chromaHaloBlurHPipelineState = nil
            chromaHaloBlurVPipelineState = nil
            chromaHaloScratchA = nil
            chromaHaloScratchB = nil
            prevChromaHaloTexture = nil
        }
        DispatchQueue.main.async { [self] in
            displayLink?.invalidate()
            displayLink = nil
            configured = false
            drawableQueue = nil
            chromaHaloQueue = nil
        }
    }

    @objc private func displayLinkCallback(_ sender: CADisplayLink) {
        let duration = sender.targetTimestamp - sender.timestamp
        let refreshHz = duration > 0 ? 1.0 / duration : 0
        input.tick { [weak self] in self?.pollVideo(refreshHz: refreshHz) }
    }

    private func pollVideo(refreshHz: Double) {
        var handle: VIDEO_FRAME_HANDLE?
        var du: PDECODE_UNIT?
        // Limit this tick to the existing backlog. Never skip a compressed
        // reference frame or let continuous input starve teardown.
        let pending = LiGetPendingVideoFrames()
        guard pending > 0 else { return }
        for _ in 0..<pending {
            guard input.active, LiPollNextVideoFrame(&handle, &du),
                  let handle, let du else { break }
            let result = autoreleasepool { DrSubmitDecodeUnit(du) }
            LiCompleteVideoFrame(handle, result)
            if framePacing && VideoFramePump.shouldHoldFrame(
                pacing: framePacing, refreshHz: refreshHz, streamFPS: frameRate,
                pending: LiGetPendingVideoFrames()) { break }
        }
    }

    // MARK: - Decoding & Sample Buffer Handling

    /// Synchronous errors can request a refresh through LiCompleteVideoFrame.
    /// Callback errors use the same cooldown from the input queue watchdog.
    private func submissionFailed() -> Int32 {
        progressLock.withLock {
            metrics.errors += 1
            progress.failed()
            if progress.requestRecovery(at: CACurrentMediaTime()) {
                metrics.recoveries += 1
                return DR_NEED_IDR
            }
            return DR_OK
        }
    }

    @objc(submitDecodeBuffer:length:bufferType:decodeUnit:)
    func submitDecodeBuffer(
        _ dataPtr: UnsafeMutablePointer<UInt8>!,
        length: Int32,
        bufferType: Int32,
        decode decodeUnit: PDECODE_UNIT!
    ) -> Int32 {
        let key = decodeUnit.pointee.frameType == FRAME_TYPE_IDR
        if bufferType != BUFFER_TYPE_PICDATA {
            // The native caller owns parameter sets. Copy them for this IDR only.
            if key && (bufferType == BUFFER_TYPE_VPS || bufferType == BUFFER_TYPE_SPS || bufferType == BUFFER_TYPE_PPS) {
                guard length >= 4 else { return DR_NEED_IDR }
                let prefix = dataPtr[2] == 1 ? 3 : 4
                guard length > prefix else { return DR_NEED_IDR }
                parameterSetBuffers.append(NSData(bytes: dataPtr + prefix, length: Int(length) - prefix))
            }
            return DR_OK
        }

        // Every PICDATA pointer comes from malloc in DrSubmitDecodeUnit.
        // Transfer ownership exactly once, including all early failure paths.
        var ownsData = true
        defer {
            if ownsData { free(dataPtr) }
            if key { parameterSetBuffers.removeAll(keepingCapacity: true) }
        }
        let now = CACurrentMediaTime()
        let unit = decodeUnit.pointee
        let polled = LiGetMillis()
        let rebuild = progressLock.withLock {
            progress.input(at: now)
            if unit.enqueueTimeMs >= unit.receiveTimeMs {
                metrics.assembly.append(Double(unit.enqueueTimeMs - unit.receiveTimeMs))
            }
            if polled >= unit.enqueueTimeMs {
                metrics.waiting.append(Double(polled - unit.enqueueTimeMs))
            }
            return progress.needsRebuild
        }
        guard length > 0 else { return submissionFailed() }
        if key {
            guard let next = recreateFormatDescriptionForIDR(dataPtr: dataPtr, length: length)
            else { return submissionFailed() }
            let output: OSType = hdrEnabled ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : decodingFormat
            switch videoSession.prepare(next, output: output, rebuild: rebuild) {
            case .failed(let status):
                print("VideoToolbox session failed (\(status))")
                return submissionFailed()
            case .created:
                progressLock.withLock {
                    progress.rebuilt(at: CACurrentMediaTime())
                    metrics.sessions += 1
                    metrics.hardware = videoSession.hardware
                    metrics.pixelFormat = "–"
                }
            case .reused:
                progressLock.withLock { metrics.reused += 1 }
            }
        } else if rebuild {
            // Hold off on dependent frames until the requested recovery IDR.
            progressLock.withLock { metrics.waitingForKeyframe += 1 }
            recoverIfNeeded()
            return DR_OK
        }

        guard let format = videoSession.format, let session = videoSession.decoder else { return submissionFailed() }
        ownsData = false
        guard let sample = createSampleBuffer(dataPtr: dataPtr, length: Int(length),
                                              formatDesc: format, decodeUnit: decodeUnit)
        else { return submissionFailed() }

        let started = CACurrentMediaTime()
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [weak self] status, flags, image, time, _ in
            self?.decoded(status: status, flags: flags, image: image, time: time, format: format, started: started)
        }
        return status == noErr ? DR_OK : submissionFailed()
    }

    // MARK: - Helper: Recreate Format Description for IDR

    private func recreateFormatDescriptionForIDR(
        dataPtr: UnsafeMutablePointer<UInt8>,
        length: Int32
    ) -> CMVideoFormatDescription? {
        // If's H.264 or HEVC, gather parameter sets
        if (videoFormat & VIDEO_FORMAT_MASK_H264) != 0 {
            return createH264FormatDescription()
        } else if (videoFormat & VIDEO_FORMAT_MASK_H265) != 0 {
            return createHEVCFormatDescription()
        } else if (videoFormat & VIDEO_FORMAT_MASK_AV1) != 0 {
            // For AV1, parse IDR frame to create a format desc
            let frameData = Data(bytesNoCopy: dataPtr, count: Int(length), deallocator: .none)
            return createAV1FormatDescriptionForIDRFrame(frameData)
        } else {
            // Unsupported video format - return nil to request IDR
            return nil
        }
    }

    /// Creates an H.264 `CMVideoFormatDescription` from the stored `parameterSetBuffers`.
    private func createH264FormatDescription() -> CMVideoFormatDescription? {
        let parameterSetCount = parameterSetBuffers.count
        guard parameterSetCount > 0 else { return nil }
        let paramPtrs = parameterSetBuffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let paramSizes = parameterSetBuffers.map(\.length)

        var fromatDesc: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: parameterSetCount,
            parameterSetPointers: paramPtrs,
            parameterSetSizes: paramSizes,
            nalUnitHeaderLength: Int32(NAL_LENGTH_PREFIX_SIZE),
            formatDescriptionOut: &fromatDesc
        )

        if status != noErr {
            print("Failed to create H264 format description: \(status)")
            return nil
        }
        return fromatDesc
    }

    /// Creates an HEVC `CMVideoFormatDescription` from the stored `parameterSetBuffers`.
    private func createHEVCFormatDescription() -> CMVideoFormatDescription? {
        let parameterSetCount = parameterSetBuffers.count
        guard parameterSetCount > 0 else { return nil }
        let paramPtrs = parameterSetBuffers.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let paramSizes = parameterSetBuffers.map(\.length)

        // Prepare metadata dictionary
        let videoFormatParams = NSMutableDictionary()
        let tags = formatLock.withLock { hdrTags }

        if let contentLightLevelInfo = tags.light {
            videoFormatParams.setObject(contentLightLevelInfo, forKey: kCMFormatDescriptionExtension_ContentLightLevelInfo as NSString)
        }
        if let masteringDisplayColorVolume = tags.mastering {
            videoFormatParams.setObject(masteringDisplayColorVolume, forKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume as NSString)
        }

        var formatDesc: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: parameterSetCount,
            parameterSetPointers: paramPtrs,
            parameterSetSizes: paramSizes,
            nalUnitHeaderLength: Int32(NAL_LENGTH_PREFIX_SIZE),
            extensions: videoFormatParams as CFDictionary,
            formatDescriptionOut: &formatDesc
        )

        if status != noErr {
            print("Failed to create HEVC format description: \(status)")
            return nil
        }
        return formatDesc
    }

    /// Creates an AV1 `CMVideoFormatDescription` from the data for an IDR frame.
    private func createAV1FormatDescriptionForIDRFrame(_ frameData: Data) -> CMVideoFormatDescription? {
        let tags = formatLock.withLock { hdrTags }
        do {
            return try frameData.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> CMVideoFormatDescription in
                let mutableBuffer = UnsafeMutableBufferPointer<UInt8>(mutating: buffer.bindMemory(to: UInt8.self))
                let fd = try CMVideoFormatDescriptionCreateFromAV1SequenceHeaderOBUWithAV1C(
                    mutableBuffer,
                    masteringDisplayColorVolume: tags.mastering,
                    contentLightLevelInfo: tags.light
                )
                return fd as CMVideoFormatDescription
            }
        } catch {
            print("AV1 format description creation failed: \(error)")
            return nil
        }
    }

    // MARK: - Creating a Sample Buffer

    private func createSampleBuffer(
        dataPtr: UnsafeMutablePointer<UInt8>,
        length: Int,
        formatDesc: CMVideoFormatDescription,
        decodeUnit: PDECODE_UNIT!
    ) -> CMSampleBuffer? {
        // Create an empty container block for rewriting AnnexB to length-delimited if needed
        var frameBlockBuffer: CMBlockBuffer?

        // If H.264/HEVC, rewrite from AnnexB to length-delimited
        if (videoFormat & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) != 0 {
            // dataPtr is either tied to the resulting BB, or is copied and freed immediately.
            // dataPtr is also freed even if the result is nil.
            let nals = UnsafeMutableBufferPointer<UInt8>(start: UnsafeMutablePointer(mutating: dataPtr), count: length)
            frameBlockBuffer = annexBBufferToCMSampleBuffer(buffer: nals, videoFormat: formatDesc)
        } else {
            // AV1 or other codecs that don't need rewriting
            let statusDataBlock = CMBlockBufferCreateWithMemoryBlock(
                allocator: nil,
                memoryBlock: dataPtr,
                blockLength: length,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: length,
                flags: 0,
                blockBufferOut: &frameBlockBuffer
            )
            if statusDataBlock != kCMBlockBufferNoErr {
                free(dataPtr)
                print("CMBlockBufferCreateWithMemoryBlock failed: \(statusDataBlock)")
                return nil
            }
            // Now the CMBlockBuffer controls freeing `dataPtr`
        }

        guard let frameBlockBuffer else { return nil }
        // Build the sample buffer
        var sampleBuffer: CMSampleBuffer?
        var sampleTiming = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTimeMake(value: Int64(decodeUnit.pointee.presentationTimeMs), timescale: 1000),
            decodeTimeStamp: CMTime.invalid
        )
        let statusSample = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: frameBlockBuffer,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &sampleTiming,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        if statusSample != noErr {
            print("CMSampleBufferCreate failed: \(statusSample)")
            return nil
        }

        return sampleBuffer
    }

    // Based on https://webrtc.googlesource.com/src/+/refs/heads/main/common_video/h264/h264_common.cc
    private func findNaluIndices(bufferBounded: UnsafeMutableBufferPointer<UInt8>) -> ([NaluIndex], Bool) {
        var elgibleForModifyInPlace = true
        guard bufferBounded.count >= /* kNaluShortStartSequenceSize */ 3 else {
            return ([], false)
        }

        var sequences = [NaluIndex]()

        let end = bufferBounded.count - /* kNaluShortStartSequenceSize */ 3
        var i = 0
        let buffer = Data(bytesNoCopy: bufferBounded.baseAddress!, count: bufferBounded.count, deallocator: .none) // ?? why is this faster
        while i < end {
            if buffer[i + 2] > 1 {
                i += 3
            } else if buffer[i + 2] == 1 {
                if buffer[i + 1] == 0 && buffer[i] == 0 {
                    var index = NaluIndex(startOffset: i, payloadStartOffset: i + 3, payloadSize: 0, threeByteHeader: true)
                    if index.startOffset > 0 && buffer[index.startOffset - 1] == 0 {
                        index.startOffset -= 1
                        index.threeByteHeader = false
                    } else {
                        elgibleForModifyInPlace = false
                    }

                    if !sequences.isEmpty {
                        sequences[sequences.count - 1].payloadSize = index.startOffset - sequences.last!.payloadStartOffset
                    }

                    sequences.append(index)
                }

                i += 3
            } else {
                i += 1
            }
        }

        if !sequences.isEmpty {
            sequences[sequences.count - 1].payloadSize = bufferBounded.count - sequences.last!.payloadStartOffset
        }

        return (sequences, elgibleForModifyInPlace)
    }

    private struct NaluIndex {
        var startOffset: Int
        var payloadStartOffset: Int
        var payloadSize: Int
        var threeByteHeader: Bool
    }

    // Based on https://webrtc.googlesource.com/src/+/refs/heads/main/sdk/objc/components/video_codec/nalu_rewriter.cc
    private func annexBBufferToCMSampleBuffer(buffer: UnsafeMutableBufferPointer<UInt8>, videoFormat: CMFormatDescription) -> CMBlockBuffer? {
        let (naluIndices, elgibleForModifyInPlace) = findNaluIndices(bufferBounded: buffer)

        guard !naluIndices.isEmpty, naluIndices.allSatisfy({ $0.payloadSize > 0 }) else {
            free(buffer.baseAddress)
            return nil
        }
        if elgibleForModifyInPlace {
            return annexBBufferToCMSampleBufferModifyInPlace(buffer: buffer, videoFormat: videoFormat, naluIndices: naluIndices)
        } else {
            return annexBBufferToCMSampleBufferWithCopy(buffer: buffer, videoFormat: videoFormat, naluIndices: naluIndices)
        }
    }

    private func annexBBufferToCMSampleBufferWithCopy(buffer: UnsafeMutableBufferPointer<UInt8>, videoFormat _: CMFormatDescription, naluIndices: [NaluIndex]) -> CMBlockBuffer? {
        var err: OSStatus = 0
        defer { free(buffer.baseAddress) }

        // replacing the 3/4 nalu headers with a 4 byte length, so add an extra byte on top of the original length for each 3-byte nalu header
        let blockBufferLength = buffer.count + naluIndices.filter(\.threeByteHeader).count
        
        // Safe allocation with graceful frame dropping on OOM
        guard let blockBuffer = try? CMBlockBuffer(length: blockBufferLength, flags: .assureMemoryNow) else {
            print("⚠️ Failed to allocate CMBlockBuffer (\(blockBufferLength) bytes) - dropping frame due to memory pressure")
            return nil
        }

        var contiguousBuffer: CMBlockBuffer!
        if !CMBlockBufferIsRangeContiguous(blockBuffer, atOffset: 0, length: 0) {
            err = CMBlockBufferCreateContiguous(allocator: nil, sourceBuffer: blockBuffer, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: 0, flags: 0, blockBufferOut: &contiguousBuffer)
            if err != 0 {
                print("CMBlockBufferCreateContiguous error")
                return nil
            }
        } else {
            contiguousBuffer = blockBuffer
        }

        var blockBufferSize = 0
        var dataPtr: UnsafeMutablePointer<Int8>!
        err = CMBlockBufferGetDataPointer(contiguousBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &blockBufferSize, dataPointerOut: &dataPtr)
        if err != 0 {
            print("CMBlockBufferGetDataPointer error")
            return nil
        }

        let pointer = UnsafeMutablePointer<UInt8>(OpaquePointer(dataPtr))!
        var offset = 0

        buffer.withUnsafeBytes { unsafeBytes in
            let bytes = unsafeBytes.bindMemory(to: UInt8.self).baseAddress!

            for index in naluIndices {
                pointer.advanced(by: offset).pointee = UInt8((index.payloadSize >> 24) & 0xFF)
                pointer.advanced(by: offset + 1).pointee = UInt8((index.payloadSize >> 16) & 0xFF)
                pointer.advanced(by: offset + 2).pointee = UInt8((index.payloadSize >> 8) & 0xFF)
                pointer.advanced(by: offset + 3).pointee = UInt8((index.payloadSize) & 0xFF)
                offset += 4

                pointer.advanced(by: offset).update(from: bytes.advanced(by: index.payloadStartOffset), count: index.payloadSize)
                offset += index.payloadSize
            }
        }

        return contiguousBuffer
    }

    private func annexBBufferToCMSampleBufferModifyInPlace(buffer: UnsafeMutableBufferPointer<UInt8>, videoFormat _: CMFormatDescription, naluIndices: [NaluIndex]) -> CMBlockBuffer? {
        var offset = 0

        let umrbp = UnsafeMutableRawBufferPointer(start: buffer.baseAddress, count: buffer.count)
        
        // Safe allocation with graceful frame dropping on OOM
        guard let bb = try? CMBlockBuffer(buffer: umrbp, deallocator: { _, _ in free(buffer.baseAddress) }, flags: .assureMemoryNow) else {
            print("⚠️ Failed to create CMBlockBuffer from buffer (\(buffer.count) bytes) - dropping frame due to memory pressure")
            free(buffer.baseAddress)
            return nil
        }

        let pointer = UnsafeMutablePointer<UInt8>(OpaquePointer(buffer.baseAddress!))!
        for index in naluIndices {
            pointer.advanced(by: offset + 0).pointee = UInt8((index.payloadSize >> 24) & 0xFF)
            pointer.advanced(by: offset + 1).pointee = UInt8((index.payloadSize >> 16) & 0xFF)
            pointer.advanced(by: offset + 2).pointee = UInt8((index.payloadSize >> 8) & 0xFF)
            pointer.advanced(by: offset + 3).pointee = UInt8((index.payloadSize) & 0xFF)
            offset += 4

            offset += index.payloadSize
        }

        return bb
    }

    // MARK: - HDR Mode

    func setHdrMode(_ enabled: Bool) {
        guard input.active else { return }
        let next = HDRStreamTags(mastering: HDRParsingUtils.parseHDRDisplayMetadata(enabled),
                                 light: HDRParsingUtils.parseHDRLightMetadata(enabled))
        let changed = formatLock.withLock { hdrTags.replaceIfChanged(next) }
        if changed {
            input.queue.async { [weak self] in
                guard self?.input.active == true else { return }
                LiRequestIdrFrame()
            }
        }
    }

    /// Sync constants with `Shaders.metal` `chromaHaloRimFragment` / `Reactive1ChromosphereReach`.
    private func chromaHaloTemporalFrameMix() -> Float {
        let kBase: Float = 1.55
        let kSpan: Float = 1.93
        let reachT = min(1, max(0, (chromaHaloScale - kBase) / max(kSpan, 1e-4)))
        return 0.27 + reachT * 0.055
    }

    private func ensureChromaHaloBlurScratchMatches(_ haloTex: MTLTexture) {
        let w = haloTex.width
        let h = haloTex.height
        let pf = haloTex.pixelFormat
        if let a = chromaHaloScratchA,
           a.width == w, a.height == h, a.pixelFormat == pf,
           let b = chromaHaloScratchB,
           b.width == w, b.height == h, b.pixelFormat == pf {
            return
        }
        chromaHaloScratchA = nil
        chromaHaloScratchB = nil
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .renderTarget]
        chromaHaloScratchA = mtlDevice.makeTexture(descriptor: desc)
        chromaHaloScratchB = mtlDevice.makeTexture(descriptor: desc)
    }

    // Builds a simple copy pipeline with no input buffers, just
    // draw 4 vertices to copy the input texture to the output
    private func buildCopyPipeline(fragment: String) -> MTLRenderPipelineState? {
        guard
            let library = mtlDevice.makeDefaultLibrary()
        else {
            return nil
        }
        
        let vertexFunction = library.makeFunction(name: "copyVertexShader")
        
        let fragmentFunction = library.makeFunction(name: fragment)
        
        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "CopyBlitPipeline:\(fragment)"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.colorAttachments[0].pixelFormat = metalFormat
        pipelineDescriptor.colorAttachments[0].isBlendingEnabled = false
        pipelineDescriptor.maxVertexAmplificationCount = 1

        return try? mtlDevice.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }

    // Convert big endian UInt16 to host Float
    private func convertBigEndianUInt16ToFloat(_ value: UInt16) -> Float {
        let hostValue = CFSwapInt16BigToHost(value)
        return Float(hostValue)
    }

    // Create parameter buffers for HDR metadata
    private func createHDRParameterBuffers() -> (MTLBuffer?, MTLBuffer?) {
        var hdrParams = hdrSettingsProvider?() ?? HDRParams(
            boost: 1.0,
            contrast: 1.0,
            saturation: 1.0,
            brightness: 0.0,
            pqExposure: 1.0,
            mode: 0
        )

        // In HDR, allow Filmic/ACES mapping and gentle enhancement,
        // but clamp to safe ranges and force additive brightness to 0.0.
        if hdrEnabled {
            hdrParams.brightness = 0.0
            // Remove clamps for HDR to allow true neutral defaults and wild presets
            // hdrParams.boost = max(0.85, min(hdrParams.boost, 1.25))
            // hdrParams.contrast = max(0.90, min(hdrParams.contrast, 1.20))
            // hdrParams.saturation = max(0.90, min(hdrParams.saturation, 1.25))
            // If no mode set, prefer ACES filmic in HDR
            if hdrParams.mode == 0 {
                hdrParams.mode = 1
            }
        }

        // Enable enhancements in HDR (for ACES tone mapping),
        // keep the toggle for SDR tied to mode != 0.
        let applyEnhancements: Bool = hdrEnabled ? true : (hdrParams.mode != 0)

        var enabled = applyEnhancements
        let enabledBuffer = mtlDevice.makeBuffer(
            bytes: &enabled,
            length: MemoryLayout<Bool>.size,
            options: .storageModeShared
        )

        let paramsBuffer = mtlDevice.makeBuffer(
            bytes: &hdrParams,
            length: MemoryLayout<HDRParams>.size,
            options: .storageModeShared
        )

        return (enabledBuffer, paramsBuffer)
    }

    // MARK: - METAL

    private let planeVertexData: [Float] = [
        -1, -1, 0, 1,
        1, -1, 1, 1,
        -1, 1, 0, 0,
        1, 1, 1, 0,
    ]

    // Parse SMPTE ST 2086 mastering display color volume metadata
    private func parseMasteringDisplayColorVolume(_ data: Data) {
        // Data should be 24 bytes
        guard data.count == 24 else {
            print("Invalid metadata length: \(data.count)")
            return
        }

        // Extract values (stored as normalized 16-bit unsigned integers)
        let displayPrimariesX = [
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 0, as: UInt16.self) })) / 50000.0,
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt16.self) })) / 50000.0,
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt16.self) })) / 50000.0
        ]
        
        let displayPrimariesY = [
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 2, as: UInt16.self) })) / 50000.0,
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 6, as: UInt16.self) })) / 50000.0,
            Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 10, as: UInt16.self) })) / 50000.0
        ]
        
        let whitePointX = Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 12, as: UInt16.self) })) / 50000.0
        let whitePointY = Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 14, as: UInt16.self) })) / 50000.0
        
        let maxDisplayLuminance = Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt16.self) }))
        let minDisplayLuminance = Float(CFSwapInt16BigToHost(data.withUnsafeBytes { $0.load(fromByteOffset: 18, as: UInt16.self) })) / 10000.0

        print("\nHDR Display Metadata:")
        print("Display Primaries (x,y):")
        print("Red:    (\(displayPrimariesX[0]), \(displayPrimariesY[0]))")
        print("Green: (\(displayPrimariesX[1]), \(displayPrimariesY[1]))")
        print("Blue:  (\(displayPrimariesX[2]), \(displayPrimariesY[2]))")
        print("White Point: (\(whitePointX), \(whitePointY))")
        print("Max Display Luminance: \(maxDisplayLuminance) nits")
        print("Min Display Luminance: \(minDisplayLuminance) nits")
    }
}

// MARK: - Constants Port

private let NALU_START_PREFIX_SIZE: Int = 3
private let NAL_LENGTH_PREFIX_SIZE: Int = 4

// Example: In Objective-C, had #define VIDEO_FORMAT_MASK_H264 ...
let VIDEO_FORMAT_H264: Int32 = 0x0001 // H.264 High Profile
let VIDEO_FORMAT_H265: Int32 = 0x0100 // HEVC Main Profile
let VIDEO_FORMAT_H265_MAIN10: Int32 = 0x0200 // HEVC Main10 Profile
let VIDEO_FORMAT_AV1_MAIN8: Int32 = 0x1000 // AV1 Main 8-bit profile
let VIDEO_FORMAT_AV1_MAIN10: Int32 = 0x2000 // AV1 Main 10-bit profile

// Masks for clients to use to match video codecs without profile-specific details.
let VIDEO_FORMAT_MASK_H264: Int32 = 0x000F
let VIDEO_FORMAT_MASK_H265: Int32 = 0x0F00
let VIDEO_FORMAT_MASK_AV1: Int32 = 0xF000
let VIDEO_FORMAT_MASK_10BIT: Int32 = 0x2200

// Example placeholders for decodeUnit
let FRAME_TYPE_IDR = 0x01
let BUFFER_TYPE_PICDATA = 0x00
let BUFFER_TYPE_VPS = 1
let BUFFER_TYPE_SPS = 2
let BUFFER_TYPE_PPS = 3

// Example decode results
let DR_OK: Int32 = 0
let DR_NEED_IDR: Int32 = -1

// Example placeholder for C struct
// struct DECODE_UNIT {
//    var frameType: Int32
//    var presentationTimeMs: Int64
// }

//// Example placeholder for C function
// @_silgen_name("DrSubmitDecodeUnit")
// func DrSubmitDecodeUnit(_ du: UnsafeMutablePointer<DECODE_UNIT>) -> Int32 {
//    // Replace with real logic
//    return 0
// }

// Example for HDR metadata
// struct SS_HDR_METADATA {
//    // Add fields, e.g.:
//    var displayPrimaries: (vector_ushort2, vector_ushort2, vector_ushort2) = (.zero, .zero, .zero)
//    var whitePoint: vector_ushort2 = .zero
//    var minDisplayLuminance: UInt32 = 0
//    var maxDisplayLuminance: UInt32 = 0
//    var maxContentLightLevel: UInt16 = 0
//    var maxFrameAverageLightLevel: UInt16 = 0
// }

//// Example bridging
// @_silgen_name("LiGetHdrMetadata")
// func LiGetHdrMetadata(_ hdr: UnsafeMutablePointer<SS_HDR_METADATA>) -> Bool {
//    // Stub, return false for now
//    return false
// }

import AVFoundation
import CoreVideo
import Metal
import RealityKit

@main
enum HDRComparisonTests {
    @MainActor static func main() throws {
        let mastering = Data([0x21, 0x34, 0x9b, 0xaa, 0x19, 0x96, 0x08, 0xfc,
                              0x8a, 0x48, 0x39, 0x08, 0x3d, 0x13, 0x40, 0x42,
                              0, 0x98, 0x96, 0x80, 0, 0, 0, 1])
        let cll = Data([0x03, 0xe8, 0x01, 0x90])
        let tags = HDRStreamTags(mastering: mastering, light: cll)
        var state = HDRStreamTags()
        precondition(state.replaceIfChanged(tags))
        precondition(!state.replaceIfChanged(tags) && state == tags)
        precondition(state.replaceIfChanged(HDRStreamTags()) && state.mastering == nil && state.light == nil)

        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_MasteringDisplayColorVolume: mastering,
            kCMFormatDescriptionExtension_ContentLightLevelInfo: cll,
            kCMFormatDescriptionExtension_TransferFunction: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
            kCMFormatDescriptionExtension_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_2020
        ]
        var format: CMFormatDescription?
        precondition(CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: kCMVideoCodecType_AV1, width: 3840, height: 2160,
            extensions: extensions as CFDictionary, formatDescriptionOut: &format
        ) == noErr)
        var samples = HDRVideoSamples()
        let pts = CMTime(value: 42, timescale: 90)
        var surface: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                          nil, &surface) == kCVReturnSuccess)
        let frame = surface!
        let sample = samples.make(frame, source: format, time: pts)!
        precondition(sample.imageBuffer === frame && sample.presentationTimeStamp == pts)
        precondition(sample.sampleAttachments[0][.displayImmediately] as? Bool == true)
        let hdr = VideoColorInfo(isPQ: true, primariesType: 1, matrixType: 1)
        precondition(resolveVideoColor(frame, format: nil, hdr10Bit: true) == hdr)
        let masterKey = kCMFormatDescriptionExtension_MasteringDisplayColorVolume
        let lightKey = kCMFormatDescriptionExtension_ContentLightLevelInfo
        precondition(CMFormatDescriptionGetExtension(sample.formatDescription!, extensionKey: masterKey) as? Data == mastering)
        precondition(CMFormatDescriptionGetExtension(sample.formatDescription!, extensionKey: lightKey) as? Data == cll)

        CVBufferRemoveAllAttachments(frame)
        CVBufferSetAttachment(frame, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        let sdr = samples.make(frame, source: nil, time: pts)!
        precondition(CMFormatDescriptionGetExtension(sdr.formatDescription!, extensionKey: masterKey) == nil)
        precondition(CMFormatDescriptionGetExtension(sdr.formatDescription!, extensionKey: lightKey) == nil)
        _ = samples.make(frame, source: format, time: pts)
        precondition(!resolveVideoColor(frame, format: nil, hdr10Bit: true).isPQ)
        print("PASS Repeated HDR metadata, frame overrides, SDR transition and immediate zero-copy samples")
        try testVideoGlow()

        guard MTLCreateSystemDefaultDevice() != nil else {
            print("SKIP HDR chart and video material (Metal unavailable)")
            return
        }
        let chart = HDRTestChart.make()!
        precondition(resolveVideoColor(chart, format: nil, hdr10Bit: true) == hdr)
        checkChart(chart)
        let video = HDRVideoOutput { _ in preconditionFailure("Apple rejected the HDR chart") }
        let material = VideoMaterial(videoRenderer: video.renderer)
        let route = HDRVideoRoute()
        let signal = HDRStreamSignal(color: hdr, tenBit: true, displayPeak: 1000)
        precondition(route.receive(signal).video == nil)
        route.select(.init(video: video, chart: chart))
        let selection = route.receive(signal)
        precondition(selection.chart === chart && selection.video?.renderer === material.videoRenderer)
        precondition(selection.video!.enqueue(chart, source: nil, time: pts))
        route.select(.init())
        let restored = route.receive(signal)
        precondition(restored.video == nil && restored.chart == nil && route.liveSignal == signal)
        print("PASS Tagged P010 chart, all 16 PQ steps, Apple Video material and return to Neo")
        checkRendererPreference(signal)
    }

    @MainActor private static func checkRendererPreference(_ signal: HDRStreamSignal) {
        let suite = "HDRComparisonTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = HDRComparison(defaults: defaults)
        first.restoreRenderer(forReferenceHDR2D: false)
        precondition(first.material == nil && first.route.receive(signal).video == nil)
        first.restoreRenderer(forReferenceHDR2D: true)
        let initialVideo = first.route.receive(signal).video!
        precondition(first.usesApple && first.material?.videoRenderer === initialVideo.renderer)
        precondition(first.route.receive(signal).glow == nil)
        let glow = first.configureGlow(scale: 1.55)
        precondition(glow != nil && first.configureGlow(scale: 2.08) === glow)
        precondition(first.route.receive(signal).glowScale == 2.08)
        precondition(first.configureGlow(scale: nil) == nil && first.route.receive(signal).glow == nil)
        first.setChart(true)
        precondition(first.configureGlow(scale: 1.55) == nil)
        first.restoreRenderer(forReferenceHDR2D: true)
        let reconnected = first.route.receive(signal)
        precondition(!first.showsChart && reconnected.chart == nil)
        precondition(reconnected.video != nil && reconnected.video !== initialVideo)
        first.handleFailure(initialVideo)
        precondition(first.usesApple && first.message == nil)
        first.chooseApple(false)
        first.reset()

        let next = HDRComparison(defaults: defaults)
        next.restoreRenderer(forReferenceHDR2D: true)
        precondition(!next.usesApple && next.route.receive(signal).video == nil)
        precondition(next.configureGlow(scale: 1.55) == nil)
        next.chooseApple(true)
        next.restoreRenderer(forReferenceHDR2D: false)
        precondition(!next.usesApple && next.material == nil)
        next.restoreRenderer(forReferenceHDR2D: true)
        precondition(next.configureGlow(scale: 1.55) != nil)
        next.handleFailure(next.route.receive(signal).video!)
        precondition(next.route.receive(signal).glow == nil)
        precondition(!next.usesApple && next.message != nil && next.route.receive(signal).video == nil)
        next.reset()

        let afterFallback = HDRComparison(defaults: defaults)
        afterFallback.restoreRenderer(forReferenceHDR2D: true)
        precondition(afterFallback.usesApple && afterFallback.message == nil && !afterFallback.showsChart)
        print("PASS Apple default, saved choices, mode changes, live reconnect and temporary fallback")
    }

    private static func checkChart(_ chart: CVPixelBuffer) {
        precondition(CVPixelBufferLockBaseAddress(chart, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(chart, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(chart, 0)!.assumingMemoryBound(to: UInt16.self)
        let uv = CVPixelBufferGetBaseAddressOfPlane(chart, 1)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(chart, 0) / 2
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(chart, 1) / 2
        let codes: [[UInt16]] = [[64, 119, 167, 195, 229, 281, 327, 377],
                                [490, 509, 545, 573, 609, 636, 674, 723]]
        for (row, values) in codes.enumerated() {
            for (column, value) in values.enumerated() {
                let x = 128 + column * 146, py = 130 + row * 154
                precondition(y[yStride * py + x] == value << 6)
                let offset = uvStride * (py / 2) + x
                precondition(uv[offset] == 512 << 6 && uv[offset + 1] == 512 << 6)
            }
        }
    }
}

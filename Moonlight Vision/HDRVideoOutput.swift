import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation
import RealityKit

/// Repeating an HDR mode notification must not clear the current mastering
/// metadata. Only a change (including removal) requires a fresh keyframe.
struct HDRStreamTags: Equatable {
    var mastering: Data?
    var light: Data?

    mutating func replaceIfChanged(_ next: Self) -> Bool {
        guard next != self else { return false }
        self = next
        return true
    }
}

/// A snapshot of the incoming signal, before any local test pattern or grading.
struct HDRStreamSignal: Equatable {
    let color: VideoColorInfo
    let tenBit: Bool
    let displayPeak: UInt16?
}

/// Only the curved 2D screen owns a route. Take a single snapshot on each
/// VideoToolbox callback so switching modes never queues work on the main thread.
final class HDRVideoRoute {
    struct Selection {
        var video: HDRVideoOutput?
        var chart: CVPixelBuffer?
        var glow: AppleVideoGlow?
        var glowScale: Float = 1.55
    }

    private let lock = NSLock()
    private var selection = Selection()
    private var signal: HDRStreamSignal?

    func select(_ newSelection: Selection) {
        lock.withLock { selection = newSelection }
    }

    func receive(_ live: HDRStreamSignal) -> Selection {
        lock.withLock {
            signal = live
            return selection
        }
    }

    var liveSignal: HDRStreamSignal? {
        lock.withLock { signal }
    }

    var output: HDRVideoOutput? { lock.withLock { selection.video } }
}

/// Wrap a decoded image in a sample without copying or re-encoding its pixels.
/// The buffer's own attachments win over the stream format, just as in Neo.
struct HDRVideoSamples {
    private var format: CMVideoFormatDescription?
    private let tags: [(CFString, CFString)] = [
        (kCVImageBufferTransferFunctionKey, kCMFormatDescriptionExtension_TransferFunction),
        (kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries),
        (kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix),
        (kCVImageBufferMasteringDisplayColorVolumeKey, kCMFormatDescriptionExtension_MasteringDisplayColorVolume),
        (kCVImageBufferContentLightLevelInfoKey, kCMFormatDescriptionExtension_ContentLightLevelInfo),
        (kCVImageBufferAmbientViewingEnvironmentKey, kCMFormatDescriptionExtension_AmbientViewingEnvironment)
    ]

    mutating func make(_ image: CVPixelBuffer, source: CMFormatDescription?, time: CMTime) -> CMSampleBuffer? {
        if let source {
            for (key, ext) in tags where !CVBufferHasAttachment(image, key) {
                if let value = CMFormatDescriptionGetExtension(source, extensionKey: ext) {
                    CVBufferSetAttachment(image, key, value, .shouldPropagate)
                }
            }
        }

        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            var next: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: nil, imageBuffer: image, formatDescriptionOut: &next
            ) == noErr else { return nil }
            format = next
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        // Moonlight paces frames. A second playback clock would add latency.
        sample.sampleAttachments[0][.displayImmediately] = kCFBooleanTrue
        return sample
    }
}

/// One renderer per RealityKit video material. Never queue a second decode,
/// block the network thread, or accumulate a backlog of late frames.
final class HDRVideoOutput {
    enum Submission { case accepted, busy, backpressure, failed }
    let renderer = AVSampleBufferVideoRenderer()
    private var samples = HDRVideoSamples()
    private let lock = NSLock()
    private var blockedSince: TimeInterval?
    private var failed = false
    private let fallback: (HDRVideoOutput) -> Void
    private let metricsLock = NSLock()
    private var droppedFrames: Int?
    private var sampling = false

    init(fallback: @escaping (HDRVideoOutput) -> Void) {
        self.fallback = fallback
    }

    func enqueue(_ image: CVPixelBuffer, source: CMFormatDescription?, time: CMTime) -> Bool {
        submit(image, source: source, time: time) == .accepted
    }

    /// Only requested by the overlay. Never block frame delivery on metrics.
    func sampleDrops() -> Int? {
        let (snapshot, pending) = metricsLock.withLock {
            let wasPending = sampling
            sampling = true
            return (droppedFrames, wasPending)
        }
        if !pending {
            renderer.loadVideoPerformanceMetrics { [weak self] metrics in
                guard let self else { return }
                self.metricsLock.withLock {
                    self.droppedFrames = metrics?.numberOfDroppedFrames
                    self.sampling = false
                }
            }
        }
        return snapshot
    }

    func submit(_ image: CVPixelBuffer, source: CMFormatDescription?, time: CMTime) -> Submission {
        guard lock.try() else { return .busy }
        defer { lock.unlock() }
        guard !failed else { return .failed }
        guard renderer.status != .failed, !renderer.requiresFlushToResumeDecoding else { return fail() }
        guard renderer.isReadyForMoreMediaData else {
            let now = ProcessInfo.processInfo.systemUptime
            if let blockedSince {
                if now - blockedSince > 0.75 { return fail() }
            } else {
                blockedSince = now
            }
            return .backpressure
        }
        blockedSince = nil
        guard let sample = samples.make(image, source: source, time: time) else { return fail() }
        renderer.enqueue(sample)
        return .accepted
    }

    private func fail() -> Submission {
        failed = true
        fallback(self)
        return .failed
    }
}

/// Only an explicit picker change persists. A stalled renderer, a mode change
/// or the end of a stream must leave the preferred renderer intact.
@MainActor
final class HDRComparison: ObservableObject {
    private static let preferenceKey = "curved.referenceHDR.useAppleVideo"
    private let defaults: UserDefaults
    let route = HDRVideoRoute()
    private var selection = HDRVideoRoute.Selection()
    private(set) var material: VideoMaterial?
    @Published private(set) var usesApple = false
    @Published private(set) var showsChart = false
    @Published private(set) var message: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Begin with live frames and a fresh renderer even on an in-place reconnect.
    func restoreRenderer(forReferenceHDR2D enabled: Bool) {
        reset()
        guard enabled else { return }
        setApple(defaults.object(forKey: Self.preferenceKey) as? Bool ?? true)
    }

    func chooseApple(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.preferenceKey)
        setApple(enabled)
    }

    func handleFailure(_ failed: HDRVideoOutput) {
        // A delayed callback from the previous stream must not switch off its replacement.
        guard selection.video === failed else { return }
        setApple(false)
        message = "Apple Video stalled. Switched to Neo for this stream."
    }

    private func setApple(_ enabled: Bool) {
        message = nil
        guard enabled != usesApple else { return }
        if enabled {
            let video = HDRVideoOutput { [weak self] failed in
                DispatchQueue.main.async { self?.handleFailure(failed) }
            }
            material = VideoMaterial(videoRenderer: video.renderer)
            selection.video = video
        } else {
            selection.video = nil
            selection.glow = nil
            material = nil
        }
        route.select(selection)
        usesApple = enabled
    }

    /// Keep the same texture while the user changes reach. Disabling lighting
    /// or switching renderers detaches the worker from future video frames.
    func configureGlow(scale: Float?) -> TextureResource? {
        guard let scale, usesApple, !showsChart else {
            if selection.glow != nil {
                selection.glow = nil
                route.select(selection)
            }
            return nil
        }
        if selection.glow == nil { selection.glow = AppleVideoGlow() }
        selection.glowScale = scale
        route.select(selection)
        return selection.glow?.texture
    }

    func setChart(_ enabled: Bool) {
        guard enabled != showsChart else { return }
        selection.chart = enabled ? HDRTestChart.make() : nil
        if enabled && selection.chart == nil {
            message = "Couldn’t create the HDR test chart."
            return
        }
        route.select(selection)
        showsChart = enabled
    }

    func reset() {
        setChart(false)
        setApple(false)
    }
}

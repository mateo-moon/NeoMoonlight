import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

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
    let renderer = AVSampleBufferVideoRenderer()
    private var samples = HDRVideoSamples()
    private let lock = NSLock()
    private var blockedSince: TimeInterval?
    private var failed = false
    private let fallback: (HDRVideoOutput) -> Void

    init(fallback: @escaping (HDRVideoOutput) -> Void) {
        self.fallback = fallback
    }

    func enqueue(_ image: CVPixelBuffer, source: CMFormatDescription?, time: CMTime) -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        guard !failed else { return false }
        guard renderer.status != .failed, !renderer.requiresFlushToResumeDecoding else { return fail() }
        guard renderer.isReadyForMoreMediaData else {
            let now = ProcessInfo.processInfo.systemUptime
            if let blockedSince {
                if now - blockedSince > 0.75 { return fail() }
            } else {
                blockedSince = now
            }
            return false
        }
        blockedSince = nil
        guard let sample = samples.make(image, source: source, time: time) else { return fail() }
        renderer.enqueue(sample)
        return true
    }

    private func fail() -> Bool {
        failed = true
        fallback(self)
        return false
    }
}

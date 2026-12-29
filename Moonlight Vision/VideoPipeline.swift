import CoreMedia
import CoreVideo
import Foundation
import RealityKit
import VideoToolbox

/// The main display link is the only consumer of the native decode queue.
/// The state lock protects running, while the poll lock excludes native teardown.
final class VideoFramePump: @unchecked Sendable {
    // Keep the watchdog and HDR refresh requests independent of UI activity.
    let queue = DispatchQueue(label: "com.neomoonlight.video-input", qos: .userInteractive)
    private let stateLock = NSLock()
    private let pollLock = NSLock()
    private var running = true

    var active: Bool { stateLock.withLock { running } }

    /// Submit inline until the queue is empty, including frames that arrive
    /// during the tick. Smoothest Video can leave one frame for the next tick.
    @MainActor
    func tick(pacing: Bool, refreshHz: Double, streamFPS: Int32,
              pending: () -> Int32, submitNext: () -> Bool) {
        guard pollLock.try() else { return }
        defer { pollLock.unlock() }
        while active && submitNext() {
            if pacing && refreshHz >= Double(streamFPS) * 0.9 && pending() == 1 { break }
        }
    }

    /// DrStop must finish the current poll/submit/complete sequence and drain
    /// recovery work before the native video queue can be destroyed.
    func stop(_ teardown: () -> Void) {
        stateLock.withLock { running = false }
        pollLock.withLock { queue.sync(execute: teardown) }
    }
}

/// Used by the display callback, then closed after the final tick drains.
/// Always parse the keyframe's HDR metadata, even when reusing the decoder.
final class VideoDecodeSession {
    private(set) var decoder: VTDecompressionSession?
    private(set) var format: CMVideoFormatDescription?
    private(set) var hardware: Bool?
    private var pixelFormat: OSType?

    enum Preparation: Equatable {
        case created, reused, failed(OSStatus)
    }

    func prepare(_ next: CMVideoFormatDescription, output: OSType, rebuild: Bool) -> Preparation {
        if !rebuild, let decoder, let format, output == pixelFormat,
           CMFormatDescriptionEqual(format, otherFormatDescription: next),
           VTDecompressionSessionCanAcceptFormatDescription(decoder, formatDescription: next) {
            return .reused
        }

        close()
        let spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: output,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: next, decoderSpecification: spec,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &created)
        guard status == noErr, let created else { return .failed(status) }
        decoder = created
        format = next
        pixelFormat = output
        var value: CFTypeRef?
        if withUnsafeMutablePointer(to: &value, {
            VTSessionCopyProperty(created, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: $0)
        }) == noErr {
            hardware = value as? Bool
        }
        return .created
    }

    func close() {
        if let decoder {
            VTDecompressionSessionWaitForAsynchronousFrames(decoder)
            VTDecompressionSessionInvalidate(decoder)
        }
        decoder = nil
        format = nil
        hardware = nil
        pixelFormat = nil
    }
}

/// Distinguish missing input, missing decoder output, and a renderer that
/// declines decoded frames. Only the decoder case needs a new keyframe.
struct VideoProgress {
    private var lastInput: TimeInterval?
    private var startupRequests = 0
    private var awaitingDecodeSince: TimeInterval?
    private var lastRequest: TimeInterval?
    private(set) var needsRebuild = false
    private(set) var hasOutput = false

    /// Only prompt a silent host at startup. Once input arrives, the
    /// decoder watchdog handles missing output with its own cooldown.
    mutating func requestStartup(after elapsed: TimeInterval, guest: Bool) -> Bool {
        guard lastInput == nil, !hasOutput, startupRequests < (guest ? 120 : 2),
              elapsed >= Double(startupRequests + 1) * 0.5 else { return false }
        startupRequests += 1
        return true
    }

    mutating func input(at time: TimeInterval) {
        if lastInput.map({ time - $0 > 0.45 }) ?? true { awaitingDecodeSince = nil }
        if awaitingDecodeSince == nil { awaitingDecodeSince = time }
        lastInput = time
    }

    mutating func decoded() { awaitingDecodeSince = nil }

    mutating func accepted() -> Bool {
        guard !hasOutput else { return false }
        hasOutput = true
        return true
    }

    mutating func failed() { needsRebuild = true }

    mutating func rebuilt(at time: TimeInterval) {
        needsRebuild = false
        awaitingDecodeSince = time
    }

    mutating func requestRecovery(at time: TimeInterval) -> Bool {
        guard let lastInput, time - lastInput < 0.45 else { return false }
        let stalled = awaitingDecodeSince.map { time - $0 >= 0.45 } ?? false
        guard needsRebuild || stalled else { return false }
        needsRebuild = true
        guard lastRequest.map({ time - $0 >= 2 }) ?? true else { return false }
        lastRequest = time
        return true
    }
}

/// Timings use local monotonic clocks only. Keep the last 240 measurements at
/// most and sort only when the stats overlay asks for its one-second snapshot.
struct VideoMeasurements {
    struct Window {
        private var values: [Double] = []
        private var index = 0

        mutating func append(_ value: Double) {
            if values.count < 240 { values.append(value) }
            else { values[index] = value }
            index = (index + 1) % 240
        }

        var p95: String {
            guard !values.isEmpty else { return "–" }
            let rank = Int(ceil(Double(values.count) * 0.95)) - 1
            return String(format: "%.1f", values.sorted()[rank])
        }
    }

    var assembly = Window()
    var waiting = Window()
    var decode = Window()
    var handoff = Window()
    var decoded = 0
    var accepted = 0
    var errors = 0
    var empty = 0
    var busy = 0
    var backpressure = 0
    var failedOutput = 0
    var sessions = 0
    var reused = 0
    var recoveries = 0
    var waitingForKeyframe = 0
    var renderer = "Waiting"
    var pixelFormat = "–"
    var hardware: Bool?
    var start = ProcessInfo.processInfo.systemUptime

    mutating func sample(at time: TimeInterval) -> Self {
        let result = self
        start = time
        decoded = 0
        accepted = 0
        return result
    }

    func summary(at time: TimeInterval, rendererDrops: Int?) -> String {
        let interval = max(0.001, time - start)
        let rates = String(format: "%.1f decoded · %.1f accepted fps",
                           Double(decoded) / interval, Double(accepted) / interval)
        let hw = hardware.map { $0 ? "HW" : "SW" } ?? "decoder ?"
        let drops = rendererDrops.map(String.init) ?? "–"
        return """
        \(renderer) · \(hw) \(pixelFormat) · \(rates)
        p95 ms · assemble \(assembly.p95) · queue \(waiting.p95) · decode \(decode.p95) · submit \(handoff.p95)
        Errors \(errors) · empty \(empty) · busy \(busy) · full \(backpressure) · failed \(failedOutput) · skipped \(waitingForKeyframe)
        Sessions \(sessions) · reused \(reused) · recovery \(recoveries) · Apple drops \(drops)
        """
    }
}

/// RealityKit adopts the queue dimensions when replace(withDrawables:) runs.
@MainActor func videoPlaceholder(hdr: Bool) throws -> TextureResource {
    let bytes = hdr ? 8 : 4
    return try TextureResource(
        dimensions: .dimensions(width: 1, height: 1),
        format: .raw(pixelFormat: hdr ? .rgba16Float : .bgra8Unorm_srgb),
        contents: .init(mipmapLevels: [.mip(data: Data(count: bytes), bytesPerRow: bytes)]))
}

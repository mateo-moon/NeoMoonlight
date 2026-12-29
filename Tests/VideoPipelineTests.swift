import CoreMedia
import CoreVideo
import Foundation
import Metal
import RealityKit
import VideoToolbox

@main enum VideoPipelineTests {
    @MainActor static func main() throws {
        testProgress()
        testPump()
        testMetrics()
        if MTLCreateSystemDefaultDevice() != nil {
            for hdr in [false, true] {
                let texture = try videoPlaceholder(hdr: hdr)
                precondition(texture.width == 1 && texture.height == 1)
                let queue = try TextureResource.DrawableQueue(.init(
                    pixelFormat: hdr ? .rgba16Float : .bgra8Unorm_srgb, width: 3840, height: 2160,
                    usage: [.renderTarget, .shaderRead], mipmapsMode: .allocateAll))
                texture.replace(withDrawables: queue)
                let frame = try queue.nextDrawable()
                precondition(texture.width == 3840 && texture.height == 2160)
                precondition(frame.texture.width == 3840 && frame.texture.height == 2160)
                precondition(frame.texture.mipmapLevelCount == 12)
                frame.present()
            }
            print("PASS SDR and HDR placeholders switch to full 4K drawables")
        } else { print("SKIP drawable test (no Metal device)") }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) {
            try testDecoder()
        } else { print("SKIP AV1 hardware decoder unavailable") }
    }

    static func testProgress() {
        var silent = VideoProgress()
        precondition(!silent.requestStartup(after: 0.4, guest: false))
        precondition(silent.requestStartup(after: 0.5, guest: false))
        precondition(silent.requestStartup(after: 1, guest: false))
        precondition(!silent.requestStartup(after: 2, guest: false))
        precondition(silent.requestStartup(after: 2, guest: true))
        silent.input(at: 2.1)
        precondition(!silent.requestStartup(after: 3, guest: true))
        var stream = VideoProgress()
        precondition(!stream.requestRecovery(at: 1))
        stream.input(at: 2)
        precondition(!stream.hasOutput && !stream.requestRecovery(at: 2.2))
        stream.input(at: 2.3)
        stream.input(at: 2.55)
        precondition(stream.requestRecovery(at: 2.55) && stream.needsRebuild)
        precondition(!stream.requestRecovery(at: 2.56))
        stream.rebuilt(at: 2.6)
        stream.decoded()
        precondition(!stream.hasOutput && !stream.needsRebuild)
        precondition(stream.accepted() && !stream.accepted())
        stream.input(at: 3)
        // No incoming frames during a network pause, no decoder reset.
        precondition(!stream.requestRecovery(at: 9))
        stream.input(at: 10)
        precondition(!stream.requestRecovery(at: 10))
        for i in 1...15 {
            let time = 10 + Double(i) * 0.1
            stream.input(at: time)
            stream.decoded() // Renderer backpressure
            precondition(!stream.requestRecovery(at: time))
        }
        stream.failed()
        precondition(stream.requestRecovery(at: 11.6))
        stream.input(at: 12)
        precondition(!stream.requestRecovery(at: 12))
        stream.input(at: 14)
        precondition(stream.requestRecovery(at: 14))
        stream.rebuilt(at: 14.1)
        stream.decoded()
        precondition(!stream.accepted()) // Only one lifecycle notification.
        let replacement = VideoProgress()
        precondition(!replacement.hasOutput && !replacement.needsRebuild)
        print("PASS startup, stalls, renderer backpressure, cooldown and first output")
    }

    @MainActor static func testPump() {
        let pump = VideoFramePump()
        for (pacing, refresh, expected) in [(true, 90.0, [1, 2]), (true, 81.0, [1, 2]),
                                            (true, 80.0, [1, 2, 3]), (false, 90.0, [1, 2, 3])] {
            var frames = [1, 2]
            var submitted: [Int] = []
            func displayTick() {
                pump.tick(pacing: pacing, refreshHz: refresh, streamFPS: 90,
                          pending: { Int32(frames.count) }) {
                    precondition(Thread.isMainThread)
                    guard !frames.isEmpty else { return false }
                    submitted.append(frames.removeFirst())
                    if submitted.count == 1 { frames.append(3) } // Arrived during submission.
                    return true
                }
            }
            displayTick()
            precondition(submitted == expected)
            displayTick()
            precondition(submitted == [1, 2, 3])
        }

        // A stop from the native worker must let the current submission finish
        // and prevent the next poll, even if the native queue is never empty.
        let completed = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let recovery = DispatchSemaphore(value: 0)
        pump.queue.async { recovery.signal() }
        var submissions = 0
        pump.tick(pacing: false, refreshHz: 90, streamFPS: 90, pending: { 2 }) {
            submissions += 1
            precondition(submissions == 1)
            DispatchQueue.global().async {
                pump.stop {
                    precondition(completed.wait(timeout: .now()) == .success)
                    precondition(recovery.wait(timeout: .now()) == .success)
                }
                stopped.signal()
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 2
            while pump.active && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            precondition(!pump.active)
            completed.signal()
            return true
        }
        precondition(stopped.wait(timeout: .now() + 2) == .success)
        pump.tick(pacing: false, refreshHz: 90, streamFPS: 90, pending: { 0 }) {
            preconditionFailure("Read the native queue after shutdown")
        }
        print("PASS inline main-thread submission, pacing, new arrivals and safe stop")
    }

    static func testMetrics() {
        var m = VideoMeasurements()
        for i in 1...480 { m.decode.append(Double(i)) }
        precondition(m.decode.p95 == "468.0")
        m.start = 100
        m.decoded = 120
        m.accepted = 116
        m.errors = 3
        let text = m.sample(at: 102).summary(at: 102, rendererDrops: nil)
        precondition(text.contains("60.0 decoded") && text.contains("58.0 accepted") && text.contains("Apple drops –"))
        precondition(m.decoded == 0 && m.accepted == 0 && m.errors == 3)
        print("PASS bounded timing window and distinct decode and renderer rates")
    }

    static func testDecoder() throws {
        // Synthetic AV1 Main 10 keyframe, eight 480-pixel vertical color bars.
        let bytes = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/av1-hdr.obu"))
        func description(_ tag: Data? = nil) -> CMFormatDescription {
            MoonlightAV1Parser.format(for: bytes, masteringDisplay: nil, contentLight: tag)!
        }
        let output = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let session = VideoDecodeSession()
        let initial = description()
        precondition(session.prepare(initial, output: output, rebuild: false) == .created)
        let original = session.decoder!
        precondition(session.hardware == true)
        for i in 0..<3 {
            if i > 0 {
                precondition(session.prepare(description(), output: output, rebuild: false) == .reused)
                precondition(session.decoder === original)
            }
            let data = try CMBlockBuffer(length: bytes.count, flags: .assureMemoryNow)
            try bytes.withUnsafeBytes { try data.replaceDataBytes(with: $0) }
            var sample: CMSampleBuffer?
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: Int64(i), timescale: 90), decodeTimeStamp: .invalid)
            precondition(CMSampleBufferCreateReady(allocator: nil, dataBuffer: data, formatDescription: initial,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
            let done = DispatchSemaphore(value: 0)
            let status = VTDecompressionSessionDecodeFrame(original, sampleBuffer: sample!,
                flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { status, _, image, _, _ in
                precondition(status == noErr)
                let frame = image!
                precondition(CVPixelBufferGetPixelFormatType(frame) == output)
                precondition(resolveVideoColor(frame, format: initial, hdr10Bit: true) ==
                    VideoColorInfo(isPQ: true, primariesType: 1, matrixType: 1))
                let bars = [[491,512,512], [520,507,515], [525,411,526], [544,408,526],
                            [345,632,509], [407,460,606], [523,445,471], [556,380,556]]
                CVPixelBufferLockBaseAddress(frame, .readOnly)
                let y = CVPixelBufferGetBaseAddressOfPlane(frame,0)!.assumingMemoryBound(to: UInt16.self)
                let uv = CVPixelBufferGetBaseAddressOfPlane(frame,1)!.assumingMemoryBound(to: UInt16.self)
                for (n, expected) in bars.enumerated() {
                    let x = n * 480 + 240
                    precondition([y[x], uv[x], uv[x+1]].map { Int($0 >> 6) } == expected)
                }
                CVPixelBufferUnlockBaseAddress(frame, .readOnly)
                done.signal()
            }
            precondition(status == noErr && done.wait(timeout: .now() + 3) == .success)
        }
        let updated = description(Data([3, 232, 1, 144]))
        precondition(session.prepare(updated, output: output, rebuild: false) == .created)
        precondition(session.decoder !== original)
        precondition(session.prepare(updated, output: output, rebuild: true) == .created)
        precondition(session.prepare(initial, output: output, rebuild: false) == .created)
        session.close()
        precondition(session.decoder == nil && session.format == nil && session.hardware == nil)
        print("PASS 4K AV1 hardware reuse, P010 samples, HDR metadata changes, forced recovery and close")
    }
}

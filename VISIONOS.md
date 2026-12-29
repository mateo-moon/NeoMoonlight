# Neo Moonlight Dev

This branch starts from [Neo Moonlight v12.2](https://github.com/NeoVectorX/NeoMoonlight/tree/v12.2). The development app uses the bundle identifier `io.github.mateo-moon.NeoMoonlight` and its own local storage. Expect to pair it once. Leave the upstream app and its paired client in place for comparison.

## Run on Vision Pro

1. Open `Moonlight.xcodeproj` in Xcode. Select the **Moonlight XrOS** scheme and a physical Apple Vision Pro running visionOS 26 or later.
2. Select your development team under **Signing & Capabilities** for the Moonlight XrOS target. Use an identifier registered to your team if needed. Keep that identifier stable between builds. The project includes Group Activities and low-latency streaming entitlements. Provisioning depends on your team and device.
3. For sustained streaming, choose **Product → Scheme → Edit Scheme → Run → Info** and set **Build Configuration** to **Release**. Build and run. If Xcode reports that the Metal compiler is missing, install the Metal Toolchain in Xcode settings.

The device build uses the arm64 [SDL2](https://github.com/RikuKunMS2/moonlight-ios-vision/blob/fb349830ac980ab73dbd653b5b9c813c3b249198/libs/SDL2/lib/visionOS/libSDL2.a) and [Opus](https://github.com/RikuKunMS2/moonlight-ios-vision/blob/fb349830ac980ab73dbd653b5b9c813c3b249198/libs/opus/lib/visionOS/libopus.a) archives from Moonlight XrOS. The UIKit decoder uses the project's Swift AV1 parser on visionOS. The original iOS and tvOS targets retain their FFmpeg paths. The simulator libraries have not been updated.

## Check the changes on a Mac

Run these commands from the repository root with Xcode selected. The tests cover color tags on AV1 streams and decoded frames, Y′CbCr conversion, simulated host responses, and video packet delivery with and without packet loss. On a Mac with Metal access, the shader test renders eight HDR10 samples through the curved screen's Reference HDR pipeline and compares the output with linear Display P3 values. The test reports a skip when Metal is unavailable. The build targets a generic device and skips signing.

```sh
Tests/run.sh
xcodebuild -project Moonlight.xcodeproj -scheme 'Moonlight XrOS' \
  -configuration Release -destination 'generic/platform=visionOS' \
  -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build
```

Both Debug and Release recover missing video packets using forward error correction (FEC). To test the recovery algorithm with simulated losses, define `LC_ENABLE_FEC_VALIDATION` in the `moonlight-common` Debug target. This test makes complete video blocks wait for extra parity packets and can saturate the receive thread at high bitrates.

On Macs with hardware AV1 decoding, the pipeline test decodes a synthetic 4K HDR keyframe three times and checks eight P010 color samples. It also checks decoder replacement on a metadata change, recovery from missing output and shutdown while a display tick is pending. The 4K drawable test requires Metal.

## Read stream performance

Choose **Show Stats** in the flat or curved stream controls. The overlay refreshes once per second.

* **Source** estimates the host frame rate from frame numbers. **Received** counts frames delivered to the decoder. **Gaps** shows missing frame numbers as a percentage of the total. A decoder refresh can cause gaps too.
* **Decoded** counts images produced by VideoToolbox. **Accepted** counts Apple Video enqueues or successful Neo drawable submissions. Headset presentation deadlines require a separate RealityKit trace.
* **p95** shows the 95th percentile in milliseconds over the last 240 measurements at each stage. **Assemble** covers first packet to complete frame. **Queue** covers time waiting for decoder submission. **Decode** ends at the VideoToolbox callback. **Submit** ends at renderer handoff.
* **Errors** counts decoder and sample failures. **Empty** counts absent or dropped decode outputs. **Busy** and **full** indicate contention or backpressure. **Failed** counts output failures. **Skipped** counts dependent frames waiting for a recovery keyframe.
* **Sessions**, **reused** and **recovery** count decoder creations, compatible keyframes and refresh requests since this stream started. **Apple drops** comes from the current Apple renderer and can lag by one sample. A dash means no reading is available.

For a device check, keep the same resolution, frame rate, bitrate, HDR settings and screen position. Compare the same scene after warm-up, open and close the controls, switch from Apple Video to Neo and back, and reconnect. Check that the selected renderer returns, the picture resumes, and the counters start fresh. The smaller placeholder and deferred drawable setup only affect resource allocation. The live video keeps its negotiated dimensions.

## Compare HDR brightness on the curved 2D screen

1. Start an HDR stream. Pause the game and open **HDR**. Turn on **Reference HDR** if needed. The live readout reports the decoded signal and the host display peak when the server supplies it. That peak describes the Windows display. It does not measure the headset.
2. Enable **HDR test chart**. The client generates a 10-bit PQ chart locally. The top row covers 0–20 nits and the bottom row covers 80–1,000 nits. Labels are source levels. The game still receives input.
3. Switch between **Neo** and **Apple Video** while keeping the environment and screen size fixed. Compare the first visible dark step, the brightness of 203, and whether 400, 600 and 1,000 remain distinct. This checks the client without relying on the game, capture or encoder.
4. Close the panel to resume live video with the selected renderer. Compare the same paused scene. If only the stream looks wrong, check the source HDR calibration, virtual display and capture settings before changing the client.

Curved 2D Reference HDR starts with **Apple Video** unless you have selected **Neo**. The app remembers your choice across streams and restarts. Other display modes leave that preference intact. Every connection starts with live video and the test chart off. If Apple Video stalls, Neo takes over and the next connection tries the saved renderer again.

Apple Video uses RealityKit's `VideoMaterial` and `AVSampleBufferVideoRenderer` with the same decoded frames. It skips Neo's full-screen Metal pass. The Mac tests check chart codes, renderer binding, frame metadata, saved preferences, reconnects and fallback.

## Reactive lighting with Apple Video

Select **Lighting → Reactive** on the curved 2D screen. Tap Reactive again to cycle through Standard, Wide, Expanded and Maximum. The HDR test chart temporarily hides the glow. The separate Starfield preset is unchanged.

Apple Video presents each frame first. A background worker samples four edge strips from selected decoded frames and paints a 192 × 108 texture behind the screen. It accepts one lighting update at a time and skips new work while busy. The lighting limit is 20 updates per second at normal temperature, 10 at fair, 5 at serious and zero at critical. These limits apply only to lighting.

Run `NEO_GLOW_BENCHMARK=1 Tests/run.sh` to time the two lighting passes with synthetic 4K HDR10 frames on a Mac. These timings exclude scene composition and video playback. On the headset, compare the same live scene with Reactive off and on, watching frame pacing and checking that the colors follow the corresponding edges.

## Check the changes on the headset

* **Curved HDR.** Start a standard 2D HDR stream. For a fresh install the curved view defaults to **HDR → Accuracy → Reference HDR**. Previously saved choices take priority. Compare a neutral ramp, skin tones and saturated highlights against Moonlight XrOS with the same host display, codec and scene. Apple Video delegates HDR presentation to the system. The Neo renderer decodes PQ to linear Display P3 with 203 nits at reference white and skips the extra grading and RealityKit post-process tone map. Turn Reference HDR off to use the original panel and filters.
* **Discovery.** Pair with one PC and relaunch with that PC offline. Bring the PC online and let discovery run. Adding the same PC by address should leave one card. Different server IDs with the same name must stay separate. If the ID at a saved address changes, verify the PC before making any change to the saved entry.
* **Pairing.** Reconnect after sleeping the headset and restarting the server with its pairing data intact. A timeout or failed certificate check should preserve the saved pairing. Select the computer to see the connection error and use **Refresh Status** after connectivity returns. A changed certificate or rejected client requires checking the host. A verified unpaired response can still start a new pairing.

These are device checks to perform after signing. The local tests do not measure headset luminance or exercise a live VibePollo server.

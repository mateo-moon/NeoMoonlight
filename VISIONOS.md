# Neo Moonlight Dev

This branch starts from [Neo Moonlight v12.2](https://github.com/NeoVectorX/NeoMoonlight/tree/v12.2). The development app uses the bundle identifier `io.github.mateo-moon.NeoMoonlight` and its own local storage. Expect to pair it once. Leave the upstream app and its paired client in place for comparison.

## Run on Vision Pro

1. Open `Moonlight.xcodeproj` in Xcode. Select the **Moonlight XrOS** scheme and a physical Apple Vision Pro running visionOS 26 or later.
2. Select your development team under **Signing & Capabilities** for the Moonlight XrOS target. Use an identifier registered to your team if needed. Keep that identifier stable between builds. The project includes Group Activities and low-latency streaming entitlements. Provisioning depends on your team and device.
3. For sustained streaming, choose **Product → Scheme → Edit Scheme → Run → Info** and set **Build Configuration** to **Release**. Build and run. If Xcode reports that the Metal compiler is missing, install the Metal Toolchain in Xcode settings.

The device build uses the arm64 [SDL2](https://github.com/RikuKunMS2/moonlight-ios-vision/blob/fb349830ac980ab73dbd653b5b9c813c3b249198/libs/SDL2/lib/visionOS/libSDL2.a) and [Opus](https://github.com/RikuKunMS2/moonlight-ios-vision/blob/fb349830ac980ab73dbd653b5b9c813c3b249198/libs/opus/lib/visionOS/libopus.a) archives from Moonlight XrOS. The UIKit decoder uses the project's Swift AV1 parser on visionOS. The original iOS and tvOS targets retain their FFmpeg paths. The simulator libraries have not been updated.

## Check the changes on a Mac

Run these commands from the repository root with Xcode selected. The tests cover color tags on AV1 streams and decoded frames, Y′CbCr conversion, simulated host responses, and video packet delivery with and without packet loss. On a Mac with Metal access, the shader test checks eight reference colors and 32 samples of white, yellow and warm highlights. It checks that bright levels stay distinct, RGB ratios are preserved and colors below reference white stay unchanged. The test reports a skip when Metal is unavailable. The build targets a generic device and skips signing.

```sh
Tests/run.sh
xcodebuild -project Moonlight.xcodeproj -scheme 'Moonlight XrOS' \
  -configuration Release -destination 'generic/platform=visionOS' \
  -onlyUsePackageVersionsFromResolvedFile CODE_SIGNING_ALLOWED=NO build
```

Both Debug and Release recover missing video packets using forward error correction (FEC). To test the recovery algorithm with simulated losses, define `LC_ENABLE_FEC_VALIDATION` in the `moonlight-common` Debug target. This test makes complete video blocks wait for extra parity packets and can saturate the receive thread at high bitrates.

## Check the changes on the headset

* **Curved HDR.** Start a standard 2D HDR stream. For a fresh install the curved view defaults to **HDR → Accuracy → Reference HDR**. Previously saved choices take priority. Compare a neutral ramp, skin tones and saturated highlights against Moonlight XrOS with the same host display, codec and scene. Reference mode decodes PQ to linear Display P3 with 203 nits at reference white. It skips Neo's extra grading and RealityKit's post-process tone map for this screen. Turn Reference HDR off to use the original panel and filters.
* **Protect Highlights.** In curved 2D Reference HDR, toggle **HDR → Accuracy → Protect Highlights** while looking at a bright light with visible detail. The default is on. When a channel exceeds reference white, the shader scales all three channels together to fit the 2× EDR target. Turn it off to compare the original linear output. The setting is saved separately from the grading presets. For bright interface text, adjust the game's HUD brightness if available.
* **Discovery.** Pair with one PC and relaunch with that PC offline. Bring the PC online and let discovery run. Adding the same PC by address should leave one card. Different server IDs with the same name must stay separate. If the ID at a saved address changes, verify the PC before making any change to the saved entry.
* **Pairing.** Reconnect after sleeping the headset and restarting the server with its pairing data intact. A timeout or failed certificate check should preserve the saved pairing. Select the computer to see the connection error and use **Refresh Status** after connectivity returns. A changed certificate or rejected client requires checking the host. A verified unpaired response can still start a new pairing.

These are device checks to perform after signing. The local tests do not measure headset luminance or exercise a live VibePollo server.

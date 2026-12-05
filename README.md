# MacCast

Experimental wireless extended display for Google Cast, macOS 14+ and Apple Silicon.

Open MacCast, select your receiver, and click **Connect**. Allow Screen Recording when macOS requests it. The default display is 1280×720 at 60 Hz. The optional 1920×1080 at 60 Hz mode requires a compatible receiver; Chromecast second generation is limited to 1080p30 or 720p60.

Connect creates a genuine extended desktop, captures that display with ScreenCaptureKit, and hardware-encodes H.264 once with VideoToolbox. A bundled Go bridge uses go2rtc's MP4 muxer to publish bounded, immutable HLS segments and keeps the Cast sender alive. The receiver is explicitly told the stream is live fMP4. No FFmpeg, Go, Homebrew or MacPorts is needed to run the app. The bundle also includes pinned go-chromecast and go2rtc executables; the standalone go2rtc server is reserved for future receiver transports and is not started for HLS.

The single MacCast menu bar icon changes only after receiver playback is confirmed. macOS may independently show its recording privacy indicator. Disconnect and Quit stop capture, the encoder, network listener and helper, release the extended display and sleep assertion, and stop the owned receiver stream. Playback interruption ends the session and allows reconnection; automatic retries are not currently enabled.

## Current limits

HLS is a compatibility path with seconds of receiver buffering, not the 80–150 ms target. The Default Media Receiver cannot simply load an arbitrary WebRTC page. A low-latency transport still requires a compatible custom receiver or a native Cast mirroring implementation. End-to-end latency needs visual measurement; receiver timestamps are only a buffering estimate.

Receiver launch requests HDMI-CEC activation where the device and television support it. A cold television wake and clamshell operation need physical testing. The idle-sleep assertion does not override macOS lid-close restrictions. CGVirtualDisplay uses undocumented APIs and may change between OS versions.

## Build and test

Developers need Xcode command-line tools and Go 1.25+. Run `bash Scripts/build.sh`; the app appears at `dist/MacCast.app`. Run transport tests using `cd Transport && go test -race ./...`. `Scripts/test-transport.py` sends an AUD-delimited Annex-B fixture to a real receiver to test sustained playback; it is a developer utility and is not bundled.

To run a hardware capture test through Launch Services: `open dist/MacCast.app --args --connect-address RECEIVER_IP`. Add `--1080p` for the higher display mode. Launching the binary directly from a terminal can assign Screen Recording permission to a different responsible application, so use the app bundle.

The bundle identifier is stable (`com.websterwh.maccast`). Set `MACCAST_SIGNING_IDENTITY` to an existing persistent signing identity to sign local builds. Without one, builds use ad-hoc signing and macOS may require permission again after a rebuild. No permission database reset or security bypass is used. Release builds are currently ad-hoc signed and not notarized.

Pushes to main run transport tests, compile and verify the application signature, and publish an experimental prerelease with a ZIP and checksum. See [release notes](RELEASE_NOTES.md) for the scope and unverified features.

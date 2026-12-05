Experimental Apple Silicon build for macOS 14+.

- Creates a 720p60 or 1080p60 extended display, captures it with ScreenCaptureKit and encodes once with VideoToolbox.
- Streams live fMP4 HLS through a bundled bridge built with go2rtc's muxer, using a persistent Google Cast sender.
- One MacCast status item changes with connection state; the macOS recording privacy indicator is controlled by macOS.
- Connect, Disconnect and Quit manage the display, encoder, listener and helper lifecycle.
- Includes go-chromecast and go2rtc; no package manager or runtime dependencies are required.

HLS is a compatibility transport with seconds of receiver buffering. The 80–150 ms goal, WebRTC/native mirroring, clamshell behavior and HDMI-CEC wake are not yet verified. 1080p60 requires a compatible receiver (second-generation Chromecast supports 1080p30 or 720p60).

Builds are ad-hoc signed unless built with a persistent signing identity. macOS may require Screen Recording permission again after an update. Keep the application in a consistent location.

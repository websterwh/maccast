import SwiftUI
import ScreenCaptureKit
import CoreMedia
import CoreGraphics
import Network
import VideoToolbox

final class Probe: NSObject, ObservableObject, SCStreamOutput {
    @Published var status = "Idle"
    @Published var devices = [String]()
    @Published var selected: String?
    @Published var connectionStatus = "Not connected"
    @Published var virtualDisplay: MCDisplay?
    @Published var connecting = false
    func createDisplay() {
        guard virtualDisplay == nil else { return }
        virtualDisplay = MCDisplay(width: 1280, height: 720)
        status = virtualDisplay == nil ? "Virtual display creation failed" : "Virtual display created"
    }
    @MainActor func removeDisplay() async {
        await stop()
        virtualDisplay = nil
    }
    private var endpoints: [String: NWEndpoint] = [:]
    private var connection: NWConnection?
    func connect() {
        guard let selected = selected, let endpoint = endpoints[selected] else { return }
        disconnect()
        let c = NWConnection(to: endpoint, using: .tcp)
        connection = c
        connectionStatus = "Connecting…"
        connecting = true
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self = self, let c = c, self.connection === c else { return }
            switch state {
            case .ready: self.connecting = false; self.connectionStatus = "Cast port reachable (streaming not implemented)"
            case .failed(let error): self.connecting = false; self.connectionStatus = error.localizedDescription
            case .waiting(let error): self.connectionStatus = error.localizedDescription
            default: break
            }
        }
        c.start(queue: .main)
    }
    func disconnect() {
        connection?.cancel()
        connection = nil
        connecting = false
        connectionStatus = "Not connected"
    }
    private var browser: NWBrowser?
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private let queue = DispatchQueue(label: "maccast.capture")
    func discover() {
        browser?.cancel()
        let b = NWBrowser(for: .bonjour(type: "_googlecast._tcp", domain: "local."), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case let .service(name, _, _, _) = result.endpoint { return name }
                return nil
            }.sorted()
            DispatchQueue.main.async {
                self?.devices = names
                self?.endpoints = Dictionary(results.compactMap { result -> (String, NWEndpoint)? in
                    if case let .service(name, _, _, _) = result.endpoint { return (name, result.endpoint) }
                    return nil
                }, uniquingKeysWith: { first, _ in first })
            }
        }
        b.start(queue: .main)
        browser = b
    }
    @MainActor func start() async {
        guard stream == nil else { return }
        status = "Requesting capture"
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == (virtualDisplay?.displayID ?? CGMainDisplayID()) }) else {
                status = "No main display"; return
            }
            let config = SCStreamConfiguration()
            config.width = 1280
            config.height = 720
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 3
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            let result = queue.sync { () -> OSStatus in
                var session: VTCompressionSession?
                let result = VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_H264, encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: { ref, _, status, _, sample in
                    guard status == noErr, let ref = ref, let sample = sample, CMSampleBufferDataIsReady(sample) else { return }
                    let owner = Unmanaged<Probe>.fromOpaque(ref).takeUnretainedValue()
                    DispatchQueue.main.async { [weak owner] in
                        guard let owner = owner, owner.stream != nil else { return }
                        owner.status = "Hardware H.264 frames received"
                    }
                }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &session)
                guard result == noErr, let session = session else { return result }
                let properties: [CFString: Any] = [
                    kVTCompressionPropertyKey_RealTime: true,
                    kVTCompressionPropertyKey_AllowFrameReordering: false,
                    kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
                    kVTCompressionPropertyKey_AverageBitRate: 4000000,
                    kVTCompressionPropertyKey_ExpectedFrameRate: 60,
                    kVTCompressionPropertyKey_MaxKeyFrameInterval: 60
                ]
                let configured = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
                guard configured == noErr else { VTCompressionSessionInvalidate(session); return configured }
                let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
                guard prepared == noErr else { VTCompressionSessionInvalidate(session); return prepared }
                encoder = session
                return noErr
            }
            guard result == noErr else { status = "Encoder setup failed: \(result)"; return }
            stream = s
            try await s.startCapture()
            status = "Capture started; waiting for frames"
        } catch { stream = nil; clearEncoder(); status = error.localizedDescription }
    }
    private func clearEncoder() {
        queue.sync {
            if let encoder = encoder { VTCompressionSessionInvalidate(encoder) }
            encoder = nil
        }
    }
    @MainActor func stop() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        clearEncoder()
        status = "Idle"
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        guard let encoder = encoder, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), duration: .invalid, frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if result != noErr {
            DispatchQueue.main.async { [weak self] in self?.status = "Encode failed: \(result)" }
        }
    }
}
@main struct MacCast: App {
    @StateObject private var probe = Probe()
    var body: some Scene {
        MenuBarExtra("MacCast", systemImage: probe.connecting ? "display.and.arrow.down" : "display") {
            Text("MacCast — diagnostic build")
            Text(probe.status)
            Button("Discover Chromecast devices") { probe.discover() }
            ForEach(probe.devices, id: \.self) { device in
                Button { probe.disconnect(); probe.selected = device } label: {
                    Label(device, systemImage: probe.selected == device ? "checkmark.circle.fill" : "display")
                }
            }
            Button("Connect (diagnostic)") { probe.connect() }.disabled(probe.selected == nil)
            Button("Disconnect") { probe.disconnect() }
            Text(probe.connectionStatus)
            Button("Create virtual display") { probe.createDisplay() }.disabled(probe.virtualDisplay != nil)
            Button("Remove virtual display") { Task { await probe.removeDisplay() } }.disabled(probe.virtualDisplay == nil)
            Button("Test local capture") { Task { await probe.start() } }
            Button("Stop capture") { Task { await probe.stop() } }
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}

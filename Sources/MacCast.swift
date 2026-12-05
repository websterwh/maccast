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
    private var addresses: [String: String] = [:]
    private var generation = UUID()
    private func cast(_ args: [String], completion: @escaping (Int32, String) -> Void) {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/go-chromecast")
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = executable
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                DispatchQueue.main.async { completion(p.terminationStatus, String(decoding: data, as: UTF8.self)) }
            } catch {
                DispatchQueue.main.async { completion(-1, error.localizedDescription) }
            }
        }
    }
    func connect() {
        guard let selected = selected, let address = addresses[selected] else { return }
        disconnect()
        let token = generation
        connecting = true
        connectionStatus = "Checking Cast receiver…"
        cast(["-a", address, "status"]) { [weak self] code, output in
            guard let self = self, self.generation == token else { return }
            self.connecting = false
            self.connectionStatus = code == 0 ? "Receiver reachable: " + output.trimmingCharacters(in: .whitespacesAndNewlines) : output
        }
    }
    func disconnect() {
        generation = UUID()
        connecting = false
        connectionStatus = "Not connected"
    }
    func discover() {
        cast(["ls"]) { [weak self] code, output in
            guard let self = self else { return }
            guard code == 0 else { self.connectionStatus = output; return }
            let regex = try! NSRegularExpression(pattern: #"device_name="([^"]+)" address="([^"]+):8009""#)
            var found: [String: String] = [:]
            for match in regex.matches(in: output, range: NSRange(output.startIndex..., in: output)) {
                guard let n = Range(match.range(at: 1), in: output), let a = Range(match.range(at: 2), in: output) else { continue }
                found[String(output[n])] = String(output[a])
            }
            self.addresses = found
            self.devices = found.keys.sorted()
            if self.selected == nil || found[self.selected!] == nil { self.selected = self.devices.first }
        }
    }
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private let queue = DispatchQueue(label: "maccast.capture")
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

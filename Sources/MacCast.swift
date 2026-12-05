import SwiftUI
import ScreenCaptureKit
import CoreMedia
import CoreGraphics
import Network

final class Probe: NSObject, ObservableObject, SCStreamOutput {
    @Published var status = "Idle"
    @Published var devices = [String]()
    private var browser: NWBrowser?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "maccast.capture")
    func discover() {
        browser?.cancel()
        let b = NWBrowser(for: .bonjour(type: "_googlecast._tcp", domain: "local."), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case let .service(name, _, _, _) = result.endpoint { return name }
                return nil
            }.sorted()
            DispatchQueue.main.async { self?.devices = names }
        }
        b.start(queue: .main)
        browser = b
    }
    @MainActor func start() async {
        guard stream == nil else { return }
        status = "Requesting capture"
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                status = "No main display"; return
            }
            let config = SCStreamConfiguration()
            config.width = 1280
            config.height = 720
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 3
            let s = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: nil)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            stream = s
            try await s.startCapture()
            status = "Capture started; waiting for frames"
        } catch { stream = nil; status = error.localizedDescription }
    }
    @MainActor func stop() async {
        if let s = stream { try? await s.stopCapture() }
        stream = nil
        status = "Idle"
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, CMSampleBufferGetImageBuffer(sampleBuffer) != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.stream === stream else { return }
            if self.status != "Receiving frames locally" { self.status = "Receiving frames locally" }
        }
    }
}
@main struct MacCast: App {
    @StateObject private var probe = Probe()
    var body: some Scene {
        MenuBarExtra("MacCast", systemImage: "display") {
            Text("MacCast — diagnostic build")
            Text(probe.status)
            Button("Discover Chromecast devices") { probe.discover() }
            ForEach(probe.devices, id: \.self) { Text($0) }
            Button("Test local capture") { Task { await probe.start() } }
            Button("Stop capture") { Task { await probe.stop() } }
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}

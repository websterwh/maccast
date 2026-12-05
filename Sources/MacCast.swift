import SwiftUI
import IOKit.pwr_mgt

enum ConnectionPhase: String {
    case disconnected, connecting, casting, stopping, failed
    var icon: String {
        switch self {
        case .disconnected: return "display"
        case .connecting, .stopping: return "display.and.arrow.down"
        case .casting: return "airplayvideo"
        case .failed: return "exclamationmark.triangle"
        }
    }
}

struct CastDevice: Identifiable {
    let name: String
    let address: String
    var id: String { address }
}

@MainActor final class Probe: ObservableObject {
    static let shared = Probe()
    @Published var phase = ConnectionPhase.disconnected { didSet { NSLog("MacCast state: %@", phase.rawValue) } }
    @Published var status = "Ready" { didSet { NSLog("MacCast: %@", status) } }
    @Published var devices = [CastDevice]()
    @Published var selected: String? = UserDefaults.standard.string(forKey: "deviceAddress")
    @Published var discovering = false
    @Published var fullHD = false
    @Published var statistics = ""
    private var display: MCDisplay?
    private var capture: CaptureEngine?
    private var bridge: Process?
    private var input: Pipe?
    private var bridgeErrors: Pipe?
    private var sessionURL: URL?
    private var action: Task<Void, Never>?
    private var assertion: IOPMAssertionID = 0
    private var transportError: String?
    private var ownsReceiver = false
    var busy: Bool { action != nil }
    private let session = URLSession(configuration: .ephemeral)

    private func command(_ arguments: [String], timeout: Double = 10) async throws -> String {
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/go-chromecast")
        let result: (Int32, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(); process.executableURL = executable; process.arguments = arguments
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
                do {
                    try process.run()
                    let watchdog = DispatchWorkItem { [weak process] in
                        guard let process = process, process.isRunning else { return }
                        process.terminate()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak process] in
                            if let process = process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit(); watchdog.cancel()
                    continuation.resume(returning: (process.terminationStatus, String(decoding: data.prefix(131072), as: UTF8.self)))
                } catch { continuation.resume(returning: (-1, error.localizedDescription)) }
            }
        }
        try Task.checkCancellation()
        guard result.0 == 0 else { throw failure(result.1.isEmpty ? "Cast command timed out or failed" : result.1) }
        return result.1.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "MacCast", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }

    func discover() {
        guard !discovering else { return }; discovering = true
        Task {
            defer { discovering = false }
            do {
                let output = try await command(["ls"])
                let regex = try NSRegularExpression(pattern: #"device_name="([^"]+)" address="([^"]+):8009""#)
                var found: [String: CastDevice] = [:]
                for match in regex.matches(in: output, range: NSRange(output.startIndex..., in: output)) {
                    guard let name = Range(match.range(at: 1), in: output), let ip = Range(match.range(at: 2), in: output) else { continue }
                    let device = CastDevice(name: String(output[name]), address: String(output[ip]))
                    found[device.address] = device
                }
                devices = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                if selected == nil || found[selected!] == nil { selected = devices.first?.address }
                if devices.isEmpty && !busy { status = "No Cast devices found. Check Wi-Fi and try again." }
            } catch { if !busy { status = error.localizedDescription } }
        }
    }

    func connect(address: String? = nil) {
        guard !busy, let address = address ?? selected else { return }
        selected = address; UserDefaults.standard.set(address, forKey: "deviceAddress")
        phase = .connecting; status = "Connecting…"; statistics = ""; transportError = nil
        action = Task {
            var errorMessage: String?
            do {
                guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
                    throw failure("Allow MacCast in System Settings → Privacy & Security → Screen Recording, then reopen MacCast.")
                }
                _ = try await command(["-a", address, "status"])
                try Task.checkCancellation()
                status = "Creating extended display…"
                let width = fullHD ? 1920 : 1280, height = fullHD ? 1080 : 720
                guard let virtual = MCDisplay(width: UInt(width), height: UInt(height)) else { throw failure("Virtual display creation failed") }
                display = virtual
                // Give WindowServer time to expose the new display to ScreenCaptureKit.
                try await Task.sleep(nanoseconds: 500_000_000)
                try await startBridge(address: address)
                ownsReceiver = true
                guard let input = input else { throw failure("Streaming input unavailable") }
                let capture = CaptureEngine(); self.capture = capture
                capture.onFailure = { [weak self] message in Task { @MainActor in self?.transportError = message } }
                status = "Capturing extended display…"
                try await capture.start(displayID: virtual.displayID, width: width, height: height, input: input.fileHandleForWriting)
                _ = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "MacCast wireless display" as CFString, &assertion)
                guard let url = sessionURL else { throw failure("Streaming URL unavailable") }
                for attempt in 0..<80 {
                    try Task.checkCancellation()
                    if let transportError = transportError { throw failure(transportError) }
                    if let (_, response) = try? await fetch(url), (response as? HTTPURLResponse)?.statusCode == 200 { break }
                    if attempt == 79 { throw failure("No encoded video reached the streaming bridge") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                status = "Starting receiver (TV wake depends on HDMI-CEC)…"
                ownsReceiver = true
                // The bridge owns a persistent Cast sender and submits a LIVE/fMP4 LOAD.
                var confirmed = 0
                for attempt in 0..<40 {
                    let receiver = try await command(["-a", address, "status"])
                    let active = receiver.contains("(PLAYING)") && receiver.contains(url.absoluteString)
                    confirmed = active ? confirmed + 1 : 0
                    if confirmed >= 3 { break }
                    if let transportError = transportError { throw failure(transportError) }
                    if attempt == 39 { throw failure("Receiver did not sustain playback: \(receiver)") }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
                phase = .casting
                status = "Casting to \(devices.first(where: { $0.address == address })?.name ?? address) · HLS"
                var failures = 0
                while true {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    if let transportError = transportError { throw failure(transportError) }
                    guard bridge?.isRunning == true else { throw failure("Streaming bridge stopped") }
                    let stats = capture.statistics()
                    statistics = "Encoded \(stats.0) frames · skipped \(stats.1)"
                    let receiver = try await command(["-a", address, "status"])
                    guard receiver.contains(url.absoluteString) else { throw failure("Receiver ended or switched away from MacCast") }
                    if receiver.contains("(PLAYING)") { failures = 0; phase = .casting }
                    else { failures += 1; phase = .connecting }
                    if failures >= 5 { throw failure("Receiver playback stalled") }
                }
            } catch is CancellationError { } catch { errorMessage = error.localizedDescription }
            await cleanup(address: address)
            phase = errorMessage == nil ? .disconnected : .failed
            status = errorMessage ?? "Disconnected"
            action = nil
        }
    }

    private func fetch(_ url: URL) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url); request.timeoutInterval = 2
        return try await session.data(for: request)
    }
    private func startBridge(address: String) async throws {
        let process = Process()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MacCastTransport")
        process.arguments = ["-receiver", address, "-token", UUID().uuidString.replacingOccurrences(of: "-", with: "")]
        let input = Pipe(), output = Pipe()
        let errors = Pipe()
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        try process.run(); self.bridge = process; self.input = input
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        bridgeErrors = errors
        errors.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let data = handle.availableData
            guard !data.isEmpty, let owner = self, let runningProcess = process else { return }
            let message = String(decoding: data.prefix(4096), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                guard owner.bridge === runningProcess else { return }
                owner.transportError = message
            }
        }
        let timeout = DispatchWorkItem { [weak process] in if let process = process, process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: timeout)
        // Transport prints exactly one small readiness line before consuming frames.
        let data: Data = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: output.fileHandleForReading.availableData) }
        }
        timeout.cancel()
        try Task.checkCancellation()
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: String], let raw = object["url"], let url = URL(string: raw) else { throw failure("Could not start streaming listener") }
        sessionURL = url
    }

    func disconnect() { if busy { phase = .stopping; status = "Disconnecting…"; action?.cancel() } }
    func shutdown() async { disconnect(); await action?.value }
    private func cleanup(address: String) async {
        let ownedURL = sessionURL?.absoluteString
        // Stop the pipe reader first so no writer can block capture teardown.
        if let bridge = bridge, bridge.isRunning { bridge.terminate() }
        bridge = nil
        bridgeErrors?.fileHandleForReading.readabilityHandler = nil
        try? bridgeErrors?.fileHandleForReading.close(); bridgeErrors = nil
        await capture?.stop(); capture = nil
        try? input?.fileHandleForWriting.close(); input = nil
        display = nil; sessionURL = nil
        if assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        if ownsReceiver {
            // A fresh task permits cleanup even when the connection task was cancelled.
            await Task { @MainActor in
                // Avoid stopping someone else's media if they took over the receiver.
                if let ownedURL = ownedURL, let state = try? await command(["-a", address, "status"], timeout: 3), state.contains(ownedURL) {
                    _ = try? await command(["-a", address, "stop"], timeout: 3)
                }
            }.value
        }
        ownsReceiver = false
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminating = false
    private var signals = [DispatchSourceSignal]()
    private var lockFD: Int32 = -1
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent accidental duplicate launches from creating duplicate status items.
        let lockURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.websterwh.maccast.instance")
        lockFD = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { NSApplication.shared.terminate(nil); return }
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApplication.shared.terminate(nil) }
            source.resume(); signals.append(source)
        }
        Probe.shared.discover()
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "--connect-address"), args.indices.contains(i+1) {
            Probe.shared.fullHD = args.contains("--1080p")
            Probe.shared.connect(address: args[i+1])
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Probe.shared.busy else { return .terminateNow }
        guard !terminating else { return .terminateCancel }
        terminating = true
        // Cancel this request and retry after cleanup. terminateLater enters a
        // nested AppKit loop which can starve main-actor work on macOS 14.
        Task { await Probe.shared.shutdown(); sender.terminate(nil) }
        return .terminateCancel
    }
}

@main struct MacCast: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var probe = Probe.shared
    var body: some Scene {
        // One status item for every state. macOS may also show its own privacy indicator.
        MenuBarExtra("MacCast", systemImage: probe.phase.icon) {
            Text(probe.status)
            if !probe.statistics.isEmpty { Text(probe.statistics) }
            Divider()
            Button(probe.discovering ? "Discovering…" : "Discover devices") { probe.discover() }.disabled(probe.discovering)
            ForEach(probe.devices) { device in
                Button { probe.selected = device.address } label: {
                    Label(device.name, systemImage: probe.selected == device.address ? "checkmark.circle.fill" : "display")
                }.disabled(probe.busy)
            }
            Toggle("1080p60 (requires compatible receiver)", isOn: $probe.fullHD).disabled(probe.busy)
            Text("Default: 720p60 · HLS has playback delay")
            Button("Connect") { probe.connect() }.disabled(probe.selected == nil || probe.busy)
            Button("Disconnect") { probe.disconnect() }.disabled(!probe.busy || probe.phase == .stopping)
            if probe.phase == .failed {
                Button("Screen Recording settings…") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
            }
            Divider()
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
    }
}

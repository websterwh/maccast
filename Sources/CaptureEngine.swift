import Foundation
import ScreenCaptureKit
import VideoToolbox

// Capture and encode on a private queue; at most three frames may await pipe IO.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "maccast.capture")
    private let writer = DispatchQueue(label: "maccast.video-writer")
    private let slots = DispatchSemaphore(value: 3)
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var timer: DispatchSourceTimer?
    private var image: CVPixelBuffer?
    private var input: FileHandle?
    private var origin = CMTime.zero
    private var lastKeyframe = -1.0
    private(set) var frames = 0
    private(set) var skipped = 0
    var onFailure: ((String) -> Void)?

    @MainActor func start(displayID: CGDirectDisplayID, width: Int, height: Int, input: FileHandle) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "MacCast", code: 1, userInfo: [NSLocalizedDescriptionKey: "Virtual display is not available to ScreenCaptureKit"])
        }
        let config = SCStreamConfiguration()
        config.width = width; config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let capture = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let result: OSStatus = queue.sync {
            self.input = input; frames = 0; skipped = 0; image = nil; lastKeyframe = -1
            var session: VTCompressionSession?
            let code = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: { ref, _, code, flags, sample in
                guard let ref = ref else { return }
                let owner = Unmanaged<CaptureEngine>.fromOpaque(ref).takeUnretainedValue()
                guard code == noErr, !flags.contains(.frameDropped), let sample = sample else { owner.slots.signal(); return }
                owner.write(sample)
            }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &session)
            guard code == noErr, let session = session else { return code }
            let properties: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
                kVTCompressionPropertyKey_AverageBitRate: width == 1920 ? 7000000 : 4000000,
                kVTCompressionPropertyKey_ExpectedFrameRate: 60,
                kVTCompressionPropertyKey_MaxKeyFrameInterval: 30,
                kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0.5
            ]
            let configured = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
            guard configured == noErr else { VTCompressionSessionInvalidate(session); return configured }
            let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
            guard prepared == noErr else { VTCompressionSessionInvalidate(session); return prepared }
            encoder = session
            return noErr
        }
        guard result == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(result)) }
        stream = capture
        do { try await capture.startCapture() } catch { await stop(); throw error }
        queue.sync {
            origin = CMClockGetTime(CMClockGetHostTimeClock())
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.encode() }
            self.timer = timer; timer.resume()
        }
    }

    private func encode() {
        guard let encoder = encoder, let image = image else { return }
        guard slots.wait(timeout: .now()) == .success else { skipped += 1; return }
        let time = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), origin)
        let seconds = CMTimeGetSeconds(time)
        let key = lastKeyframe < 0 || seconds - lastKeyframe >= 0.48
        if key { lastKeyframe = seconds }
        let properties = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: image, presentationTimeStamp: CMTimeAdd(time, CMTime(value: 1500, timescale: 90000)), duration: CMTime(value: 1, timescale: 60), frameProperties: properties, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if result != noErr { slots.signal(); onFailure?("Hardware encode failed: \(result)") }
    }

    private func write(_ sample: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sample), let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { slots.signal(); return }
        var payload = Data()
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        if key {
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                var headerLength: Int32 = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &headerLength) == noErr, let pointer = pointer, headerLength == 4 else { slots.signal(); return }
                var length = UInt32(size).bigEndian
                withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
                payload.append(pointer, count: size)
            }
        }
        let size = CMBlockBufferGetDataLength(block)
        var bytes = Data(count: size)
        let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }
        guard copied == noErr else { slots.signal(); return }
        payload.append(bytes)
        let time = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), timescale: 90000, method: .default).value
        var pts = UInt32(truncatingIfNeeded: time).bigEndian
        var length = UInt32(payload.count).bigEndian
        var record = Data()
        withUnsafeBytes(of: &pts) { record.append(contentsOf: $0) }
        withUnsafeBytes(of: &length) { record.append(contentsOf: $0) }
        record.append(payload)
        writer.async { [self] in
            defer { slots.signal() }
            do { try input?.write(contentsOf: record) } catch { onFailure?("Streaming bridge closed: \(error.localizedDescription)") }
        }
        queue.async { [weak self] in self?.frames += 1 }
    }

    @MainActor func stop() async {
        queue.sync { timer?.cancel(); timer = nil }
        if let stream = stream { try? await stream.stopCapture() }
        stream = nil
        queue.sync {
            if let encoder = encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(encoder) }
            encoder = nil; image = nil
        }
        // The owner terminates the bridge before stop, unblocking any pipe write.
        writer.sync { try? input?.close(); input = nil }
    }

    func statistics() -> (Int, Int) { queue.sync { (frames, skipped) } }
    func stream(_ stream: SCStream, didStopWithError error: Error) { onFailure?(error.localizedDescription) }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let image = CMSampleBufferGetImageBuffer(sample) else { return }
        self.image = image
    }
}

import VideoToolbox

enum VideoCodec: String, CaseIterable {
    case h264
    case hevc

    var title: String { self == .h264 ? "H.264" : "HEVC" }
}

/// Hardware H.264 encoder tuned for real-time: low-latency rate control, no B-frames, keyframes on demand.
final class VideoEncoder {
    /// Annex B access unit, keyframe flag, capture time in microseconds. Called on a VideoToolbox thread.
    var onEncodedFrame: ((Data, Bool, UInt64) -> Void)?
    /// Reports the real VideoToolbox session result after a format/codec change.
    var onSessionCreated: ((Bool, VideoCodec, Int32, Int32, Int, Int) -> Void)?
    /// Measured compressed frames emitted by VideoToolbox, not the requested encoder cadence.
    var onEncodedMetrics: ((Double, Int) -> Void)?

    private static let startCode: [UInt8] = [0, 0, 0, 1]

    private let lock = NSLock()
    private let metricsLock = NSLock()
    private var metricsStart = ProcessInfo.processInfo.systemUptime
    private var metricsFrames = 0
    private var metricsFailures = 0
    private var metricsInFlight = 0
    private let maximumInFlightFrames = 3
    private var session: VTCompressionSession?
    private var size = (width: Int32(0), height: Int32(0))
    private var fps = 30
    private var bitrate = 10_000_000
    private var bitrateChanged = false
    private var keyframeRequested = false
    private var needsReset = false
    private var codec: VideoCodec = .h264
    /// Invalidates callbacks from an encoder session after a codec/preset change.
    private var generation: UInt64 = 0
    private var outputSuspended = false

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    /// New settings take effect on the next frame (the session is rebuilt there, off the main thread:
    /// tearing down a busy 4K session can block for seconds and the system kills apps that hang).
    func configure(fps: Int, bitrate: Int, codec: VideoCodec = .h264) {
        lock.withLock {
            self.fps = fps
            self.bitrate = bitrate
            self.codec = codec
            generation &+= 1
            outputSuspended = false
            bitrateChanged = false
            needsReset = true
        }
    }

    /// Prevents old-codec frames escaping while the PC is being told about a codec change.
    func suspendOutputForReconfiguration() {
        lock.withLock {
            generation &+= 1
            outputSuspended = true
        }
    }

    /// Changes the target bitrate of the running session without a keyframe (adaptive bitrate).
    /// Applied on the encoding thread so the main thread never blocks on `VTSessionSetProperty`.
    func setBitrate(_ bitrate: Int) {
        lock.withLock {
            guard self.bitrate != bitrate else { return }
            self.bitrate = bitrate
            bitrateChanged = true
        }
    }

    func requestKeyframe() {
        lock.withLock { keyframeRequested = true }
    }

    func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        let pending: (VTCompressionSession?, Bool, Int?, VTCompressionSession?, VideoCodec, UInt64,
                      (Int32, Int32, Int, Int, Bool)?)? = lock.withLock {
            guard !outputSuspended else { return nil }
            // Rotation changes the buffer size: rebuild so the stream carries the new SPS.
            var retired: VTCompressionSession?
            var created: (Int32, Int32, Int, Int, Bool)?
            if self.session == nil || needsReset || size.width != width || size.height != height {
                retired = takeSession()
                needsReset = false
                bitrateChanged = false
                self.session = makeSession(width: width, height: height)
                size = (width, height)
                keyframeRequested = true
                created = (width, height, fps, bitrate, self.session != nil)
            }
            let updatedBitrate = bitrateChanged ? bitrate : nil
            bitrateChanged = false
            defer { keyframeRequested = false }
            return (self.session, keyframeRequested, updatedBitrate, retired, codec, generation, created)
        }
        guard let pending else { return }
        let (session, forceKeyframe, newBitrate, retired, frameCodec, frameGeneration, created) = pending
        if let created {
            onSessionCreated?(created.4, frameCodec, created.0, created.1, created.2, created.3)
        }
        if let retired { VTCompressionSessionInvalidate(retired) } // outside the lock: may wait for frames in flight
        guard let session else { return }
        let reserved = metricsLock.withLock { () -> Bool in
            guard metricsInFlight < maximumInFlightFrames else {
                metricsFailures += 1
                return false
            }
            metricsInFlight += 1
            return true
        }
        guard reserved else { return }
        if let newBitrate {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: newBitrate as CFNumber)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                                 value: [newBitrate * 3 / 2 / 8, 1] as CFArray)
        }

        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: properties,
                                                     infoFlagsOut: nil) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            self.metricsLock.withLock { self.metricsInFlight = max(0, self.metricsInFlight - 1) }
            guard status == noErr, let sampleBuffer else {
                self.recordEncodeFailure()
                return
            }
            self.deliver(sampleBuffer, codec: frameCodec, generation: frameGeneration)
        }
        if status == kVTInvalidSessionErr { // happens after the app returns from background
            metricsLock.withLock { metricsInFlight = max(0, metricsInFlight - 1) }
            if let retired = lock.withLock({ takeSession() }) { VTCompressionSessionInvalidate(retired) }
        } else if status != noErr {
            metricsLock.withLock { metricsInFlight = max(0, metricsInFlight - 1) }
            recordEncodeFailure()
        }
    }

    // Must be called with `lock` held. The caller invalidates the returned session after unlocking.
    private func takeSession() -> VTCompressionSession? {
        defer {
            session = nil
            size = (0, 0)
        }
        return session
    }

    // Must be called with `lock` held.
    private func makeSession(width: Int32, height: Int32) -> VTCompressionSession? {
        var session: VTCompressionSession?
        // This is a real-time webcam pipeline: require Apple's hardware encoder rather than
        // silently falling back to software and then reporting the requested frame rate as achieved.
        let hardwareLowLatency = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ] as CFDictionary
        let hardwareOnly = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
        ] as CFDictionary
        var status = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                                codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                                                encoderSpecification: hardwareLowLatency,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if status != noErr {
            status = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                                codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                                                encoderSpecification: hardwareOnly,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard status == noErr, let session else { return nil }

        func set(_ key: CFString, _ value: CFTypeRef) {
            VTSessionSetProperty(session, key: key, value: value)
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse) // no B-frames
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
        set(kVTCompressionPropertyKey_ProfileLevel, codec == .h264 ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        set(kVTCompressionPropertyKey_DataRateLimits, [bitrate * 3 / 2 / 8, 1] as CFArray) // bytes per second cap
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        // Rare periodic keyframes; the receiver asks for one whenever it (re)connects.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 4) as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 4 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    /// AVCC (length-prefixed NAL units) → Annex B (start codes), SPS/PPS in front of keyframes.
    private func deliver(_ sampleBuffer: CMSampleBuffer, codec frameCodec: VideoCodec, generation frameGeneration: UInt64) {
        // VT callbacks can arrive after a codec switch. Never send stale H.264 frames after
        // the PC has been told to initialize its HEVC decoder (or vice versa).
        guard lock.withLock({ generation == frameGeneration }) else { return }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true

        let length = CMBlockBufferGetDataLength(dataBuffer)
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copyStatus == noErr else { return }

        var annexB = Data(capacity: length + 64)
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            appendParameterSets(of: format, codec: frameCodec, to: &annexB)
        }
        avcc.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            while offset + 4 <= length {
                let nalLength = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16
                    | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                offset += 4
                guard nalLength > 0, offset + nalLength <= length else { break }
                annexB.append(contentsOf: Self.startCode)
                annexB.append(bytes.baseAddress! + offset, count: nalLength)
                offset += nalLength
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros = pts.isValid ? UInt64(max(0, pts.seconds) * 1_000_000) : 0
        recordEncodedFrame()
        onEncodedFrame?(annexB, isKeyframe, ptsMicros)
    }

    private func recordEncodedFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        let report: (Double, Int)? = metricsLock.withLock {
            metricsFrames += 1
            let elapsed = now - metricsStart
            guard elapsed >= 1 else { return nil }
            let value = (Double(metricsFrames) / elapsed, metricsFailures)
            metricsFrames = 0
            metricsFailures = 0
            metricsStart = now
            return value
        }
        if let report { onEncodedMetrics?(report.0, report.1) }
    }

    private func recordEncodeFailure() {
        metricsLock.withLock { metricsFailures += 1 }
    }

    private func appendParameterSets(of format: CMFormatDescription, codec frameCodec: VideoCodec, to data: inout Data) {
        var count = 0
        let status: OSStatus
        if frameCodec == .h264 {
            status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        } else {
            status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        guard status == noErr else { return }
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let result: OSStatus
            if frameCodec == .h264 {
                result = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            } else {
                result = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            }
            guard result == noErr, let pointer else { continue }
            data.append(contentsOf: Self.startCode)
            data.append(pointer, count: size)
        }
    }
}

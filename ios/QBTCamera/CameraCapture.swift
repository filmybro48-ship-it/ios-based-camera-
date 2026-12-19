import AVFoundation

enum CaptureError: LocalizedError {
    case cameraUnavailable
    case cannotAddInput
    case cannotAddOutput
    case cinematicUnavailable(String)
    case formatUnavailable

    var errorDescription: String? {
        switch self {
        case .cameraUnavailable: "Camera unavailable."
        case .cannotAddInput, .cannotAddOutput: "Couldn't set up the camera."
        case .cinematicUnavailable(let reason): "Cinematic unavailable: \(reason)"
        case .formatUnavailable: "This camera doesn't support the selected resolution and frame rate."
        }
    }
}

/// Owns the AVCaptureSession and hands raw NV12 frames to `onFrame` with no extra copies,
/// and (when enabled) microphone audio to `onAudio`.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureDepthDataOutputDelegate, AVCaptureMetadataOutputObjectsDelegate {
    let session = AVCaptureSession()

    /// Called on the video queue for every captured frame.
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onError: ((Error) -> Void)?
    /// Called on the session queue after every (re)configuration, e.g. to send capabilities to the PC.
    var onConfigured: ((AVCaptureDevice, CameraLens, Bool, Bool) -> Void)?
    /// Microphone sample buffers (~20 ms each), called on the audio queue.
    var onAudio: ((CMSampleBuffer) -> Void)?
    /// Depth maps (LiDAR / TrueDepth) while depth is on, nil when it turns off. Called on the depth queue.
    var onDepth: ((AVDepthData?) -> Void)?
    /// Hardware ISP face rectangles (normalized 0…1, bottom-left origin) on the video queue, or nil if ISP face detection is inactive.
    var onFaces: (([CGRect]?) -> Void)?
    /// Measured sensor-output rate and AVFoundation dropped-frame count, independent of encoder/PC FPS.
    var onCaptureMetrics: ((Double, Int) -> Void)?


    private let sessionQueue = DispatchQueue(label: "qbt.camera.session")
    private let videoQueue = DispatchQueue(label: "qbt.camera.video", qos: .userInteractive)
    // Metadata is not on the sample-buffer callback queue: face rectangles must never
    // delay delivery of the next 4K frame.
    private let metadataQueue = DispatchQueue(label: "qbt.camera.metadata", qos: .userInitiated)
    /// Capture callbacks only retain and enqueue buffers. Vision/Core Image/encoding never run on AVFoundation's callback queue.
    private let frameProcessingQueue = DispatchQueue(label: "qbt.camera.processing", qos: .userInteractive)
    private let framePipelineLock = NSLock()
    private var processingFramesInFlight = 0
    private var metricWindowStart = CACurrentMediaTime()
    private var metricFrames = 0
    private var metricDroppedFrames = 0
    private var metricAVFoundationDrops = 0
    private var metricHandoffDrops = 0
    private let output = AVCaptureVideoDataOutput()
    private let metadataOutput = AVCaptureMetadataOutput()
    private let videoSizeLock = NSLock()
    private var videoSize = CGSize.zero
    private var input: AVCaptureDeviceInput?
    private let depthOutput = AVCaptureDepthDataOutput()
    private let depthQueue = DispatchQueue(label: "qbt.camera.depth", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "qbt.camera.audio", qos: .userInteractive)
    // The microphone has its own session: iOS stops the camera session when the app goes to the
    // background, while an audio-only session keeps running there (background audio mode).
    private let audioSession = AVCaptureSession()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var audioInput: AVCaptureDeviceInput?
    private var lens = CameraLens.wide
    private var orientation = VideoOrientation.auto
    private var frontFramingLandscape = false
    private var cinematicActive = false
    private var depthActive = false
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var pressureObservation: NSKeyValueObservation?
    /// Requested frame cadence. Pressure is reported separately; it never silently rewrites this target.
    private var presetFPS = 30
    private var pendingApertureUpdate: DispatchWorkItem?
    private let frameClock = NSLock()
    private var lastFrameTime = CACurrentMediaTime()
    private var lastRestart = 0.0

    override init() {
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        // Native format of the sensor and the hardware encoder: no conversion anywhere.
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.setSampleBufferDelegate(self, queue: videoQueue)
        // Only the microphone session may own the app's audio session (it keeps running in the background).
        session.automaticallyConfiguresApplicationAudioSession = false
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError),
                                               name: AVCaptureSession.runtimeErrorNotification, object: session)
        // A phone call, Siri or another app taking the camera interrupts the session; when that's over,
        // pick up again instead of staying frozen.
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded),
                                               name: AVCaptureSession.interruptionEndedNotification, object: session)
    }

    /// Applies camera/quality/orientation and starts the session; safe to call again to reconfigure.
    /// `depth`: use the LiDAR / TrueDepth version of the lens when the format allows it.
    func start(lens: CameraLens, preset: StreamPreset, orientation: VideoOrientation, depth: Bool = false,
               cinematic: Bool = false, frontFramingLandscape: Bool = false) {
        sessionQueue.async { [self] in
            pendingApertureUpdate?.cancel()
            pendingApertureUpdate = nil
            self.orientation = orientation
            self.frontFramingLandscape = frontFramingLandscape
            do {
                try configure(lens: lens, preset: preset, depth: depth && !cinematic, cinematic: cinematic)
            } catch {
                onError?(error)
                return
            }
            applyInitialFrontFraming(lens: lens)
        }
    }

    /// Adds or removes the microphone. Microphone permission must already be granted.
    func setAudioEnabled(_ enabled: Bool) {
        sessionQueue.async { [self] in
            if enabled {
                if audioInput == nil {
                    audioSession.beginConfiguration()
                    if let microphone = AVCaptureDevice.default(for: .audio),
                       let newInput = try? AVCaptureDeviceInput(device: microphone),
                       audioSession.canAddInput(newInput) {
                        audioSession.addInput(newInput)
                        audioInput = newInput
                    }
                    if !audioSession.outputs.contains(audioOutput), audioSession.canAddOutput(audioOutput) {
                        audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
                        audioSession.addOutput(audioOutput)
                    }
                    audioSession.commitConfiguration()
                }
                if audioInput != nil, !audioSession.isRunning { audioSession.startRunning() }
            } else {
                if audioSession.isRunning { audioSession.stopRunning() }
                if let audioInput {
                    audioSession.beginConfiguration()
                    audioSession.removeInput(audioInput)
                    audioSession.commitConfiguration()
                    self.audioInput = nil
                }
            }
        }
    }

    /// Runs `body` on the session queue with the active device locked for configuration.
    func withDevice(_ body: @escaping (AVCaptureDevice, Bool) -> Void) {
        sessionQueue.async { [self] in
            guard let device = input?.device else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                onError?(error)
                return
            }
            let cinematic: Bool
            if #available(iOS 26.0, *), let activeInput = input {
                cinematic = activeInput.isCinematicVideoCaptureEnabled
            } else {
                cinematic = false
            }
            body(device, cinematic)
            device.unlockForConfiguration()
        }
    }

    /// Runs `body` on the session queue with the active device (read-only access).
    func readDevice(_ body: @escaping (AVCaptureDevice, CameraLens) -> Void) {
        sessionQueue.async { [self] in
            guard let device = input?.device else { return }
            body(device, lens)
        }
    }

    /// Set the native Cinematic simulated aperture (not a physical iris).
    func setSimulatedAperture(_ value: Double) {
        sessionQueue.async { [self] in
            pendingApertureUpdate?.cancel()
            let update = DispatchWorkItem { [weak self] in
                guard let self, #available(iOS 26.0, *), let activeInput = self.input,
                      activeInput.isCinematicVideoCaptureEnabled else { return }
                let format = activeInput.device.activeFormat
                let minimum = format.minSimulatedAperture
                let maximum = format.maxSimulatedAperture
                guard minimum > 0, maximum >= minimum, value.isFinite else { return }

                // Apple requires simulatedAperture to be assigned before Cinematic capture
                // starts. Stop the running session once after slider input settles, clamp
                // against the exact active format, then restart the same capture graph.
                let wasRunning = self.session.isRunning
                if wasRunning { self.session.stopRunning() }
                activeInput.simulatedAperture = Float(value).clamped(minimum, maximum)
                if wasRunning { self.session.startRunning() }
                self.pendingApertureUpdate = nil
            }
            pendingApertureUpdate = update
            // The Windows slider sends continuous values while dragging. Coalesce them so
            // a single release-like update restarts the AVFoundation session only once.
            sessionQueue.asyncAfter(deadline: .now() + 0.16, execute: update)
        }
    }

    /// Read the real aperture value and range from the active Cinematic input.
    func readCinematicAperture(_ body: @escaping (Double, Double, Double, Bool) -> Void) {
        sessionQueue.async { [self] in
            guard #available(iOS 26.0, *), let activeInput = input else {
                body(2, 2, 16, false)
                return
            }
            let format = activeInput.device.activeFormat
            let minimum = format.minSimulatedAperture
            let maximum = format.maxSimulatedAperture
            let rangeIsValid = minimum > 0 && maximum >= minimum
            body(Double(activeInput.simulatedAperture),
                 rangeIsValid ? Double(minimum) : 2,
                 rangeIsValid ? Double(maximum) : 2,
                 activeInput.isCinematicVideoCaptureEnabled && rangeIsValid)
        }
    }

    func setOrientation(_ orientation: VideoOrientation) {
        sessionQueue.async { [self] in
            self.orientation = orientation
            applyRotation(orientation.fixedAngle ?? rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 0)
        }
    }

    /// Apply the Center Stage front sensor's native aspect-ratio crop without rotating the phone.
    func setFrontFraming(landscape: Bool, completion: ((Bool) -> Void)? = nil) {
        sessionQueue.async { [self] in
            guard session.isRunning, #available(iOS 26.0, *), lens == .front,
                  let device = input?.device,
                  device.position == .front,
                  device.deviceType == .builtInUltraWideCamera,
                  supportsDynamicFrontFraming(device.activeFormat) else {
                completion?(false)
                return
            }
            applyDynamicFrontFraming(device: device, landscape: landscape, completion: completion)
        }
    }

    /// Apple ties setDynamicAspectRatio's completion timestamp to the first buffer
    /// using the new crop. Start the session before requesting the initial crop;
    /// waiting for that callback before startRunning can leave the camera/UI stuck.
    private func applyInitialFrontFraming(lens: CameraLens) {
        if !session.isRunning { session.startRunning() }
        guard #available(iOS 26.0, *), lens == .front,
              let device = input?.device,
              device.deviceType == .builtInUltraWideCamera,
              supportsDynamicFrontFraming(device.activeFormat) else {
            if let device = input?.device {
                onConfigured?(device, lens, depthActive, cinematicActive)
            }
            return
        }

        applyDynamicFrontFraming(device: device, landscape: frontFramingLandscape) { [weak self] _ in
            guard let self else { return }
            if let activeDevice = self.input?.device {
                self.onConfigured?(activeDevice, lens, self.depthActive, self.cinematicActive)
            }
        }
    }

    @available(iOS 26.0, *)
    private func supportsDynamicFrontFraming(_ format: AVCaptureDevice.Format) -> Bool {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return dimensions.width == dimensions.height
            && format.supportedDynamicAspectRatios.contains(.ratio9x16)
            && format.supportedDynamicAspectRatios.contains(.ratio16x9)
    }

    @available(iOS 26.0, *)
    private func applyDynamicFrontFraming(device: AVCaptureDevice, landscape: Bool,
                                          completion: ((Bool) -> Void)?) {
        let ratio: AVCaptureDevice.AspectRatio = landscape ? .ratio16x9 : .ratio9x16
        if device.dynamicAspectRatio == ratio {
            frontFramingLandscape = landscape
            completion?(true)
            return
        }
        do {
            try device.lockForConfiguration()
        } catch {
            onError?(error)
            completion?(false)
            return
        }

        // Hold the exclusive configuration lock until AVFoundation confirms the first
        // sample buffer at the new crop, as required by Apple's Center Stage API.
        device.setDynamicAspectRatio(ratio) { [weak self] _, error in
            device.unlockForConfiguration()
            guard let self else { completion?(false); return }
            self.sessionQueue.async {
                if let error {
                    self.onError?(error)
                    completion?(false)
                    return
                }
                guard device.dynamicAspectRatio == ratio else {
                    self.onError?(CaptureError.cameraUnavailable)
                    completion?(false)
                    return
                }
                self.frontFramingLandscape = landscape
                let angle = self.orientation.fixedAngle
                    ?? self.rotationCoordinator?.videoRotationAngleForHorizonLevelCapture
                    ?? 0
                self.applyRotation(angle)
                completion?(true)
            }
        }
    }

    /// Camera and microphone off (the app went to the background); resume() turns them back on.
    func stop() {
        sessionQueue.async { [self] in
            pendingApertureUpdate?.cancel()
            pendingApertureUpdate = nil
            if session.isRunning { session.stopRunning() }
            if audioSession.isRunning { audioSession.stopRunning() }
        }
    }

    func resume() {
        sessionQueue.async { [self] in
            if !session.isRunning && input != nil { session.startRunning() }
            if !audioSession.isRunning && audioInput != nil { audioSession.startRunning() }
        }
    }

    @objc private func sessionInterruptionEnded() {
        sessionQueue.async { [self] in
            if !session.isRunning && input != nil { session.startRunning() }
        }
    }

    /// Called about once a second while streaming: if no frame arrived for a while although the camera
    /// should be running (thermal shutdown, a stuck session), restart it.
    func ensureRunning() {
        sessionQueue.async { [self] in
            guard input != nil, !session.isInterrupted else { return }
            let now = CACurrentMediaTime()
            let silent = now - frameClock.withLock { lastFrameTime }
            guard !session.isRunning || silent > 3, now - lastRestart > 5 else { return }
            lastRestart = now
            print("QBT: camera silent for \(Int(silent)) s, restarting")
            if session.isRunning { session.stopRunning() }
            session.startRunning()
            frameClock.withLock { lastFrameTime = now }
        }
    }

    /// Report pressure, but never silently rewrite a requested frame rate to a lower cadence.
    /// The measured capture/encode counters tell the user when the device can no longer sustain it.
    private func applyPressure(_ device: AVCaptureDevice) {
        let level = device.systemPressureState.level
        print("QBT: system pressure \(level.rawValue), requested=\(presetFPS) fps, cinematic=\(cinematicActive)")
    }

    @objc private func sessionRuntimeError() {
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [self] in
            if !session.isRunning { session.startRunning() }
        }
    }

    private func configure(lens: CameraLens, preset: StreamPreset, depth: Bool, cinematic: Bool) throws {
        // Apple documents 4K100/120 as Fusion Main capture on iPhone 17 Pro Max.
        // Do not allow a remote/legacy client to route these rates to another sensor.
        guard preset.resolution != .uhd4K || preset.fps < 100 || lens == .wide else {
            throw CaptureError.formatUnavailable
        }

        let wasCinematic: Bool
        if #available(iOS 26.0, *) {
            wasCinematic = input?.isCinematicVideoCaptureEnabled ?? false
        } else {
            wasCinematic = false
        }

        // Resolve and validate the destination graph before stopping the working
        // session. An unsupported resolution/FPS must not strand the camera stopped.
        let selectedDevice: AVCaptureDevice
        let selectedDepth: Bool
        let selectedCinematicFormat: AVCaptureDevice.Format?

        if cinematic {
            guard #available(iOS 26.0, *) else {
                throw CaptureError.cinematicUnavailable("requires iOS 26 or later")
            }
            guard let selection = lens.cinematicSelection(for: preset) else {
                let devices = lens.cinematicDevices.map { $0.deviceType.rawValue }.joined(separator: ", ")
                throw CaptureError.cinematicUnavailable(
                    "no device has an exact \(preset.resolution.title) Cinematic format at \(min(preset.fps, CameraLens.cinematicMaximumFPS)) fps (discovered: \(devices.isEmpty ? "none" : devices))"
                )
            }
            selectedDevice = selection.device
            selectedDepth = false
            selectedCinematicFormat = selection.format
        } else if depth, let depthDevice = lens.depthDevice,
                  depthDevice.formats.contains(where: { Self.matches($0, preset, depth: true) }) {
            selectedDevice = depthDevice
            selectedDepth = true
            selectedCinematicFormat = nil
        } else {
            guard let device = lens.device else { throw CaptureError.cameraUnavailable }
            let hasDynamicFrontFormat = lens == .front
                && CameraLens.frontFramingFormat(on: device, preset: preset) != nil
            let hasRegularFormat = device.formats.contains { Self.matches($0, preset, depth: false) }
            guard hasDynamicFrontFormat || hasRegularFormat else {
                throw CaptureError.formatUnavailable
            }
            selectedDevice = device
            selectedDepth = false
            selectedCinematicFormat = nil
        }

        if session.isRunning && (cinematic || wasCinematic) {
            session.stopRunning()
        }

        try configure(lens: lens, device: selectedDevice, preset: preset, depth: selectedDepth,
                      cinematic: cinematic, cinematicFormat: selectedCinematicFormat)
    }

    private func configure(lens: CameraLens, device: AVCaptureDevice, preset: StreamPreset, depth: Bool,
                           cinematic: Bool, cinematicFormat: AVCaptureDevice.Format? = nil) throws {
        self.lens = lens
        self.depthActive = depth
        self.cinematicActive = cinematic
        if cinematic {
            guard #available(iOS 26.0, *), cinematicFormat != nil else {
                throw CaptureError.cinematicUnavailable("the selected camera has no matching Cinematic format")
            }
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .inputPriority // we pick activeFormat ourselves
        if let input {
            session.removeInput(input)
            self.input = nil
        }
        let newInput = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(newInput) else { throw CaptureError.cannotAddInput }
        session.addInput(newInput)
        input = newInput

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { throw CaptureError.cannotAddOutput }
            session.addOutput(output)
        }
        if !session.outputs.contains(metadataOutput), session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: metadataQueue)
        }
        if depth {
            if !session.outputs.contains(depthOutput), session.canAddOutput(depthOutput) {
                session.addOutput(depthOutput)
                depthOutput.isFilteringEnabled = true // hole-filled, temporally smoothed depth
                depthOutput.alwaysDiscardsLateDepthData = true
                depthOutput.setDelegate(self, callbackQueue: depthQueue)
            }
        } else if session.outputs.contains(depthOutput) {
            session.removeOutput(depthOutput)
            depthQueue.async { [weak self] in self?.onDepth?(nil) }
        }
        try applyFormat(preset, to: device, depth: depth, cinematic: cinematic, cinematicFormat: cinematicFormat)
        // Do not also set AVCaptureDeviceInput.activeLockedVideoFrameDuration here.
        // This stream already pins the device's activeVideoMin/MaxFrameDuration below
        // the device configuration lock. The input-level setter can throw an
        // NSInvalidArgumentException when the active input configuration doesn't
        // support locked frame duration, even when the sensor's format supports 120 fps.
        if cinematic {
            guard #available(iOS 26.0, *), let input else {
                throw CaptureError.cinematicUnavailable("input unavailable after selecting the camera")
            }
            // Apple's API supplies the exact metadata types required by the active
            // Cinematic configuration. Assign that set verbatim before enabling.
            guard !session.outputs.contains(depthOutput) else {
                throw CaptureError.cinematicUnavailable("depth output cannot coexist with Cinematic")
            }
            let requiredTypes = metadataOutput.requiredMetadataObjectTypesForCinematicVideoCapture
            guard !requiredTypes.isEmpty else {
                throw CaptureError.cinematicUnavailable("AVFoundation returned no required Cinematic metadata types")
            }
            metadataOutput.metadataObjectTypes = requiredTypes
            print("QBT Cinematic: device=\(device.deviceType.rawValue), format=\(CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription).width)x\(CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription).height), formatSupported=\(device.activeFormat.isCinematicVideoCaptureSupported), inputSupported=\(input.isCinematicVideoCaptureSupported), metadata=\(requiredTypes)")
            guard input.isCinematicVideoCaptureSupported,
                  device.activeFormat.isCinematicVideoCaptureSupported else {
                throw CaptureError.cinematicUnavailable("selected TrueDepth/rear format or session configuration reports Cinematic unsupported")
            }
            input.isCinematicVideoCaptureEnabled = true
            guard input.isCinematicVideoCaptureEnabled else {
                throw CaptureError.cinematicUnavailable("AVCaptureDeviceInput refused Cinematic enablement")
            }
            input.simulatedAperture = device.activeFormat.defaultSimulatedAperture
            print("QBT Cinematic enabled: \(device.deviceType.rawValue), aperture=\(input.simulatedAperture)")
        } else if session.outputs.contains(metadataOutput) {
            metadataOutput.metadataObjectTypes = metadataOutput.availableMetadataObjectTypes.contains(.face) ? [.face] : []
        }
        presetFPS = preset.fps
        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
            self?.sessionQueue.async { self?.applyPressure(device) }
        }

        if let connection = output.connection(with: .video) {
            // Stabilization buffers 1–3 frames: bad for latency.
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
            // Call apps mirror the self-view themselves; mirroring here would flip text for everyone else.
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        if cinematic {
            // Do not overwrite the Cinematic metadata requirements with [.face].
            videoQueue.async { [weak self] in self?.onFaces?(nil) }
        } else if session.outputs.contains(metadataOutput), metadataOutput.availableMetadataObjectTypes.contains(.face) {
            metadataOutput.metadataObjectTypes = [.face]
            videoQueue.async { [weak self] in self?.onFaces?([]) }
        } else {
            if session.outputs.contains(metadataOutput) { metadataOutput.metadataObjectTypes = [] }
            videoQueue.async { [weak self] in self?.onFaces?(nil) }
        }
        trackRotation(of: device)
    }

    private static func matches(_ format: AVCaptureDevice.Format, _ preset: StreamPreset, depth: Bool) -> Bool {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let (width, height) = preset.dimensions
        let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        // Depth formats are often full-range only; effects convert everything to video range anyway.
        let pixelFormatOK = subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || (depth && subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        // LiDAR only delivers depth with 4:3 formats: take the 4:3 one of the same width, the effects
        // crop it back to 16:9 on the GPU.
        let sizeOK = dimensions.width == width
            && (dimensions.height == height || (depth && dimensions.height == width * 3 / 4))
        return sizeOK && pixelFormatOK
            && format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= Double(preset.fps) && Double(preset.fps) <= $0.maxFrameRate
            }
            && (!depth || !format.supportedDepthDataFormats.isEmpty)
    }

    private func applyFormat(_ preset: StreamPreset, to device: AVCaptureDevice, depth: Bool, cinematic: Bool,
                             cinematicFormat: AVCaptureDevice.Format? = nil) throws {
        // Use dynamic framing only when this exact Standard preset has a suitable
        // Center Stage NV12 format. Never infer support from some unrelated format.
        let dynamicFrontFormat: AVCaptureDevice.Format?
        if #available(iOS 26.0, *), !cinematic, !depth, lens == .front {
            dynamicFrontFormat = CameraLens.frontFramingFormat(on: device, preset: preset)
        } else {
            dynamicFrontFormat = nil
        }
        let prefersDynamicFront = dynamicFrontFormat != nil

        let candidates: [AVCaptureDevice.Format]
        if cinematic {
            guard #available(iOS 26.0, *), let cinematicFormat else {
                throw CaptureError.cinematicUnavailable("no Cinematic format was selected for this device")
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(cinematicFormat.formatDescription)
            let (width, height) = preset.dimensions
            let exactDimensions = dimensions.width == width && dimensions.height == height
            let centerStageFrontFormat = lens == .front
                && dimensions.width == dimensions.height
                && dimensions.width >= width
                && cinematicFormat.supportedDynamicAspectRatios.contains(.ratio9x16)
                && cinematicFormat.supportedDynamicAspectRatios.contains(.ratio16x9)
            guard (exactDimensions || centerStageFrontFormat),
                  cinematicFormat.isCinematicVideoCaptureSupported,
                  let cinematicRange = cinematicFormat.videoFrameRateRangeForCinematicVideo,
                  cinematicRange.minFrameRate <= Double(preset.fps),
                  Double(preset.fps) <= cinematicRange.maxFrameRate,
                  cinematicFormat.videoSupportedFrameRateRanges.contains(where: {
                      $0.minFrameRate <= Double(preset.fps) && Double(preset.fps) <= $0.maxFrameRate
                  }) else {
                throw CaptureError.cinematicUnavailable("selected camera format does not support the requested Cinematic size and frame rate")
            }
            candidates = [cinematicFormat]
        } else if let dynamicFrontFormat {
            candidates = [dynamicFrontFormat]
        } else {
            candidates = device.formats.filter { Self.matches($0, preset, depth: depth) }
        }

        guard !candidates.isEmpty else {
            if cinematic {
                throw CaptureError.cinematicUnavailable("no exact Cinematic format is available for \(preset.resolution.title) @ \(preset.fps) fps")
            }
            throw CaptureError.formatUnavailable
        }

        let (targetWidth, targetHeight) = preset.dimensions
        let ordered: [AVCaptureDevice.Format]
        if prefersDynamicFront {
            ordered = candidates.sorted {
                let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
                let aDistance = a < targetWidth ? Int64.max / 4 : abs(Int64(a) - Int64(targetWidth))
                let bDistance = b < targetWidth ? Int64.max / 4 : abs(Int64(b) - Int64(targetWidth))
                return aDistance < bDistance
            }
        } else {
            ordered = candidates.sorted {
                let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
                let aRank = a.height == targetHeight ? 0 : 1
                let bRank = b.height == targetHeight ? 0 : 1
                return aRank < bRank
            }
        }

        let supportsRequestedFPS: (AVCaptureDevice.Format) -> Bool = { candidate in
            if cinematic {
                guard #available(iOS 26.0, *),
                      let range = candidate.videoFrameRateRangeForCinematicVideo else { return false }
                return range.minFrameRate <= Double(preset.fps)
                    && Double(preset.fps) <= range.maxFrameRate
            }
            return candidate.supports(fps: preset.fps)
        }
        guard let format = ordered.first(where: supportsRequestedFPS) else {
            if cinematic {
                throw CaptureError.cinematicUnavailable("no selected Cinematic format supports \(preset.fps) fps")
            }
            throw CaptureError.formatUnavailable
        }

        // A front Cinematic format may itself be a square Center Stage format.
        // Use dynamic cropping only when the exact chosen active format advertises
        // both portrait and landscape ratios.
        let dynamicFront: Bool
        if #available(iOS 26.0, *), lens == .front, !depth {
            dynamicFront = supportsDynamicFrontFraming(format)
        } else {
            dynamicFront = false
        }

        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        device.activeFormat = format
        // Disable low-light frame-rate adaptation before pinning the exact requested cadence.
        // Apple's automatic mode can change 60 fps capture to 30 or 24 fps in low light.
        device.isAutoVideoFrameRateEnabled = false
        let duration = CMTime(value: 1, timescale: CMTimeScale(preset.fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration

        let actualFPS = device.activeVideoMinFrameDuration.seconds > 0
            ? 1.0 / device.activeVideoMinFrameDuration.seconds : 0
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        let ranges = format.videoSupportedFrameRateRanges.map {
            "\($0.minFrameRate)-\($0.maxFrameRate)"
        }.joined(separator: ",")
        let cinematicRange: String
        if #available(iOS 26.0, *), let range = format.videoFrameRateRangeForCinematicVideo {
            cinematicRange = "\(range.minFrameRate)-\(range.maxFrameRate)"
        } else {
            cinematicRange = "n/a"
        }
        print("QBT Capture format: device=\(device.deviceType.rawValue), \(dimensions.width)x\(dimensions.height), ranges=[\(ranges)], cinematicRange=\(cinematicRange), requested=\(preset.fps), active=\(actualFPS), autoFPS=\(device.isAutoVideoFrameRateEnabled), pressure=\(device.systemPressureState.level.rawValue), thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
        guard abs(actualFPS - Double(preset.fps)) < 0.1 else {
            throw CaptureError.formatUnavailable
        }

        if format.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            device.isVideoHDREnabled = false
        }

        if #available(iOS 26.0, *), dynamicFront {
            let ratio: AVCaptureDevice.AspectRatio = frontFramingLandscape ? .ratio16x9 : .ratio9x16
            guard format.supportedDynamicAspectRatios.contains(ratio) else {
                throw CaptureError.cameraUnavailable
            }
        }

        if depth {
            let depthFormats = format.supportedDepthDataFormats.filter {
                let type = CMFormatDescriptionGetMediaSubType($0.formatDescription)
                return type == kCVPixelFormatType_DepthFloat16 || type == kCVPixelFormatType_DisparityFloat16
                    || type == kCVPixelFormatType_DepthFloat32 || type == kCVPixelFormatType_DisparityFloat32
            }
            device.activeDepthDataFormat = depthFormats.max {
                CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                    < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
            }
        }
    }

    private func trackRotation(of device: AVCaptureDevice) {
        if rotationCoordinator?.device !== device {
            rotationObservation?.invalidate()
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            rotationCoordinator = coordinator
            rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelCapture
                self?.sessionQueue.async {
                    guard let self, self.orientation.fixedAngle == nil else { return }
                    self.applyRotation(angle)
                }
            }
        }
        if let coordinator = rotationCoordinator {
            applyRotation(orientation.fixedAngle ?? coordinator.videoRotationAngleForHorizonLevelCapture)
        }
    }

    private func applyRotation(_ angle: CGFloat) {
        // Native front dynamic framing already sets the buffer orientation. A 90-degree
        // connection rotation would undo the Center Stage portrait/landscape crop.
        let effectiveAngle: CGFloat
        if #available(iOS 26.0, *), !cinematicActive, lens == .front, orientation == .auto,
           let device = input?.device,
           device.deviceType == .builtInUltraWideCamera,
           device.activeFormat.supportedDynamicAspectRatios.contains(.ratio9x16),
           device.activeFormat.supportedDynamicAspectRatios.contains(.ratio16x9) {
            effectiveAngle = 0
        } else { effectiveAngle = angle }
        for connection in [output.connection(with: .video), depthOutput.connection(with: .depthData)].compactMap({ $0 }) {
            guard connection.isVideoRotationAngleSupported(effectiveAngle), connection.videoRotationAngle != effectiveAngle else { continue }
            connection.videoRotationAngle = effectiveAngle
        }
    }

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime,
                         connection: AVCaptureConnection) {
        onDepth?(depthData)
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        let currentVideoSize = videoSizeLock.withLock { videoSize }
        guard currentVideoSize.width > 0, currentVideoSize.height > 0,
              let videoConnection = self.output.connection(with: .video) else { return }
        var rects: [CGRect] = []
        for object in metadataObjects where object.type == .face {
            guard let transformed = self.output.transformedMetadataObject(for: object, connection: videoConnection) else { continue }
            let b = transformed.bounds
            let norm: CGRect
            if b.width > 1.0 || b.height > 1.0 || b.minX > 1.0 || b.minY > 1.0 {
                norm = CGRect(x: b.minX / currentVideoSize.width,
                              y: 1.0 - (b.maxY / currentVideoSize.height),
                              width: b.width / currentVideoSize.width,
                              height: b.height / currentVideoSize.height)
            } else {
                norm = CGRect(x: b.minX,
                              y: 1.0 - b.maxY,
                              width: b.width,
                              height: b.height)
            }
            let clamped = norm.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !clamped.isNull, clamped.width > 0.01, clamped.height > 0.01 {
                rects.append(clamped)
            }
        }
        onFaces?(rects)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput {
            onAudio?(sampleBuffer)
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        videoSizeLock.withLock {
            videoSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        }
        frameClock.withLock { lastFrameTime = CACurrentMediaTime() }
        metricFrames += 1
        emitCaptureMetricsIfNeeded()

        // A bounded handoff prevents expensive 4K effects from blocking AVFoundation's
        // serial sample-buffer callback queue. Retain at most three camera surfaces so
        // 100/120 fps capture can absorb short scheduling jitter without growing a queue.
        let accepted = framePipelineLock.withLock { () -> Bool in
            guard processingFramesInFlight < 3 else { return false }
            processingFramesInFlight += 1
            return true
        }
        guard accepted else {
            metricDroppedFrames += 1
            metricHandoffDrops += 1
            emitCaptureMetricsIfNeeded()
            return
        }
        frameProcessingQueue.async { [weak self] in
            guard let self else { return }
            self.onFrame?(pixelBuffer, pts)
            self.framePipelineLock.withLock {
                self.processingFramesInFlight = max(0, self.processingFramesInFlight - 1)
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === self.output else { return }
        metricDroppedFrames += 1
        metricAVFoundationDrops += 1
        emitCaptureMetricsIfNeeded()
    }

    /// Metrics are based on frames actually delivered by AVCaptureVideoDataOutput, not the requested preset.
    private func emitCaptureMetricsIfNeeded() {
        let now = CACurrentMediaTime()
        let elapsed = now - metricWindowStart
        guard elapsed >= 1 else { return }
        let measuredFPS = Double(metricFrames) / elapsed
        let dropped = metricDroppedFrames
        let avfDrops = metricAVFoundationDrops
        let handoffDrops = metricHandoffDrops
        metricFrames = 0
        metricDroppedFrames = 0
        metricAVFoundationDrops = 0
        metricHandoffDrops = 0
        metricWindowStart = now
        print("QBT Capture metrics: output=\(measuredFPS) fps, AVFoundation drops=\(avfDrops), app handoff drops=\(handoffDrops)")
        onCaptureMetrics?(measuredFPS, dropped)
    }
}

private extension AVCaptureDevice.Format {
    func supports(fps: Int) -> Bool {
        videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
    }
}

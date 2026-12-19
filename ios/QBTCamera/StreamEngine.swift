import AVFoundation
import Combine
import UIKit

/// Wires camera → effects → encoder → server, applies commands from the PC and the phone's own
/// controls, and publishes state for the UI.
@MainActor
final class StreamEngine: ObservableObject {
    @Published private(set) var clientName: String?
    @Published private(set) var fps = 0
    @Published private(set) var megabitsPerSecond = 0.0
    @Published private(set) var droppedFrames = 0
    /// Send → acknowledgement time; nil until the PC acks frames.
    @Published private(set) var roundTripMillis: Double?
    /// Bitrate the encoder targets right now (lowered automatically when the link can't keep up).
    @Published private(set) var targetBitrate = 0
    @Published private(set) var encoderStatus = "Waiting for stream"
    @Published private(set) var encoderCodec: VideoCodec = .h264
    @Published private(set) var encoderResolution = "—"
    @Published private(set) var encoderFPS = 0
    @Published private(set) var captureFPS = 0.0
    @Published private(set) var captureDroppedFrames = 0
    @Published private(set) var encodedFPS = 0.0
    @Published private(set) var encodeFailures = 0
    @Published private(set) var encoderBitrate = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var wifiAddress: String?
    @Published private(set) var effectSettings = EffectSettings()
    @Published private(set) var cameraState = CameraUIState()
    @Published private(set) var thermal = ProcessInfo.ThermalState.nominal
    @Published private(set) var microphoneDenied = false
    /// App in the background: iOS stops the camera there, so the picture pauses while sound keeps going.
    @Published private(set) var paused = false
    /// Short hint that disappears by itself (e.g. why the torch did not turn on).
    @Published private(set) var notice: String?

    @Published var lens: CameraLens {
        didSet {
            guard lens != oldValue else { return }
            defaults.set(lens.rawValue, forKey: Keys.lens)
            let rates = availableFrameRates(for: lens, resolution: preset.resolution,
                                             mode: captureMode)
            if !rates.isEmpty, !rates.contains(preset.fps) {
                var compatible = preset
                compatible.fps = Self.closestFrameRate(to: preset.fps, from: rates)
                self.preset = compatible
                showNotice("\(lens.title) supports \(compatible.fps) fps at this resolution. Frame rate adjusted.")
            } else {
                applyCameraSettings()
            }
        }
    }
    @Published var preset: StreamPreset {
        didSet {
            guard preset != oldValue else { return }
            // Cinematic uses its separate Apple-reported frame-rate range.
            if captureMode == .cinematic && preset.fps > CameraLens.cinematicMaximumFPS {
                var compatible = preset
                compatible.fps = CameraLens.cinematicMaximumFPS
                // Assigning to the observed property from inside didSet does not
                // re-enter its observer, so persist and reconfigure explicitly.
                self.preset = compatible
                defaults.set(compatible.resolution.rawValue, forKey: Keys.resolution)
                defaults.set(compatible.fps, forKey: Keys.fps)
                applyCameraSettings()
                showNotice("Cinematic capture is limited to 30 fps. Switched to 30 fps.")
                return
            }

            let rates = availableFrameRates(for: lens, resolution: preset.resolution,
                                             mode: captureMode)
            if !rates.isEmpty, !rates.contains(preset.fps) {
                var compatible = preset
                compatible.fps = Self.closestFrameRate(to: preset.fps, from: rates)
                self.preset = compatible
                defaults.set(compatible.resolution.rawValue, forKey: Keys.resolution)
                defaults.set(compatible.fps, forKey: Keys.fps)
                applyCameraSettings()
                showNotice("Selected camera does not support \(preset.fps) fps here. Switched to \(compatible.fps) fps.")
                return
            }
            defaults.set(preset.resolution.rawValue, forKey: Keys.resolution)
            defaults.set(preset.fps, forKey: Keys.fps)
            applyCameraSettings()
        }
    }
    /// The iPhone owns capture mode selection. Depth and Cinematic are mutually exclusive in AVFoundation.
    @Published var captureMode: CaptureMode {
        didSet {
            guard captureMode != oldValue else { return }
            defaults.set(captureMode.rawValue, forKey: Keys.captureMode)
            if captureMode == .cinematic && preset.fps > CameraLens.cinematicMaximumFPS {
                var compatible = preset
                compatible.fps = CameraLens.cinematicMaximumFPS
                // preset.didSet performs the single camera reconfiguration using
                // the already-selected Cinematic mode.
                preset = compatible
                showNotice("Cinematic capture is limited to 30 fps. Switched to 30 fps.")
            } else {
                applyCameraSettings()
            }
            refreshState()
        }
    }
    @Published var videoCodec: VideoCodec {
        didSet {
            guard videoCodec != oldValue else { return }
            defaults.set(videoCodec.rawValue, forKey: Keys.codec)
            encoder.suspendOutputForReconfiguration()
            auxEncoder.suspendOutputForReconfiguration()
            sendCodecState()
            applyCameraSettings()
            refreshState()
        }
    }
    @Published var orientation: VideoOrientation {
        didSet {
            defaults.set(orientation.rawValue, forKey: Keys.orientation)
            camera.setOrientation(orientation)
        }
    }
    /// Native front sensor crop: changes the output aspect ratio without rotating the handset.
    @Published var frontFramingLandscape: Bool {
        didSet {
            guard frontFramingLandscape != oldValue else { return }
            defaults.set(frontFramingLandscape, forKey: Keys.frontFramingLandscape)
            refreshState()
        }
    }
    /// High-rate capture is opt-in on every launch. 120 fps is exposed only when
    /// the selected sensor reports a compatible format and the active capture graph supports it.
    @Published var highFrameRateEnabled = false {
        didSet {
            guard highFrameRateEnabled != oldValue else { return }
            defaults.set(highFrameRateEnabled, forKey: Keys.highFrameRateEnabled)
            if !highFrameRateEnabled, preset.fps > 60 {
                var safePreset = preset
                safePreset.fps = 30
                preset = safePreset
                showNotice("High frame rate turned off. Returned to 30 fps.")
            } else {
                applyCameraSettings()
                refreshState()
                showNotice(highFrameRateEnabled ? "120 fps modes enabled where supported." : "High frame rate disabled.")
            }
        }
    }

    /// Send the iPhone microphone to the PC.
    @Published var audioEnabled: Bool {
        didSet {
            guard audioEnabled != oldValue else { return }
            defaults.set(audioEnabled, forKey: Keys.audio)
            applyAudio()
        }
    }

    /// Screen blacked out while streaming continues: the display is the biggest heat source on long calls.
    /// The on-phone preview is off meanwhile to save power.
    @Published var blackout = false {
        didSet {
            guard blackout != oldValue else { return }
            preview.setEnabled(!blackout)
        }
    }

    /// Bottom control panel unfolded (the dock always stays visible).
    @Published var panelExpanded = true
    @Published var activeTab: ControlTab = .background

    // Teleprompter near the front lens: read your script while looking into the camera.
    @Published var prompterVisible = false
    @Published var prompterPlaying = true
    @Published var prompterText: String {
        didSet { defaults.set(prompterText, forKey: Keys.prompterText) }
    }
    /// 1 (slow) … 5 (fast).
    @Published var prompterSpeed: Double {
        didSet { defaults.set(prompterSpeed, forKey: Keys.prompterSpeed) }
    }

    private enum Keys {
        static let lens = "lens"
        static let resolution = "resolution"
        static let fps = "fps"
        static let highFrameRateEnabled = "highFrameRateEnabled"
        static let orientation = "orientation"
        static let frontFramingLandscape = "frontFramingLandscape"
        static let codec = "videoCodec"
        static let cinematic = "cinematicEnabled" // legacy preference key
        static let captureMode = "captureMode"
        static let effects = "effects"
        static let audio = "audio"
        static let prompterText = "prompterText"
        static let prompterSpeed = "prompterSpeed"
    }

    private let defaults = UserDefaults.standard

    let camera = CameraCapture()
    let preview = PreviewSink()
    let audioMeter = AudioMeter()
    private let effects = VideoEffects()
    private let resampler = AudioResampler()
    private let encoder = VideoEncoder()
    /// Matte side stream for PC-side background processing.
    private let auxEncoder = VideoEncoder()
    private let server = StreamServer(port: QBTProtocol.videoPort)
    private var statsTimer: Timer?
    private var stateTimer: Timer?
    private var started = false
    private var secondsWithoutDrops = 0
    private var noticeTask: Task<Void, Never>?
    /// Heavy device capabilities are cached on reconfiguration, not recomputed on each live-state tick.
    private var cachedCameraCapabilities: [String: Any] = [:]

    /// Where the portrait effect gets its depth from, for the Background panel.
    var depthLabel: String {
        guard effects.hasDepth else {
            return lens.depthDevice == nil ? "silhouette only (this camera has no depth sensor)" : "silhouette only"
        }
        return lens == .front ? "Depth: TrueDepth" : "Depth: LiDAR"
    }

    /// "USB", "Wi-Fi" or a waiting hint, for the status island.
    var connectionLabel: String {
        guard let clientName else { return "Waiting for PC" }
        return clientName == "USB" ? "USB" : "Wi-Fi"
    }

    init() {
        // Always boot into a known-safe camera graph. Older builds could persist a
        // 100/120 fps preset that prevents this build from opening on an unsupported
        // sensor/format. High frame rate must be explicitly enabled after launch.
        let defaults = UserDefaults.standard
        let initialLens: CameraLens = .wide
        let initialResolution: StreamResolution = .fullHD
        let initialCaptureMode: CaptureMode = .standard
        let initialFPS = 30

        defaults.set(initialLens.rawValue, forKey: Keys.lens)
        defaults.set(initialResolution.rawValue, forKey: Keys.resolution)
        defaults.set(initialFPS, forKey: Keys.fps)
        defaults.set(initialCaptureMode.rawValue, forKey: Keys.captureMode)
        defaults.set(false, forKey: Keys.highFrameRateEnabled)

        lens = initialLens
        preset = StreamPreset(resolution: initialResolution, fps: initialFPS)
        orientation = .auto
        frontFramingLandscape = defaults.bool(forKey: Keys.frontFramingLandscape)
        videoCodec = .h264
        highFrameRateEnabled = false
        captureMode = initialCaptureMode
        audioEnabled = defaults.object(forKey: Keys.audio) as? Bool ?? true
        prompterText = defaults.string(forKey: Keys.prompterText)
            ?? "Hi! This is the QBT Camera teleprompter. The text scrolls right next to the lens — read it while looking straight into the camera. Tap the pencil to edit it."
        let savedSpeed = defaults.double(forKey: Keys.prompterSpeed)
        prompterSpeed = savedSpeed > 0 ? savedSpeed : 2
        if let saved = defaults.dictionary(forKey: Keys.effects) {
            effectSettings = Self.effectSettings(from: saved, base: EffectSettings())
            effects.update(effectSettings)
        }

        Self.connectPipeline(camera: camera, effects: effects, preview: preview, encoder: encoder, auxEncoder: auxEncoder,
                             server: server, preset: { [weak self] in self?.preset ?? StreamPreset(resolution: .fullHD, fps: 30) },
                             codec: { [weak self] in self?.videoCodec ?? .h264 },
                             onCapabilities: { [weak self] capabilities in
                                 Task { @MainActor in self?.cachedCameraCapabilities = capabilities }
                             })
        encoder.onEncodedMetrics = { [weak self] measuredFPS, failures in
            Task { @MainActor in
                self?.encodedFPS = measuredFPS
                self?.encodeFailures += failures
            }
        }
        encoder.onSessionCreated = { [weak self] ready, codec, width, height, fps, bitrate in
            Task { @MainActor in
                guard let self else { return }
                self.encoderStatus = ready ? "Active" : "Unavailable"
                self.encoderCodec = codec
                self.encoderResolution = "\(width)×\(height)"
                self.encoderFPS = fps
                self.encoderBitrate = ready ? bitrate : 0
            }
        }
        camera.onCaptureMetrics = { [weak self] measuredFPS, dropped in
            Task { @MainActor in
                self?.captureFPS = measuredFPS
                self?.captureDroppedFrames += dropped
            }
        }
        Self.connectAudio(camera: camera, resampler: resampler, meter: audioMeter, server: server)
        server.onClientChanged = { [weak self] name in
            Task { @MainActor in
                self?.clientName = name
                if name != nil { self?.sendCapabilities() }
            }
        }
        server.onCommand = { [weak self] data in
            Task { @MainActor in self?.handleCommand(data) }
        }
        camera.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.errorMessage = error.localizedDescription
                if self.preset.fps > 60 {
                    // A device/input can reject a high-rate configuration on real hardware.
                    // Never retry the same setting on the next launch or leave the UI stuck.
                    self.highFrameRateEnabled = false
                    var safePreset = self.preset
                    safePreset.fps = 30
                    self.preset = safePreset
                    self.showNotice("\(error.localizedDescription). High-rate capture was disabled; returned to 30 fps.")
                } else if self.captureMode == .cinematic {
                    if self.preset.fps > 30 {
                        // Apple's Cinematic-specific format range is narrower than normal video.
                        // Retry at 30 fps before giving up on the selected Cinematic camera.
                        var compatiblePreset = self.preset
                        compatiblePreset.fps = 30
                        self.preset = compatiblePreset
                        self.showNotice("\(error.localizedDescription). Retrying Cinematic at 30 fps.")
                    } else {
                        self.captureMode = .standard
                        self.showNotice("\(error.localizedDescription). Standard mode restored.")
                    }
                } else if self.captureMode == .standard {
                    // A failed Cinematic → Standard attempt may have failed during
                    // preflight, leaving the prior Cinematic input active. Keep the UI
                    // selection in sync with the graph AVFoundation actually retained.
                    self.camera.readCinematicAperture { _, _, _, cinematicStillActive in
                        guard cinematicStillActive else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.captureMode == .standard else { return }
                            self.captureMode = .cinematic
                            self.showNotice("Standard mode could not be selected. The previous Cinematic session remains active.")
                        }
                    }
                }
            }
        }
    }

    /// Nonisolated so these per-frame closures are not tied to the main actor.
    private nonisolated static func connectPipeline(camera: CameraCapture, effects: VideoEffects, preview: PreviewSink,
                                                   encoder: VideoEncoder, auxEncoder: VideoEncoder, server: StreamServer,
                                                   preset: @escaping () -> StreamPreset, codec: @escaping () -> VideoCodec,
                                                   onCapabilities: @escaping ([String: Any]) -> Void) {
        effects.onAuxFrame = { buffer, pts in
            if server.hasClient { auxEncoder.encode(buffer, pts: pts) }
        }
        auxEncoder.onEncodedFrame = { data, keyframe, ptsMicros in
            server.sendAux(frame: data, keyframe: keyframe, ptsMicros: ptsMicros)
        }
        let formatLock = NSLock()
        var lastFormat = ""
        camera.onFrame = { pixelBuffer, pts in
            let streaming = server.hasClient
            let previewing = preview.isEnabled
            guard streaming || previewing else { return } // screen off and nobody watching: do nothing
            if streaming {
                // Report the actual delivered buffer dimensions, after sensor crop/rotation.
                // Queue this before encoding so Windows configures its MFT before the first packet.
                let width = CVPixelBufferGetWidth(pixelBuffer)
                let height = CVPixelBufferGetHeight(pixelBuffer)
                let currentPreset = preset()
                let currentCodec = codec()
                let key = "\(width)x\(height)@\(currentPreset.fps):\(currentCodec.rawValue)"
                let changed = formatLock.withLock {
                    guard lastFormat != key else { return false }
                    lastFormat = key
                    return true
                }
                if changed, let json = CameraControl.encode([
                    "evt": "format", "width": width, "height": height,
                    "fps": currentPreset.fps, "codec": currentCodec.rawValue
                ]) {
                    server.sendMessage(json)
                }
            }
            // Every frame reaches the preview and the encoder through the effects' delivery queue,
            // in order (the preview must only be touched from one queue).
            effects.process(pixelBuffer, pts: pts) { output, pts in
                if previewing { preview.show(output, pts: pts) }
                if streaming { encoder.encode(output, pts: pts) }
            }
        }
        encoder.onEncodedFrame = { data, keyframe, ptsMicros in
            server.send(frame: data, keyframe: keyframe, ptsMicros: ptsMicros)
        }
        server.onKeyframeNeeded = {
            // A new PC client or stream resync must receive the current buffer dimensions again.
            formatLock.withLock { lastFormat = "" }
            encoder.requestKeyframe()
            auxEncoder.requestKeyframe()
        }
        // New lens or format: tell the PC what the camera can do now.
        camera.onDepth = { depth in effects.updateDepth(depth) }
        camera.onFaces = { faces in effects.updateFaces(faces) }
        camera.onConfigured = { device, lens, depth, cinematic in
            let caps = capabilities(of: device, lens: lens, preset: preset(),
                                    depth: depth, cinematic: cinematic)
            onCapabilities(caps)
            var message = caps
            message["codec"] = codec().rawValue
            if let json = CameraControl.encode(message) { server.sendMessage(json) }
        }
    }

    private nonisolated static func connectAudio(camera: CameraCapture, resampler: AudioResampler, meter: AudioMeter,
                                                server: StreamServer) {
        camera.onAudio = { sampleBuffer in
            guard let pcm = resampler.convert(sampleBuffer) else { return }
            meter.record(pcm)
            guard server.hasClient else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            server.sendAudio(pcm, ptsMicros: pts.isValid ? UInt64(max(0, pts.seconds) * 1_000_000) : 0)
        }
    }

    private nonisolated static func capabilities(of device: AVCaptureDevice, lens: CameraLens, preset: StreamPreset,
                                                 depth: Bool = false, cinematic: Bool = false) -> [String: Any] {
        var caps = CameraControl.capabilities(of: device, lens: lens, preset: preset,
                                              depth: depth, cinematic: cinematic)
        let highRateEnabled = UserDefaults.standard.bool(forKey: "highFrameRateEnabled")
        let rates = lens.supportedFrameRates(for: preset.resolution,
                                             depthMode: depth, cinematicMode: cinematic)
        caps["frameRates"] = rates.filter { highRateEnabled || $0 <= 60 }.map { String($0) }.joined(separator: ",")
        caps["highFrameRateEnabled"] = highRateEnabled
        caps["filters"] = ColorFilter.allCases.map(\.rawValue).joined(separator: ",")
        caps["microphone"] = AVCaptureDevice.default(for: .audio) != nil
        caps["teleTitle"] = CameraLens.telephoto.title
        // Which depth sensor feeds the portrait effect right now.
        caps["depth"] = device.deviceType == .builtInLiDARDepthCamera ? "lidar"
            : device.deviceType == .builtInTrueDepthCamera ? "truedepth" : ""
        // Lets the PC fall back to Wi-Fi instantly when the cable is pulled, without scanning the network.
        caps["wifi"] = NetworkInfo.wifiAddress() ?? ""
        return caps
    }

    private nonisolated static func effectSettings(from values: [String: Any], base: EffectSettings) -> EffectSettings {
        var settings = base
        if let blur = values["blur"] as? NSNumber { settings.blur = blur.doubleValue.clamped(0, 1) }
        if let mode = (values["background"] as? String).flatMap(BackgroundMode.init(rawValue:)) {
            settings.background = mode
        } else if let blur = values["blur"] as? NSNumber { // older PC apps only know a blur slider
            if blur.doubleValue > 0.01, settings.background == .off { settings.background = .portrait }
            if blur.doubleValue <= 0.01, settings.background == .portrait { settings.background = .off }
        }
        if let backdrop = (values["backdrop"] as? String).flatMap(Backdrop.init(rawValue:)) { settings.backdrop = backdrop }
        if let value = values["keySensitivity"] as? NSNumber { settings.keySensitivity = value.doubleValue.clamped(0, 1) }
        if let value = values["keySoftness"] as? NSNumber { settings.keySoftness = value.doubleValue.clamped(0, 1) }
        if let value = values["keySpill"] as? NSNumber { settings.keySpill = value.doubleValue.clamped(0, 1) }
        if let processing = values["processing"] as? String { settings.processOnPC = processing != "phone" }
        if let retouch = values["retouch"] as? NSNumber { settings.retouch = retouch.doubleValue.clamped(0, 1) }
        if let framing = values["framing"] as? Bool { settings.framing = framing }
        if let filter = (values["filter"] as? String).flatMap(ColorFilter.init(rawValue:)) { settings.filter = filter }
        if let amount = values["filterAmount"] as? NSNumber { settings.filterAmount = amount.doubleValue.clamped(0, 1) }
        if let mirror = values["mirror"] as? Bool { settings.mirror = mirror }
        return settings
    }

    private nonisolated static func dictionary(of settings: EffectSettings) -> [String: Any] {
        ["background": settings.background.rawValue, "blur": settings.blur, "backdrop": settings.backdrop.rawValue,
         "keySensitivity": settings.keySensitivity, "keySoftness": settings.keySoftness, "keySpill": settings.keySpill,
         "processing": settings.processOnPC ? "pc" : "phone",
         "retouch": settings.retouch, "framing": settings.framing,
         "filter": settings.filter.rawValue, "filterAmount": settings.filterAmount, "mirror": settings.mirror]
    }

    func start() {
        guard !started else { return }
        started = true
        LiveActivityCleanup.endLeftovers()
        wifiAddress = NetworkInfo.wifiAddress()
        audioMeter.start()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            Task { @MainActor in
                guard let self else { return }
                guard granted else {
                    self.errorMessage = "No camera access. Allow it in Settings → QBT Camera → Camera."
                    return
                }
                self.applyCameraSettings()
                self.applyAudio()
                self.server.start()
            }
        }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStats() }
        }
        // Live values (ISO, shutter, focus…) for the sliders here and on the PC.
        stateTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshState() }
        }
    }

    /// Back in the foreground: iOS may have stopped the camera session or the listener meanwhile.
    func resume() {
        guard started else { return }
        paused = false
        server.start()
        camera.resume()
        refreshState()
    }

    /// The app went to the background: everything stops — camera, microphone, the connection to the PC.
    /// No background modes, no Live Activity: a minimized QBT Camera is fully off.
    func pause() {
        guard started else { return }
        paused = true
        refreshState() // the PC hears "paused" before the link drops
        server.stop()
        camera.stop()
    }

    func showNotice(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// One command, from the PC (JSON) or from the phone's own controls — same format.
    func perform(_ command: [String: Any]) {
        guard let name = command["cmd"] as? String else { return }
        switch name {
        case "lens":
            if let value = command["value"] as? String, let lens = CameraLens(rawValue: value),
               CameraLens.available.contains(lens) {
                self.lens = lens // reconfigures; capabilities follow via onConfigured
            }
        case "audio":
            if let enabled = command["enabled"] as? Bool { audioEnabled = enabled }
        case "screen":
            if let value = command["blackout"] as? Bool { blackout = value }
            if let value = command["panel"] as? Bool { panelExpanded = value }
        case "tab":
            if let value = command["value"] as? String, let t = ControlTab(rawValue: value) {
                activeTab = t
                panelExpanded = true
            }
        case "orientation":
            if let value = (command["value"] as? String).flatMap(VideoOrientation.init(rawValue:)) { orientation = value }
        case "captureMode":
            if let value = (command["value"] as? String).flatMap(CaptureMode.init(rawValue:)) {
                captureMode = value
            }
        case "highFrameRate":
            if let enabled = command["enabled"] as? Bool { highFrameRateEnabled = enabled }
        case "frontFraming":
            if let landscape = command["landscape"] as? Bool {
                setFrontFraming(landscape: landscape)
            }
        case "codec":
            if let value = (command["value"] as? String).flatMap(VideoCodec.init(rawValue:)) {
                videoCodec = value
            }
        case "keyframe":
            encoder.requestKeyframe()
            auxEncoder.requestKeyframe()
        case "aperture":
            if let value = command["value"] as? NSNumber {
                camera.setSimulatedAperture(value.doubleValue)
            }
        case "preset":
            var updated = preset
            if let resolution = (command["resolution"] as? String).flatMap(StreamResolution.init(rawValue:)) {
                updated.resolution = resolution
            }
            if let fps = (command["fps"] as? NSNumber)?.intValue, StreamPreset.frameRates.contains(fps) { updated.fps = fps }
            preset = updated
        case "effects":
            updateEffects(Self.effectSettings(from: command, base: effectSettings))
            if command["keyResample"] as? Bool == true { effects.resampleKeyColor() }
        case "prompter":
            if let text = command["text"] as? String { prompterText = text }
            if let visible = command["visible"] as? Bool { prompterVisible = visible }
            if let playing = command["playing"] as? Bool { prompterPlaying = playing }
            if let speed = command["speed"] as? NSNumber { prompterSpeed = speed.doubleValue.clamped(1, 5) }
        default:
            camera.withDevice { device, cinematic in CameraControl.apply(command, to: device, cinematic: cinematic) }
        }
        refreshState()
    }

    func updateEffects(_ settings: EffectSettings) {
        let depthChanged = settings.wantsDepth != effectSettings.wantsDepth
        if settings.background == .chroma, effectSettings.background != .chroma { effects.resampleKeyColor() }
        effectSettings = settings
        effects.update(settings)
        defaults.set(Self.dictionary(of: settings), forKey: Keys.effects)
        if depthChanged { applyCameraSettings() } // switch to / from the LiDAR or TrueDepth camera
    }

    /// Chroma key: look at the screen color again (after the light changed, or a new backdrop).
    func resampleKeyColor() {
        effects.resampleKeyColor()
    }

    private func sendCodecState() {
        guard let data = CameraControl.encode(["evt": "state", "codec": videoCodec.rawValue]) else { return }
        server.sendMessage(data)
    }

    func toggleFrontFraming() {
        setFrontFraming(landscape: !frontFramingLandscape)
    }

    /// Change framing only after AVFoundation confirms the new Center Stage crop.
    /// In Cinematic/depth modes, remember the preference without changing capture mode;
    /// it is applied when a compatible Standard front-camera graph is selected.
    func setFrontFraming(landscape: Bool) {
        guard lens == .front, cameraState.frontFramingAvailable else {
            showNotice("Front framing is unavailable at this resolution and frame rate.")
            return
        }
        if captureMode == .depth {
            frontFramingLandscape = landscape
            showNotice("Framing preference saved. It will apply when you leave Depth mode.")
            return
        }
        camera.setFrontFraming(landscape: landscape) { [weak self] success in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    self.frontFramingLandscape = landscape
                } else {
                    self.showNotice("iOS could not apply the requested front-camera framing.")
                }
            }
        }
    }

    private func availableFrameRates(for lens: CameraLens, resolution: StreamResolution,
                                     mode: CaptureMode) -> [Int] {
        lens.supportedFrameRates(for: resolution,
                                 depthMode: mode == .depth,
                                 cinematicMode: mode == .cinematic)
            .filter { highFrameRateEnabled || $0 <= 60 }
    }

    private static func closestFrameRate(to requested: Int, from supported: [Int]) -> Int {
        guard !supported.isEmpty else { return 30 }
        return supported.last(where: { $0 <= requested }) ?? supported[0]
    }

    private func applyCameraSettings() {
        guard started else { return }
        errorMessage = nil
        let selectedBitrate = preset.bitrate(for: videoCodec)
        targetBitrate = selectedBitrate
        encoderStatus = "Reconfiguring"
        secondsWithoutDrops = 0
        encoder.configure(fps: preset.fps, bitrate: selectedBitrate, codec: videoCodec)
        auxEncoder.configure(fps: preset.fps, bitrate: selectedBitrate * 3 / 10, codec: videoCodec)
        server.setFrameRate(preset.fps)
        camera.start(lens: lens, preset: preset, orientation: orientation,
                     depth: captureMode == .depth, cinematic: captureMode == .cinematic,
                     frontFramingLandscape: frontFramingLandscape)
    }

    private func applyAudio() {
        guard started else { return }
        guard audioEnabled else {
            camera.setAudioEnabled(false)
            return
        }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            Task { @MainActor in
                guard let self, self.audioEnabled else { return }
                self.microphoneDenied = !granted
                self.camera.setAudioEnabled(granted)
                self.refreshState()
            }
        }
    }

    private func handleCommand(_ data: Data) {
        guard let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        perform(command)
    }

    private func sendCapabilities() {
        let server = server
        if !cachedCameraCapabilities.isEmpty {
            var message = cachedCameraCapabilities
            message["codec"] = videoCodec.rawValue
            if let json = CameraControl.encode(message) { server.sendMessage(json) }
            return
        }

        // Startup can race the first onConfigured callback. Perform a one-time
        // fallback query only until the cache is populated.
        let currentPreset = preset
        let currentCodec = videoCodec
        let currentDepth = captureMode == .depth
        let currentCinematic = captureMode == .cinematic
        camera.readDevice { [weak self] device, lens in
            let caps = Self.capabilities(of: device, lens: lens, preset: currentPreset,
                                         depth: currentDepth, cinematic: currentCinematic)
            Task { @MainActor in self?.cachedCameraCapabilities = caps }
            var message = caps
            message["codec"] = currentCodec.rawValue
            if let json = CameraControl.encode(message) { server.sendMessage(json) }
        }
    }

    /// Reads the camera once: updates the phone's controls and, when connected, the PC's.
    private func refreshState() {
        thermal = ProcessInfo.processInfo.thermalState
        let server = server
        let effects = effects
        let connected = clientName != nil
        let capabilitySnapshot = cachedCameraCapabilities
        let currentDepthMode = captureMode == .depth
        let currentCinematicMode = captureMode == .cinematic
        var extras: [String: Any] = [
            "audioEnabled": audioEnabled && !microphoneDenied,
            "microphoneDenied": microphoneDenied,
            "prompterVisible": prompterVisible,
            "prompterPlaying": prompterPlaying,
            "prompterSpeed": prompterSpeed,
            "blackout": blackout,
            "paused": paused,
            "depthActive": effects.hasDepth,
            "cinematicActive": captureMode == .cinematic,
            "captureMode": captureMode.rawValue,
            "resolution": preset.resolution.rawValue,
            "fps": preset.fps,
            "highFrameRateEnabled": highFrameRateEnabled,
            "captureFPS": captureFPS,
            "captureDroppedFrames": captureDroppedFrames,
            "encodedFPS": encodedFPS,
            "encodeFailures": encodeFailures,
            "codec": videoCodec.rawValue,
            "orientation": orientation.rawValue,
            "frontFramingLandscape": frontFramingLandscape,
        ]
        if let roundTripMillis { extras["rttMs"] = roundTripMillis }
        extras.merge(Self.dictionary(of: effects.current)) { _, effect in effect }
        camera.readDevice { [weak self] device, lens in
            var state = CameraControl.state(of: device, lens: lens)
            var caps = capabilitySnapshot
            if caps.isEmpty {
                caps = Self.capabilities(of: device, lens: lens,
                                         preset: StreamPreset(resolution: .fullHD, fps: 30),
                                         depth: currentDepthMode, cinematic: currentCinematicMode)
                Task { @MainActor in self?.cachedCameraCapabilities = caps }
            }
            self?.camera.readCinematicAperture { aperture, apertureMin, apertureMax, cinematicEnabled in
                state["simulatedAperture"] = aperture
                state["cinematicActive"] = cinematicEnabled
                state.merge(extras) { _, extra in extra }
                if cinematicEnabled {
                    caps["minSimulatedAperture"] = apertureMin
                    caps["maxSimulatedAperture"] = apertureMax
                }
                let ui = CameraUIState(state: state, caps: caps)
                Task { @MainActor in
                    if self?.cameraState != ui { self?.cameraState = ui }
                }
                guard connected else { return }
                state.merge(extras) { _, extra in extra }
                state["effectsMs"] = effects.current.isActive ? effects.lastProcessingMillis : 0
                state["visionMs"] = effects.current.isActive ? effects.lastVisionMillis : 0
                if let json = CameraControl.encode(state) {
                    server.sendMessage(json)
                }
            }
        }
    }

    private func refreshStats() {
        let stats = server.takeStats()
        fps = stats.frames
        megabitsPerSecond = Double(stats.bytes) * 8 / 1_000_000
        droppedFrames += stats.dropped
        roundTripMillis = stats.roundTripMillis
        wifiAddress = NetworkInfo.wifiAddress()
        if clientName != nil && !paused { adaptBitrate(droppedFrames: stats.dropped) }
        if !paused { camera.ensureRunning() } // recovers from thermal shutdowns and stuck sessions
    }

    /// Back off fast when the link drops frames, recover slowly when it keeps up.
    private func adaptBitrate(droppedFrames: Int) {
        let maximum = preset.bitrate(for: videoCodec)
        let floor = maximum * 3 / 10
        if droppedFrames > 0 {
            secondsWithoutDrops = 0
            let lowered = max(floor, targetBitrate * 3 / 4)
            guard lowered != targetBitrate else { return }
            targetBitrate = lowered
            encoderBitrate = lowered
            encoder.setBitrate(lowered)
        } else if targetBitrate < maximum {
            secondsWithoutDrops += 1
            guard secondsWithoutDrops >= 3 else { return }
            secondsWithoutDrops = 0
            targetBitrate = min(maximum, targetBitrate * 11 / 10)
            encoderBitrate = targetBitrate
            encoder.setBitrate(targetBitrate)
        }
    }
}

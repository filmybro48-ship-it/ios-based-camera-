import SwiftUI

/// Slider card with a title, live value and optional lock. While the finger is on it the slider
/// shows its own value; afterwards it follows the camera again.
struct ValueSlider: View {
    let title: String
    let systemImage: String
    var tint: Color = Palette.accent
    /// Live value from the camera, in the slider's own units.
    let value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String
    var locked: Bool? = nil
    var onLockTap: (() -> Void)? = nil
    let onChange: (Double) -> Void

    @State private var editingValue: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: systemImage).foregroundStyle(tint)
                Text(title).foregroundStyle(.white.opacity(0.8))
                Spacer(minLength: 4)
                Text(format(editingValue ?? value))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(value: editingValue ?? value))
                    .animation(.snappy(duration: 0.3), value: format(editingValue ?? value))
                if let locked {
                    Button { onLockTap?() } label: {
                        Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                            .foregroundStyle(locked ? Palette.warning : .white.opacity(0.4))
                            .contentTransition(.symbolEffect(.replace))
                            .symbolEffect(.bounce, value: locked)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(PressableStyle())
                }
            }
            .font(.system(size: 11, weight: .bold))

            Slider(value: Binding(get: { editingValue ?? value.clamped(range.lowerBound, range.upperBound) },
                                  set: { newValue in
                                      editingValue = newValue
                                      onChange(newValue)
                                  }),
                   in: range,
                   onEditingChanged: { editing in
                       guard !editing else { return }
                       // Give the camera a moment to report the new value before following it again.
                       Task {
                           try? await Task.sleep(for: .milliseconds(700))
                           editingValue = nil
                       }
                   })
                .tint(tint)
        }
        .padding(10)
        .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.08)))
    }
}

/// Cinematic aperture is committed once when the user releases the slider.
/// AVFoundation requires the simulated aperture to be set while capture is stopped.
struct CinematicApertureSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    let onCommit: (Double) -> Void
    @State private var pendingValue: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "camera.aperture").foregroundStyle(.purple)
                Text("Cinematic Aperture").foregroundStyle(.white.opacity(0.8))
                Spacer(minLength: 4)
                Text(String(format: "ƒ/%.1f", pendingValue ?? value))
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            .font(.system(size: 11, weight: .bold))
            Slider(value: Binding(get: {
                (pendingValue ?? value).clamped(range.lowerBound, range.upperBound)
            }, set: { pendingValue = $0 }), in: range, onEditingChanged: { editing in
                guard !editing, let finalValue = pendingValue else { return }
                onCommit(finalValue)
                pendingValue = nil
            })
            .tint(.purple)
        }
        .padding(10)
        .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.08)))
    }
}

// MARK: - Exposure

struct ExposurePanel: View {
    @EnvironmentObject private var engine: StreamEngine
    private var state: CameraUIState { engine.cameraState }

    /// 1/30 … 1/1000; 1/50 and 1/100 avoid flicker under 50 Hz lighting.
    private let shutterStops: [Double] = [33_333, 20_000, 16_667, 10_000, 8_333, 4_000, 2_000, 1_000]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionCaption(title: "Exposure", systemImage: "camera.aperture")
                Spacer()
                GlassChip(title: state.exposureAuto ? "Auto" : "Lock",
                          systemImage: state.exposureAuto ? "a.circle.fill" : "lock.fill",
                          active: !state.exposureAuto) { toggleExposureLock() }
                    .disabled(!state.manualExposure)
            }

            if state.cinematicActive,
               state.maxSimulatedAperture > state.minSimulatedAperture {
                CinematicApertureSlider(value: state.simulatedAperture,
                                         range: state.minSimulatedAperture...state.maxSimulatedAperture) {
                    engine.perform(["cmd": "aperture", "value": $0])
                }
            }

            Group {
            if state.exposureAuto {
                ValueSlider(title: "Brightness", systemImage: "plusminus.circle.fill", value: state.bias,
                            range: state.minBias...state.maxBias, format: { String(format: "%+.1f EV", $0) }) {
                    engine.perform(["cmd": "exposureBias", "value": $0])
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(availableStops, id: \.self) { stop in
                            GlassChip(title: "1/\(Int((1_000_000 / stop).rounded()))",
                                      active: abs(stop - state.shutterMicros) / stop < 0.08,
                                      font: .system(size: 12, weight: .bold, design: .monospaced)) {
                                engine.perform(["cmd": "exposureManual", "iso": state.iso, "shutterUs": stop])
                            }
                        }
                    }
                }
            }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: state.exposureAuto)

            HStack(spacing: 8) {
                ValueSlider(title: "ISO", systemImage: "sun.max.fill", tint: .orange, value: isoPosition(state.iso),
                            range: 0...1, format: { "\(Int(isoAt($0)))" }) {
                    engine.perform(["cmd": "exposureManual", "iso": isoAt($0), "shutterUs": state.shutterMicros])
                }
                .disabled(!state.manualExposure)
                ValueSlider(title: "Light", systemImage: "thermometer.medium", tint: .cyan, value: state.kelvin,
                            range: 2500...8000, format: { "\(Int($0)) K" }, locked: !state.whiteBalanceAuto,
                            onLockTap: toggleWhiteBalanceLock) {
                    engine.perform(["cmd": "wbManual", "kelvin": $0, "tint": state.tint])
                }
                .disabled(!state.manualWhiteBalance)
            }

            ValueSlider(title: state.focusAuto ? "Focus · auto" : "Focus", systemImage: "scope", tint: Palette.live,
                        value: state.lensPosition, range: 0...1, format: { "\(Int($0 * 100))%" },
                        locked: !state.focusAuto, onLockTap: toggleFocusLock) {
                engine.perform(["cmd": "focusManual", "lensPosition": $0])
            }
            .disabled(!state.manualFocus)
        }
    }

    private var availableStops: [Double] {
        shutterStops.filter { $0 >= state.minShutterMicros * 0.99 && $0 <= state.maxShutterMicros * 1.01 }
    }

    // ISO on a logarithmic scale: equal slider steps feel like equal brightness steps.
    private func isoAt(_ position: Double) -> Double {
        state.minISO * pow(state.maxISO / state.minISO, position)
    }

    private func isoPosition(_ iso: Double) -> Double {
        guard iso > state.minISO, state.maxISO > state.minISO else { return 0 }
        return (log(iso / state.minISO) / log(state.maxISO / state.minISO)).clamped(0, 1)
    }

    private func toggleExposureLock() {
        if state.exposureAuto {
            engine.perform(["cmd": "exposureManual", "iso": state.iso, "shutterUs": state.shutterMicros])
        } else {
            engine.perform(["cmd": "exposureAuto"])
        }
    }

    private func toggleWhiteBalanceLock() {
        if state.whiteBalanceAuto {
            engine.perform(["cmd": "wbManual", "kelvin": state.kelvin, "tint": state.tint])
        } else {
            engine.perform(["cmd": "wbAuto"])
        }
    }

    private func toggleFocusLock() {
        if state.focusAuto {
            engine.perform(["cmd": "focusManual", "lensPosition": state.lensPosition])
        } else {
            engine.perform(["cmd": "focusAuto"])
        }
    }
}

// MARK: - Color

struct ColorPanel: View {
    @EnvironmentObject private var engine: StreamEngine

    private let filters: [(ColorFilter, String)] = [
        (.none, "None"), (.cinema, "Cinema"), (.warm, "Warm"), (.cool, "Cool"),
        (.vivid, "Vivid"), (.soft, "Soft"), (.mono, "Mono"), (.noir, "Noir"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionCaption(title: "Color", systemImage: "sparkles")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(filters, id: \.0) { filter, title in
                        GlassChip(title: title, active: engine.effectSettings.filter == filter) {
                            var settings = engine.effectSettings
                            settings.filter = filter
                            engine.updateEffects(settings)
                        }
                    }
                }
            }
            ValueSlider(title: "Strength", systemImage: "dial.medium.fill", value: engine.effectSettings.filterAmount,
                        range: 0...1, format: { "\(Int($0 * 100))%" }) { amount in
                var settings = engine.effectSettings
                settings.filterAmount = amount
                engine.updateEffects(settings)
            }
            .disabled(engine.effectSettings.filter == .none)
            .opacity(engine.effectSettings.filter == .none ? 0.5 : 1)
        }
    }
}

// MARK: - Background

struct BackgroundPanel: View {
    @EnvironmentObject private var engine: StreamEngine

    private var settings: EffectSettings { engine.effectSettings }

    private func change(_ body: (inout EffectSettings) -> Void) {
        var updated = engine.effectSettings
        body(&updated)
        engine.updateEffects(updated)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionCaption(title: "Background", systemImage: "person.and.background.dotted")
                Spacer()
                if settings.background == .portrait || settings.background == .replace {
                    Text(engine.depthLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.secondaryText)
                        .transition(.opacity)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(BackgroundMode.allCases) { mode in
                        GlassChip(title: mode.title, active: settings.background == mode) {
                            withAnimation(.snappy) { change { $0.background = mode } }
                        }
                    }
                }
            }

            switch settings.background {
            case .portrait:
                ValueSlider(title: "Blur", systemImage: "camera.aperture", tint: .purple, value: settings.blur,
                            range: 0...1, format: { "\(Int($0 * 100))%" }) { value in change { $0.blur = value } }
            case .replace:
                backdrops
            case .chroma:
                backdrops
                ValueSlider(title: "Sensitivity", systemImage: "drop.halffull", tint: .green, value: settings.keySensitivity,
                            range: 0...1, format: { "\(Int($0 * 100))%" }) { value in change { $0.keySensitivity = value } }
                ValueSlider(title: "Edge softness", systemImage: "circle.dotted", tint: .green, value: settings.keySoftness,
                            range: 0...1, format: { "\(Int($0 * 100))%" }) { value in change { $0.keySoftness = value } }
                ValueSlider(title: "Remove spill", systemImage: "sparkles", tint: .green, value: settings.keySpill,
                            range: 0...1, format: { "\(Int($0 * 100))%" }) { value in change { $0.keySpill = value } }
                GlassChip(title: "Detect screen color", systemImage: "eyedropper") { engine.resampleKeyColor() }
            case .off:
                EmptyView()
            }

            HStack {
                SectionCaption(title: "Face", systemImage: "face.smiling")
                Spacer()
                GlassChip(title: "Tracking", systemImage: "person.crop.rectangle", active: settings.framing) {
                    change { $0.framing.toggle() }
                }
            }
            ValueSlider(title: "Skin smoothing", systemImage: "face.smiling", tint: .pink, value: settings.retouch,
                        range: 0...1, format: { $0 < 0.01 ? "off" : "\(Int($0 * 100))%" }) { value in change { $0.retouch = value } }
        }
    }

    private var backdrops: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Backdrop.allCases) { backdrop in
                    GlassChip(title: backdrop.title, active: settings.backdrop == backdrop) {
                        change { $0.backdrop = backdrop }
                    }
                }
            }
        }
    }
}

// MARK: - Stream

struct StreamPanel: View {
    @EnvironmentObject private var engine: StreamEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionCaption(title: "Stream", systemImage: "bolt.fill")
                Spacer()
                Toggle("120 fps", isOn: $engine.highFrameRateEnabled)
                    .labelsHidden()
                    .tint(Palette.accent)
                    .accessibilityLabel("Enable high frame rate capture")
            }
            Text("120 fps appears only for camera formats that iOS reports as supported.")
                .font(.system(size: 10))
                .foregroundStyle(Palette.secondaryText)
            HStack(spacing: 6) {
                ForEach(StreamResolution.allCases) { resolution in
                    GlassChip(title: resolution.title, active: engine.preset.resolution == resolution) {
                        engine.preset.resolution = resolution
                    }
                }
                Spacer(minLength: 0)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(engine.cameraState.supportedFrameRates, id: \.self) { fps in
                        GlassChip(title: "\(fps) fps", active: engine.preset.fps == fps) {
                            engine.preset.fps = fps
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                GlassChip(title: "Microphone", systemImage: engine.audioEnabled ? "mic.fill" : "mic.slash.fill",
                          active: engine.audioEnabled) { engine.audioEnabled.toggle() }
                AudioLevelBar(meter: engine.audioMeter)
            }
            if engine.microphoneDenied {
                Text("No microphone access: Settings → QBT Camera → Microphone.")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.danger)
            }

            VStack(spacing: 5) {
                infoRow("Connection", engine.clientName.map { $0 == "USB" ? "USB cable" : "Wi-Fi" } ?? "waiting for computer")
                infoRow("Wi-Fi address", engine.wifiAddress.map { "\($0) : \(QBTProtocol.videoPort)" } ?? "no Wi-Fi")
                if engine.clientName != nil {
                    infoRow("Stream", String(format: "%d fps · %.1f Mbps", engine.fps, engine.megabitsPerSecond))
                    infoRow("Encoder", "\(engine.encoderCodec.title) · \(engine.encoderStatus)",
                            color: engine.encoderStatus == "Active" ? Palette.live : Palette.warning)
                    if engine.encoderStatus == "Active" {
                        infoRow("Encoded format", "\(engine.encoderResolution) @ \(engine.encoderFPS) fps")
                    }
                    infoRow("Target bitrate", String(format: "%.1f Mbps", Double(engine.targetBitrate) / 1_000_000))
                    if engine.targetBitrate < engine.preset.bitrate(for: engine.videoCodec) {
                        infoRow("Adaptive quality", "\(engine.targetBitrate / 1_000_000) of \(engine.preset.bitrate(for: engine.videoCodec) / 1_000_000) Mbps")
                    }
                    if let roundTrip = engine.roundTripMillis {
                        infoRow("Network latency", String(format: "%.0f ms", roundTrip))
                    }
                }
                infoRow("Heat", engine.thermal.title, color: engine.thermal.color)
            }
            .padding(10)
            .background(.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    private func infoRow(_ title: String, _ value: String, color: Color = .white) -> some View {
        HStack {
            Text(title).foregroundStyle(Palette.secondaryText)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(color)
                .contentTransition(.numericText())
                .animation(.snappy, value: value)
        }
        .font(.system(size: 12, weight: .medium))
    }
}

struct AudioLevelBar: View {
    @ObservedObject var meter: AudioMeter

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.12))
                Capsule()
                    .fill(LinearGradient(colors: [Palette.live, .cyan, meter.level > 0.8 ? Palette.warning : .purple],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: proxy.size.width * CGFloat(min(1, meter.level * 1.6)))
                    .animation(.easeOut(duration: 0.12), value: meter.level)
            }
        }
        .frame(height: 8)
    }
}

extension ProcessInfo.ThermalState {
    /// iOS reports a level, not degrees.
    var title: String {
        switch self {
        case .nominal: "normal"
        case .fair: "warm"
        case .serious: "hot"
        case .critical: "overheating"
        @unknown default: "—"
        }
    }

    var color: Color {
        switch self {
        case .nominal: Palette.live
        case .fair: .yellow
        case .serious: Palette.warning
        case .critical: Palette.danger
        @unknown default: .white
        }
    }
}

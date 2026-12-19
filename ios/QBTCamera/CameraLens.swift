import AVFoundation

/// A Cinematic-capable device and a format discovered on that exact device.
struct CinematicCameraSelection {
    let device: AVCaptureDevice
    let format: AVCaptureDevice.Format
}

/// Physical cameras the phone UI and the PC can pick. Raw values are the wire names.
enum CameraLens: String, CaseIterable, Identifiable {
    case ultraWide = "ultrawide"
    case wide
    case telephoto = "tele"
    case front

    static let cinematicMaximumFPS = 30

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ultraWide: "0.5×"
        case .wide: "1×"
        case .telephoto: Self.telephotoTitle
        case .front: "Front"
        }
    }

    /// "3×" on a 14 Pro, "5×" on a 15 Pro Max: derived from where the triple camera switches lenses.
    private static let telephotoTitle: String = {
        guard let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) else { return "Tele" }
        let switchOvers = triple.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue)
        guard switchOvers.count >= 2, let wide = switchOvers.first, wide > 0, let tele = switchOvers.last else { return "Tele" }
        let factor = tele / wide
        return factor.rounded() == factor ? "\(Int(factor))×" : String(format: "%.1f×", factor)
    }()

    var device: AVCaptureDevice? {
        switch self {
        case .ultraWide:
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .telephoto:
            return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        case .front:
            // iPhone 17's Center Stage selfie camera is exposed as builtInUltraWideCamera.
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    /// Discover every plausible Cinematic camera for this physical side.
    /// The front implementation deliberately scans both Center Stage Ultra Wide and TrueDepth:
    /// the device that exposes the requested Cinematic format varies by iPhone generation.
    var cinematicDevices: [AVCaptureDevice] {
        guard #available(iOS 26.0, *) else { return [] }

        let position: AVCaptureDevice.Position
        let types: [AVCaptureDevice.DeviceType]
        switch self {
        case .front:
            position = .front
            types = [.builtInUltraWideCamera, .builtInTrueDepthCamera, .builtInWideAngleCamera]
        case .wide:
            position = .back
            types = [.builtInDualWideCamera, .builtInTripleCamera, .builtInDualCamera, .builtInWideAngleCamera]
        default:
            return []
        }

        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position)
        let rank = Dictionary(uniqueKeysWithValues: types.enumerated().map { item in (item.element, item.offset) })
        return discovery.devices.sorted {
            (rank[$0.deviceType] ?? Int.max) < (rank[$1.deviceType] ?? Int.max)
        }
    }

    /// Select a matching device/format pair together. Never take a format from one camera
    /// and apply it to another. Cinematic's own frame-rate range is authoritative and maxes
    /// out at 30 fps; a 60 fps Standard preset therefore probes Cinematic at 30 fps.
    func cinematicSelection(for preset: StreamPreset) -> CinematicCameraSelection? {
        guard #available(iOS 26.0, *) else { return nil }
        guard self == .front || self == .wide else { return nil }

        let (width, height) = preset.dimensions
        let requestedFPS = Double(min(preset.fps, Self.cinematicMaximumFPS))
        for device in cinematicDevices {
            let candidates = device.formats.filter { format in
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let exactDimensions = dimensions.width == width && dimensions.height == height
                let centerStageFrontFormat = self == .front
                    && dimensions.width == dimensions.height
                    && dimensions.width >= width
                    && format.supportedDynamicAspectRatios.contains(.ratio9x16)
                    && format.supportedDynamicAspectRatios.contains(.ratio16x9)
                guard (exactDimensions || centerStageFrontFormat),
                      subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                      format.isCinematicVideoCaptureSupported,
                      let cinematicRange = format.videoFrameRateRangeForCinematicVideo else { return false }
                // activeVideoMin/MaxFrameDuration are validated against the ordinary
                // videoSupportedFrameRateRanges, even when Cinematic is enabled.
                let standardRangeSupportsFPS = format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= requestedFPS && requestedFPS <= $0.maxFrameRate
                }
                return standardRangeSupportsFPS
                    && cinematicRange.minFrameRate <= requestedFPS
                    && requestedFPS <= cinematicRange.maxFrameRate
            }
            if let format = candidates.min(by: { left, right in
                if left.isVideoBinned != right.isVideoBinned { return !left.isVideoBinned }
                return left.videoFieldOfView > right.videoFieldOfView
            }) {
                return CinematicCameraSelection(device: device, format: format)
            }
        }
        return nil
    }

    /// Returns the Center Stage front-camera format that can provide the requested
    /// resolution and frame rate while supporting both native portrait and landscape crops.
    /// This is a Standard-mode capability: Cinematic and depth sessions must not apply
    /// the dynamic crop to their separate capture graphs.
    static func frontFramingFormat(on device: AVCaptureDevice, preset: StreamPreset) -> AVCaptureDevice.Format? {
        guard #available(iOS 26.0, *),
              device.position == .front,
              device.deviceType == .builtInUltraWideCamera else { return nil }

        let (targetWidth, _) = preset.dimensions
        let candidates = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return dimensions.width == dimensions.height
                && dimensions.width >= targetWidth
                && subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                && format.supportedDynamicAspectRatios.contains(.ratio9x16)
                && format.supportedDynamicAspectRatios.contains(.ratio16x9)
                && format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= Double(preset.fps) && Double(preset.fps) <= $0.maxFrameRate
                }
        }

        return candidates.min { left, right in
            if left.isVideoBinned != right.isVideoBinned { return !left.isVideoBinned }
            let leftWidth = CMVideoFormatDescriptionGetDimensions(left.formatDescription).width
            let rightWidth = CMVideoFormatDescriptionGetDimensions(right.formatDescription).width
            if leftWidth != rightWidth { return leftWidth < rightWidth }
            return left.videoFieldOfView > right.videoFieldOfView
        }
    }

    /// Frame rates supported by the selected physical sensor at a given output size.
    /// 4K100/120 are deliberately restricted to the rear Fusion Main (wide) camera;
    /// every other sensor is exposed only when its own AVFoundation format reports it.
    static func supportedFrameRates(on device: AVCaptureDevice, lens: CameraLens,
                                    resolution: StreamResolution, depth: Bool = false) -> [Int] {
        let (width, height) = resolution.dimensions
        return StreamPreset.frameRates.filter { fps in
            if resolution == .uhd4K, fps >= 100, lens != .wide { return false }

            let preset = StreamPreset(resolution: resolution, fps: fps)
            if !depth, lens == .front,
               frontFramingFormat(on: device, preset: preset) != nil {
                return true
            }

            return device.formats.contains { format in
                let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let pixelFormatOK = subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || (depth && subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                let sizeOK = dimensions.width == width
                    && (dimensions.height == height || (depth && dimensions.height == width * 3 / 4))
                return sizeOK && pixelFormatOK
                    && format.videoSupportedFrameRateRanges.contains {
                        $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate
                    }
                    && (!depth || !format.supportedDepthDataFormats.isEmpty)
            }
        }
    }

    /// Rates available for a user-selected lens and capture graph. Cinematic is
    /// independently constrained by Apple's Cinematic-specific range (30 fps max).
    func supportedFrameRates(for resolution: StreamResolution, depthMode: Bool = false,
                             cinematicMode: Bool = false) -> [Int] {
        if cinematicMode {
            guard #available(iOS 26.0, *) else { return [] }
            return StreamPreset.frameRates.filter { fps in
                fps <= Self.cinematicMaximumFPS
                    && cinematicSelection(for: StreamPreset(resolution: resolution, fps: fps)) != nil
            }
        }

        guard let standardDevice = device else { return [] }
        guard depthMode else {
            return Self.supportedFrameRates(on: standardDevice, lens: self, resolution: resolution)
        }

        // CameraCapture selects the depth graph only when that exact resolution/FPS
        // has a compatible depth format; otherwise it falls back to the normal sensor.
        // Advertise the union so the UI doesn't hide valid Standard rates in Depth mode.
        let standardRates = Self.supportedFrameRates(on: standardDevice, lens: self, resolution: resolution)
        let depthRates = depthDevice.map {
            Self.supportedFrameRates(on: $0, lens: self, resolution: resolution, depth: true)
        } ?? []
        return Set(standardRates + depthRates).sorted()
    }

    /// The same camera with a depth sensor next to it: LiDAR behind the main camera,
    /// TrueDepth at the front. Other lenses have no depth.
    var depthDevice: AVCaptureDevice? {
        switch self {
        case .wide: AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
        case .front: AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
        default: nil
        }
    }

    /// Lenses this iPhone actually has.
    static let available: [CameraLens] = allCases.filter { $0.device != nil }
}

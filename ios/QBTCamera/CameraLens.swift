import AVFoundation

/// Physical cameras the phone UI and the PC can pick. Raw values are the wire names.
enum CameraLens: String, CaseIterable, Identifiable {
    case ultraWide = "ultrawide"
    case wide
    case telephoto = "tele"
    case front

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
            // Apple documents the iPhone 17 Center Stage selfie camera as the
            // front-facing builtInUltraWideCamera. Prefer it explicitly so its
            // native dynamic 9:16 / 16:9 framing formats are actually selected.
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    /// Native Cinematic capture is only available through the dual-wide rear camera
    /// and TrueDepth front camera. Do not silently substitute an unrelated lens.
    var cinematicDevice: AVCaptureDevice? {
        guard #available(iOS 26.0, *) else { return nil }
        // Resolve front TrueDepth directly. Format support is checked later, after
        // Center Stage has been disabled and the capture session is reconfigured.
        // Requiring a Cinematic format during discovery can incorrectly hide the
        // TrueDepth device while the Center Stage front camera effect is active.
        if self == .front {
            let discovery = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInTrueDepthCamera],
                mediaType: .video,
                position: .front
            )
            return discovery.devices.first
        }

        let types: [AVCaptureDevice.DeviceType]
        switch self {
        case .wide:
            types = [.builtInDualWideCamera, .builtInTripleCamera, .builtInDualCamera, .builtInWideAngleCamera]
        default:
            return nil
        }
        let devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        for type in types {
            if let device = devices.first(where: { $0.deviceType == type }),
               device.formats.contains(where: { $0.isCinematicVideoCaptureSupported }) {
                return device
            }
        }
        return nil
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

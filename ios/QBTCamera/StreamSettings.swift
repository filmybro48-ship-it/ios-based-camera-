import CoreGraphics

enum StreamResolution: String, CaseIterable, Identifiable {
    case hd720
    case fullHD
    case uhd4K

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hd720: "720p"
        case .fullHD: "1080p"
        case .uhd4K: "4K"
        }
    }

    /// Landscape sensor dimensions; rotation to portrait happens on the capture connection.
    var dimensions: (width: Int32, height: Int32) {
        switch self {
        case .hd720: (1280, 720)
        case .fullHD: (1920, 1080)
        case .uhd4K: (3840, 2160)
        }
    }
}

struct StreamPreset: Equatable {
    var resolution: StreamResolution
    var fps: Int

    /// Discrete rates the app can negotiate. Each camera/resolution only advertises
    /// rates present in that device format's AVFrameRateRange.
    static let frameRates = [24, 25, 30, 50, 60, 100, 120]
    static let defaultFrameRates = [30, 60]

    var dimensions: (width: Int32, height: Int32) { resolution.dimensions }

    /// High-frame-rate streams need a proportionally larger target bitrate.
    /// Adaptive bitrate control can lower this when the link cannot sustain it.
    var bitrate: Int {
        switch resolution {
        case .hd720:
            fps >= 100 ? 18_000_000 : fps >= 60 ? 9_000_000 : 6_000_000
        case .fullHD:
            fps >= 100 ? 32_000_000 : fps >= 60 ? 16_000_000 : 10_000_000
        case .uhd4K:
            fps >= 100 ? 80_000_000 : fps >= 60 ? 40_000_000 : 35_000_000
        }
    }

    /// HEVC achieves comparable visual quality at a lower target rate than H.264.
    /// Keep this as a real encoder target, not just a label in the UI.
    func bitrate(for codec: VideoCodec) -> Int {
        codec == .hevc ? bitrate * 65 / 100 : bitrate
    }
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case standard
    case depth
    case cinematic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .depth: "Depth"
        case .cinematic: "Cinematic"
        }
    }
}

enum VideoOrientation: String, CaseIterable, Identifiable {
    case auto
    case landscape
    case landscapeFlipped
    case portrait

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "Auto"
        case .landscape: "Landscape"
        case .landscapeFlipped: "Landscape, flipped"
        case .portrait: "Portrait"
        }
    }

    /// Fixed rotation for the capture connection, or nil to follow the phone's physical orientation.
    var fixedAngle: CGFloat? {
        switch self {
        case .auto: nil
        case .landscape: 0
        case .landscapeFlipped: 180
        case .portrait: 90
        }
    }
}

import AVFoundation
import CoreMedia
import Foundation

// MARK: - Formatting Helpers

enum CameraFormatting {
    static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a)
        var y = abs(b)
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return max(x, 1)
    }

    /// Returns a clean aspect ratio label such as "16:9", "4:3", "3:2", or "1.78:1".
    static func aspectRatioLabel(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "—" }
        let ratio = Double(width) / Double(height)

        let knownRatios: [(String, Double)] = [
            ("16:9", 16.0 / 9.0),
            ("16:10", 16.0 / 10.0),
            ("3:2", 3.0 / 2.0),
            ("4:3", 4.0 / 3.0),
            ("5:4", 5.0 / 4.0),
            ("1:1", 1.0),
            ("4:5", 4.0 / 5.0),
            ("3:4", 3.0 / 4.0),
            ("2:3", 2.0 / 3.0),
            ("9:16", 9.0 / 16.0),
            ("21:9", 21.0 / 9.0),
            ("17:9", 17.0 / 9.0),
            ("11:9", 11.0 / 9.0),
            ("6:5", 6.0 / 5.0)
        ]

        for (label, value) in knownRatios {
            if abs(ratio - value) / value < 0.015 {
                return label
            }
        }

        let divisor = gcd(width, height)
        let rw = width / divisor
        let rh = height / divisor
        if rw <= 24 && rh <= 24 {
            return "\(rw):\(rh)"
        }
        return String(format: "%.2f:1", ratio)
    }

    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        let chars = bytes.map { byte -> Character in
            if byte >= 32 && byte <= 126 {
                return Character(UnicodeScalar(byte))
            }
            return "?"
        }
        return String(chars).trimmingCharacters(in: .whitespaces)
    }

    static func pixelFormatFriendlyName(_ fourCC: String) -> String {
        switch fourCC {
        case "420v": return "NV12 Video"
        case "420f": return "NV12 Full"
        case "yuvs": return "YUY2 4:2:2"
        case "2vuy": return "UYVY 4:2:2"
        case "BGRA": return "BGRA 32-bit"
        case "ARGB": return "ARGB 32-bit"
        case "dmb1", "jpeg", "MJPG": return "MJPEG"
        case "x420": return "NV12 10-bit"
        case "xf20": return "NV12 Full 10-bit"
        case "422r": return "4:2:2 10-bit"
        default: return fourCC
        }
    }

    static func formatFPS(_ fps: Double) -> String {
        if abs(fps.rounded() - fps) < 0.05 {
            return String(format: "%.0f", fps.rounded())
        }
        return String(format: "%.2f", fps)
    }

    static func formatMegapixels(width: Int, height: Int) -> String {
        let mp = Double(width * height) / 1_000_000.0
        if mp >= 10 {
            return String(format: "%.1f MP", mp)
        }
        return String(format: "%.2f MP", mp)
    }
}

// MARK: - Device Info

struct CameraDeviceInfo: Identifiable, Equatable {
    let id: String
    let localizedName: String
    let manufacturer: String
    let deviceTypeLabel: String
    let isContinuityCamera: Bool
    let isDeskView: Bool
    let isExternal: Bool

    init(device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.localizedName = device.localizedName
        self.manufacturer = device.manufacturer
        self.isContinuityCamera = device.isContinuityCamera
        self.isDeskView = device.deviceType == .deskViewCamera
        self.isExternal = device.deviceType == .external

        if device.deviceType == .deskViewCamera {
            self.deviceTypeLabel = "Desk View"
        } else if device.isContinuityCamera || device.deviceType == .continuityCamera {
            self.deviceTypeLabel = "Continuity"
        } else if device.deviceType == .builtInWideAngleCamera {
            self.deviceTypeLabel = "Built-in"
        } else if device.deviceType == .external {
            self.deviceTypeLabel = "External"
        } else {
            self.deviceTypeLabel = "Camera"
        }
    }
}

// MARK: - Format Info

struct CameraFormatInfo: Identifiable, Equatable {
    let id: String
    let width: Int
    let height: Int
    let aspectRatio: Double
    let aspectLabel: String
    let pixelArea: Int
    let fourCC: String
    let pixelFormatName: String
    let minFPS: Double
    let maxFPS: Double
    let fpsRangeLabel: String
    let supportsCenterStage: Bool
    let supportsPortraitEffect: Bool
    let supportsStudioLight: Bool
    let supportsReactions: Bool
    let supportsBackgroundReplacement: Bool
    let formatIndex: Int

    var resolutionLabel: String { "\(width)×\(height)" }
    var megapixelsLabel: String { CameraFormatting.formatMegapixels(width: width, height: height) }
    var dedupKey: String { "\(width)x\(height)@\(Int((maxFPS * 10).rounded()))" }

    static func make(from format: AVCaptureDevice.Format, index: Int) -> CameraFormatInfo {
        let desc = format.formatDescription
        let dims = CMVideoFormatDescriptionGetDimensions(desc)
        let width = Int(dims.width)
        let height = Int(dims.height)
        let aspect = height > 0 ? Double(width) / Double(height) : 1.0
        let aspectLabel = CameraFormatting.aspectRatioLabel(width: width, height: height)
        let subtype = CMFormatDescriptionGetMediaSubType(desc)
        let fourCC = CameraFormatting.fourCCString(subtype)
        let pixelFormatName = CameraFormatting.pixelFormatFriendlyName(fourCC)

        var minFPS = Double.greatestFiniteMagnitude
        var maxFPS = 0.0
        for range in format.videoSupportedFrameRateRanges {
            minFPS = min(minFPS, range.minFrameRate)
            maxFPS = max(maxFPS, range.maxFrameRate)
        }
        if minFPS == Double.greatestFiniteMagnitude { minFPS = 0 }

        let fpsRangeLabel: String
        if maxFPS <= 0 {
            fpsRangeLabel = "—"
        } else if abs(maxFPS - minFPS) < 0.25 {
            fpsRangeLabel = "\(CameraFormatting.formatFPS(maxFPS)) fps"
        } else {
            fpsRangeLabel = "\(CameraFormatting.formatFPS(minFPS))–\(CameraFormatting.formatFPS(maxFPS)) fps"
        }

        let supportsBackgroundReplacement: Bool
        if #available(macOS 15.0, *) {
            supportsBackgroundReplacement = format.isBackgroundReplacementSupported
        } else {
            supportsBackgroundReplacement = false
        }

        return CameraFormatInfo(
            id: "\(index)-\(width)x\(height)-\(fourCC)-\(Int(maxFPS.rounded()))",
            width: width,
            height: height,
            aspectRatio: aspect,
            aspectLabel: aspectLabel,
            pixelArea: width * height,
            fourCC: fourCC,
            pixelFormatName: pixelFormatName,
            minFPS: minFPS,
            maxFPS: maxFPS,
            fpsRangeLabel: fpsRangeLabel,
            supportsCenterStage: format.isCenterStageSupported,
            supportsPortraitEffect: format.isPortraitEffectSupported,
            supportsStudioLight: format.isStudioLightSupported,
            supportsReactions: format.reactionEffectsSupported,
            supportsBackgroundReplacement: supportsBackgroundReplacement,
            formatIndex: index
        )
    }
}

// MARK: - Sort Mode

enum FormatSortMode: String, CaseIterable, Identifiable {
    case maxArea = "Area"
    case aspect = "Aspect"
    case fps = "FPS"

    var id: String { rawValue }
}

// MARK: - Crop Guide

enum CropGuide: String, CaseIterable, Identifiable {
    case none = "Off"
    case ratio16x9 = "16:9"
    case ratio16x10 = "16:10"
    case ratio3x2 = "3:2"
    case ratio4x3 = "4:3"
    case ratio5x4 = "5:4"
    case ratio1x1 = "1:1"
    case ratio4x5 = "4:5"
    case ratio9x16 = "9:16"
    case ratio21x9 = "21:9"

    var id: String { rawValue }

    var targetRatio: Double? {
        switch self {
        case .none: return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio16x10: return 16.0 / 10.0
        case .ratio3x2: return 3.0 / 2.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio5x4: return 5.0 / 4.0
        case .ratio1x1: return 1.0
        case .ratio4x5: return 4.0 / 5.0
        case .ratio9x16: return 9.0 / 16.0
        case .ratio21x9: return 21.0 / 9.0
        }
    }

    struct CropMetrics {
        let normalizedRect: CGRect
        let cropWidth: Int
        let cropHeight: Int
        let percentCutOff: Double
        let cutDirection: String // "sides", "top/bottom", or "none"
    }

    func metrics(forWidth width: Int, height: Int) -> CropMetrics? {
        guard let target = targetRatio, width > 0, height > 0 else { return nil }
        let frameRatio = Double(width) / Double(height)

        let normRect: CGRect
        let cropW: Int
        let cropH: Int
        let direction: String

        if abs(frameRatio - target) / max(frameRatio, target) < 0.005 {
            normRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            cropW = width
            cropH = height
            direction = "none"
        } else if frameRatio > target {
            // Frame is wider than guide -> sides would be cut off
            let normW = target / frameRatio
            let originX = (1.0 - normW) / 2.0
            normRect = CGRect(x: originX, y: 0, width: normW, height: 1)
            cropW = Int((Double(width) * normW).rounded())
            cropH = height
            direction = "sides"
        } else {
            // Frame is taller than guide -> top & bottom would be cut off
            let normH = frameRatio / target
            let originY = (1.0 - normH) / 2.0
            normRect = CGRect(x: 0, y: originY, width: 1, height: normH)
            cropW = width
            cropH = Int((Double(height) * normH).rounded())
            direction = "top/bottom"
        }

        let keptFraction = Double(normRect.width * normRect.height)
        let cutOff = max(0, (1.0 - keptFraction) * 100.0)
        return CropMetrics(
            normalizedRect: normRect,
            cropWidth: cropW,
            cropHeight: cropH,
            percentCutOff: cutOff,
            cutDirection: direction
        )
    }
}

// MARK: - Live Effect State

struct CameraEffectState: Equatable {
    var centerStageControlMode: AVCaptureDevice.CenterStageControlMode = .user
    var centerStageEnabled: Bool = false
    var centerStageActive: Bool = false
    var portraitEffectActive: Bool = false
    var studioLightActive: Bool = false
    var backgroundReplacementActive: Bool = false
    var reactionEffectsEnabled: Bool = false

    var activeEffectsSummary: [String] {
        var list: [String] = []
        if centerStageActive { list.append("Center Stage") }
        if portraitEffectActive { list.append("Portrait") }
        if studioLightActive { list.append("Studio Light") }
        if backgroundReplacementActive { list.append("Background Replacement") }
        return list
    }

    var controlModeLabel: String {
        switch centerStageControlMode {
        case .user: return "Control Center"
        case .app: return "App Exclusive"
        case .cooperative: return "Cooperative"
        @unknown default: return "System"
        }
    }
}

// MARK: - Live Frame Stats

struct LiveFrameStats: Equatable {
    var width: Int = 0
    var height: Int = 0
    var fourCC: String = "—"
    var measuredFPS: Double = 0
    var hasFrame: Bool = false

    var resolutionLabel: String {
        hasFrame ? "\(width)×\(height)" : "—"
    }

    var aspectLabel: String {
        hasFrame ? CameraFormatting.aspectRatioLabel(width: width, height: height) : "—"
    }
}

import AVFoundation
import AudioToolbox
import CoreAudioTypes
import Foundation
import PSP
import simd

/// Acoustic, spatial-group, and channel-strip routing mode of an individual Stage microphone channel.
public enum MicrophonePickup: String, Codable, CaseIterable, Identifiable, Sendable {
    case omni          = "Omni"
    case subcardioid   = "Subcardioid"
    case cardioid      = "Cardioid"
    case supercardioid = "Supercardioid"
    case hypercardioid = "Hypercardioid"
    case figure8       = "Figure-8"
    case lowFrequency  = "Low-Frequency"

    public var id: String { rawValue }
    public var title: String { rawValue }

    /// Exact 1st-order polar pattern weight `p ∈ [0, 1]` matching `MUTE.PSP.GA.Transducer3D`
    /// (`G(θ) = (1 - p) + p * cos(θ)`):
    /// - `.omni` / `.lowFrequency`: `0.0`
    /// - `.subcardioid`: `0.25`
    /// - `.cardioid`: `0.5`
    /// - `.supercardioid`: `(3 - √3) / 2 ≈ 0.6339745962155614`
    /// - `.hypercardioid`: `0.75`
    /// - `.figure8`: `1.0`
    public var polarPattern: Double {
        switch self {
        case .omni, .lowFrequency: return 0.0
        case .subcardioid:         return 0.25
        case .cardioid:            return 0.5
        case .supercardioid:       return GA.Transducer3D.supercardioidPolarPattern
        case .hypercardioid:       return 0.75
        case .figure8:             return 1.0
        }
    }

    /// Backward-compatible `[0, 1]` omni-to-cardioid weight matching `GA.Transducer3D.cardioid`
    /// (`min(1.0, polarPattern * 2.0)`: `0.0` = omni, `0.5` = subcardioid, `1.0` = cardioid and tighter).
    public var polarCardioidWeight: Double {
        switch self {
        case .omni, .lowFrequency: return 0.0
        case .subcardioid:         return 0.5
        case .cardioid, .supercardioid, .hypercardioid, .figure8:
            return 1.0
        }
    }

    /// Build a `MUTE.PSP.GA.Transducer3D` with this pickup's exact 1st-order `polarPattern`.
    public func transducer(
        position: SIMD3<Double>,
        direction: SIMD3<Double> = .zero
    ) -> GA.Transducer3D {
        GA.Transducer3D(position: position, direction: direction, polarPattern: polarPattern)
    }

    /// Built-in low-pass cutoff [Hz] (`120.0` for `.lowFrequency`, `nil` for full-range).
    public var lowPassCutoffHz: Double? {
        switch self {
        case .omni, .subcardioid, .cardioid, .supercardioid, .hypercardioid, .figure8:
            return nil
        case .lowFrequency:
            return 120.0
        }
    }

    /// Whether this pickup participates in `"All Mics"` array centroid, group move/rotate, and `"All Mics"` batch actions.
    public var participatesInArrayGroup: Bool {
        switch self {
        case .omni, .subcardioid, .cardioid, .supercardioid, .hypercardioid, .figure8:
            return true
        case .lowFrequency:
            return false
        }
    }

    /// Whether this pickup joins `Link Processing` (`true`) or owns an isolated independent channel strip (`false`).
    public var participatesInLinkedProcessing: Bool {
        switch self {
        case .omni, .subcardioid, .cardioid, .supercardioid, .hypercardioid, .figure8:
            return true
        case .lowFrequency:
            return false
        }
    }

    /// Whether switching a channel into this pickup mode resets its insert EQ & Compressor to `Bypass` by default.
    public var defaultsInsertChainToBypass: Bool {
        switch self {
        case .omni, .subcardioid, .cardioid, .supercardioid, .hypercardioid, .figure8:
            return false
        case .lowFrequency:
            return true
        }
    }
}

/// Semantic & spatial speaker descriptor resolved directly from CoreAudio `AVAudioFormat` / `AVAudioChannelLayout`.
///
/// Unit `direction` uses Stage acoustic coordinates relative to the listener:
/// - `+X`: right (`+90°` azimuth), `-X`: left (`-90°` azimuth)
/// - `+Y`: front (`0°` azimuth), `-Y`: rear (`±180°` azimuth)
/// - `+Z`: zenith (`+90°` elevation), `-Z`: nadir (`-90°` elevation)
public struct StageChannel: Equatable, Sendable {
    public let index: Int
    public let label: AudioChannelLabel
    public let shortName: String
    public let menuTitle: String
    public let isLFE: Bool
    public let direction: SIMD3<Double>?

    public var defaultPickup: MicrophonePickup {
        isLFE ? .lowFrequency : .omni
    }

    public init(
        index: Int,
        label: AudioChannelLabel,
        shortName: String,
        menuTitle: String,
        isLFE: Bool,
        direction: SIMD3<Double>?
    ) {
        self.index = index
        self.label = label
        self.shortName = shortName
        self.menuTitle = menuTitle
        self.isLFE = isLFE
        self.direction = direction
    }

    public static func defaultChannels(count: Int) -> [StageChannel] {
        let n = max(1, count)
        if n == 1 {
            return [StageChannel(index: 0, label: kAudioChannelLabel_Mono, shortName: "M", menuTitle: "Mic 1", isLFE: false, direction: nil)]
        }
        if n == 2 {
            return [
                StageChannel(index: 0, label: kAudioChannelLabel_Left, shortName: "L", menuTitle: "Mic L", isLFE: false, direction: spherical(azimuthDeg: -30, elevationDeg: 0)),
                StageChannel(index: 1, label: kAudioChannelLabel_Right, shortName: "R", menuTitle: "Mic R", isLFE: false, direction: spherical(azimuthDeg: 30, elevationDeg: 0)),
            ]
        }
        return (0..<n).map { i in
            StageChannel(
                index: i,
                label: kAudioChannelLabel_Discrete_0 | UInt32(i),
                shortName: "M\(i + 1)",
                menuTitle: "Mic \(i + 1)",
                isLFE: false,
                direction: nil
            )
        }
    }

    /// Standard CoreAudio / ITU-R BS.775 5.1 layout (`kAudioChannelLayoutTag_AudioUnit_5_1` = `L, R, C, LFE, Ls, Rs`).
    public static func surround5_1() -> [StageChannel] {
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_AudioUnit_5_1) else {
            return defaultChannels(count: 6)
        }
        return channels(channelCount: 6, channelLayout: layout)
    }

    /// Extract per-channel roles, labels, LFE flags, and 3D unit speaker directions from an `AVAudioFormat`.
    public static func channels(for format: AVAudioFormat) -> [StageChannel] {
        channels(channelCount: Int(format.channelCount), channelLayout: format.channelLayout)
    }

    public static func channels(channelCount: Int, channelLayout: AVAudioChannelLayout?) -> [StageChannel] {
        let count = max(1, channelCount)
        guard let channelLayout else {
            return defaultChannels(count: count)
        }
        let tag = channelLayout.layoutTag
        let highWord = tag & 0xFFFF_0000
        if highWord == kAudioChannelLayoutTag_DiscreteInOrder
            || highWord == kAudioChannelLayoutTag_Unknown
            || highWord == kAudioChannelLayoutTag_HOA_ACN_SN3D
            || highWord == kAudioChannelLayoutTag_HOA_ACN_N3D {
            return defaultChannels(count: count)
        }

        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            let raw = UnsafeRawPointer(channelLayout.layout)
            let numDesc = Int(channelLayout.layout.pointee.mNumberChannelDescriptions)
            guard numDesc > 0,
                  let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else {
                return defaultChannels(count: count)
            }
            let base = raw.advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<count).map { idx in
                if idx < numDesc {
                    return makeChannel(index: idx, total: count, desc: base[idx])
                }
                return discreteChannel(index: idx, total: count)
            }
        }

        var mutableTag = tag
        var propSize: UInt32 = 0
        let tagSize = UInt32(MemoryLayout<AudioChannelLayoutTag>.size)
        guard AudioFormatGetPropertyInfo(
            kAudioFormatProperty_ChannelLayoutForTag,
            tagSize,
            &mutableTag,
            &propSize
        ) == noErr, propSize >= UInt32(MemoryLayout<AudioChannelLayout>.size) else {
            return defaultChannels(count: count)
        }

        let rawBuf = UnsafeMutableRawPointer.allocate(
            byteCount: Int(propSize),
            alignment: MemoryLayout<AudioChannelLayout>.alignment
        )
        defer { rawBuf.deallocate() }
        rawBuf.initializeMemory(as: UInt8.self, repeating: 0, count: Int(propSize))

        guard AudioFormatGetProperty(
            kAudioFormatProperty_ChannelLayoutForTag,
            tagSize,
            &mutableTag,
            &propSize,
            rawBuf
        ) == noErr else {
            return defaultChannels(count: count)
        }

        let aclPtr = rawBuf.assumingMemoryBound(to: AudioChannelLayout.self)
        let numDesc = Int(aclPtr.pointee.mNumberChannelDescriptions)
        guard numDesc > 0,
              let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else {
            return defaultChannels(count: count)
        }
        let base = UnsafeRawPointer(rawBuf).advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
        return (0..<count).map { idx in
            if idx < numDesc {
                return makeChannel(index: idx, total: count, desc: base[idx])
            }
            return discreteChannel(index: idx, total: count)
        }
    }

    private static func discreteChannel(index: Int, total: Int) -> StageChannel {
        let short = total == 2 ? (index == 0 ? "L" : "R") : (total == 1 ? "M" : "M\(index + 1)")
        let menu = total == 2 ? (index == 0 ? "Mic L" : "Mic R") : "Mic \(index + 1)"
        return StageChannel(
            index: index,
            label: kAudioChannelLabel_Discrete_0 | UInt32(index),
            shortName: short,
            menuTitle: menu,
            isLFE: false,
            direction: nil
        )
    }

    private static func makeChannel(index: Int, total: Int, desc: AudioChannelDescription) -> StageChannel {
        let label = desc.mChannelLabel
        let isLFE = (label == kAudioChannelLabel_LFEScreen || label == kAudioChannelLabel_LFE2)
        let names = namesForLabel(label, index: index, total: total)
        let dir: SIMD3<Double>?
        if isLFE || total == 1 {
            dir = nil
        } else if desc.mChannelFlags.contains(.rectangularCoordinates) {
            let v = SIMD3(Double(desc.mCoordinates.0), Double(desc.mCoordinates.1), Double(desc.mCoordinates.2))
            let len = simd_length(v)
            dir = len > 1e-6 ? (v / len) : SIMD3(0, 1, 0)
        } else if desc.mChannelFlags.contains(.sphericalCoordinates) {
            dir = spherical(azimuthDeg: Double(desc.mCoordinates.0), elevationDeg: Double(desc.mCoordinates.1))
        } else {
            dir = directionForLabel(label)
        }
        return StageChannel(
            index: index,
            label: label,
            shortName: names.short,
            menuTitle: names.menu,
            isLFE: isLFE,
            direction: dir
        )
    }

    private static func spherical(azimuthDeg: Double, elevationDeg: Double) -> SIMD3<Double> {
        let az = azimuthDeg * (.pi / 180.0)
        let el = elevationDeg * (.pi / 180.0)
        let cosEl = cos(el)
        return SIMD3(sin(az) * cosEl, cos(az) * cosEl, sin(el))
    }

    private static func namesForLabel(_ label: AudioChannelLabel, index: Int, total: Int) -> (short: String, menu: String) {
        if total == 1 { return ("M", "Mic 1") }
        switch label {
        case kAudioChannelLabel_Left:
            return ("L", "Mic L")
        case kAudioChannelLabel_Right:
            return ("R", "Mic R")
        case kAudioChannelLabel_Center, kAudioChannelLabel_Mono:
            return ("C", "Mic C")
        case kAudioChannelLabel_LFEScreen:
            return ("LFE", "Mic LFE")
        case kAudioChannelLabel_LFE2:
            return ("LFE2", "Mic LFE2")
        case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect:
            return ("Ls", "Mic Ls")
        case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect:
            return ("Rs", "Mic Rs")
        case kAudioChannelLabel_RearSurroundLeft:
            return ("Rls", "Mic Rls")
        case kAudioChannelLabel_RearSurroundRight:
            return ("Rrs", "Mic Rrs")
        case kAudioChannelLabel_CenterSurround:
            return ("Cs", "Mic Cs")
        case kAudioChannelLabel_LeftCenter:
            return ("Lc", "Mic Lc")
        case kAudioChannelLabel_RightCenter:
            return ("Rc", "Mic Rc")
        case kAudioChannelLabel_LeftWide:
            return ("Lw", "Mic Lw")
        case kAudioChannelLabel_RightWide:
            return ("Rw", "Mic Rw")
        case kAudioChannelLabel_VerticalHeightLeft:
            return ("Vhl", "Mic Vhl")
        case kAudioChannelLabel_VerticalHeightCenter:
            return ("Vhc", "Mic Vhc")
        case kAudioChannelLabel_VerticalHeightRight:
            return ("Vhr", "Mic Vhr")
        case kAudioChannelLabel_TopCenterSurround:
            return ("Tcs", "Mic Tcs")
        case kAudioChannelLabel_TopBackLeft, 49: // LeftTopRear
            return ("Ltr", "Mic Ltr")
        case kAudioChannelLabel_TopBackCenter, 50: // CenterTopRear
            return ("Ctr", "Mic Ctr")
        case kAudioChannelLabel_TopBackRight, 51: // RightTopRear
            return ("Rtr", "Mic Rtr")
        case 45: // LeftTopMiddle
            return ("Ltm", "Mic Ltm")
        case 47: // RightTopMiddle
            return ("Rtm", "Mic Rtm")
        default:
            let s = total == 2 ? (index == 0 ? "L" : "R") : "M\(index + 1)"
            let m = total == 2 ? (index == 0 ? "Mic L" : "Mic R") : "Mic \(index + 1)"
            return (s, m)
        }
    }

    private static func directionForLabel(_ label: AudioChannelLabel) -> SIMD3<Double>? {
        switch label {
        case kAudioChannelLabel_Center:
            return spherical(azimuthDeg: 0, elevationDeg: 0)
        case kAudioChannelLabel_Left:
            return spherical(azimuthDeg: -30, elevationDeg: 0)
        case kAudioChannelLabel_Right:
            return spherical(azimuthDeg: 30, elevationDeg: 0)
        case kAudioChannelLabel_LeftCenter:
            return spherical(azimuthDeg: -15, elevationDeg: 0)
        case kAudioChannelLabel_RightCenter:
            return spherical(azimuthDeg: 15, elevationDeg: 0)
        case kAudioChannelLabel_LeftWide:
            return spherical(azimuthDeg: -60, elevationDeg: 0)
        case kAudioChannelLabel_RightWide:
            return spherical(azimuthDeg: 60, elevationDeg: 0)
        case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftSurroundDirect:
            return spherical(azimuthDeg: -110, elevationDeg: 0)
        case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightSurroundDirect:
            return spherical(azimuthDeg: 110, elevationDeg: 0)
        case kAudioChannelLabel_RearSurroundLeft:
            return spherical(azimuthDeg: -135, elevationDeg: 0)
        case kAudioChannelLabel_RearSurroundRight:
            return spherical(azimuthDeg: 135, elevationDeg: 0)
        case kAudioChannelLabel_CenterSurround:
            return spherical(azimuthDeg: 180, elevationDeg: 0)
        case kAudioChannelLabel_VerticalHeightLeft:
            return spherical(azimuthDeg: -30, elevationDeg: 45)
        case kAudioChannelLabel_VerticalHeightCenter:
            return spherical(azimuthDeg: 0, elevationDeg: 45)
        case kAudioChannelLabel_VerticalHeightRight:
            return spherical(azimuthDeg: 30, elevationDeg: 45)
        case 45: // LeftTopMiddle
            return spherical(azimuthDeg: -90, elevationDeg: 55)
        case 47: // RightTopMiddle
            return spherical(azimuthDeg: 90, elevationDeg: 55)
        case kAudioChannelLabel_TopCenterSurround:
            return spherical(azimuthDeg: 0, elevationDeg: 90)
        case kAudioChannelLabel_TopBackLeft, 49: // LeftTopRear
            return spherical(azimuthDeg: -135, elevationDeg: 45)
        case kAudioChannelLabel_TopBackCenter, 50: // CenterTopRear
            return spherical(azimuthDeg: 180, elevationDeg: 45)
        case kAudioChannelLabel_TopBackRight, 51: // RightTopRear
            return spherical(azimuthDeg: 135, elevationDeg: 45)
        default:
            return nil
        }
    }
}

extension Collection where Element == StageChannel {
    /// True when the host output format is a 3+ channel surround/spatial speaker layout rather than discrete buses.
    public var hasSurroundGeometry: Bool {
        count >= 3 && contains(where: { $0.isLFE || $0.direction != nil })
    }

    /// Default per-channel `MicrophonePickup` assignments inferred from the CoreAudio layout.
    public var defaultPickups: [MicrophonePickup] {
        map(\.defaultPickup)
    }

    /// Bitmask of channels tagged as `.1` LFE (`LFEScreen` / `LFE2`) by CoreAudio.
    public var lfeBitmask: UInt32 {
        var mask: UInt32 = 0
        for ch in self where ch.isLFE && ch.index >= 0 && ch.index < 32 {
            mask |= (1 << UInt32(ch.index))
        }
        return mask
    }
}

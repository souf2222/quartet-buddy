import Foundation

/// The analog input mode shared by the tree, the control window, and the
/// direct-USB register map. Raw values are the values used by Apogee's
/// `analogRefLevel` property; unknown values must remain unknown.
enum InputMode: Int, CaseIterable, Equatable {
    case mic = 1
    case plus4 = 2
    case minus10 = 3
    case instrument = 4

    /// Only Mic and Instrument have a preamp gain register.
    var hasPreamp: Bool {
        self == .mic || self == .instrument
    }

    /// Direct-USB bRequest for this mode's preamp gain. Line modes have no
    /// preamp register and therefore return nil rather than guessing Mic.
    var gainRegister: UInt8? {
        switch self {
        case .mic: return 0x34
        case .instrument: return 0x3e
        default: return nil
        }
    }

    /// The device's 0x16 TYPE byte for this mode.
    var deviceByte: UInt8 {
        switch self {
        case .plus4: return 0
        case .minus10: return 1
        case .mic: return 2
        case .instrument: return 3
        }
    }

    static func fromDeviceByte(_ byte: UInt8) -> InputMode? {
        switch byte {
        case 0: return .plus4
        case 1: return .minus10
        case 2: return .mic
        case 3: return .instrument
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .mic: return "Mic"
        case .plus4: return "+4 dBu"
        case .minus10: return "−10 dBV"
        case .instrument: return "Instrument"
        }
    }
}

/// Pure level/trim rules shared by the composition root, UI, and tests.
enum GainDomain {
    static let minDB: Double = -64
    static let maxDB: Double = 0
    static let softwareTrimMin: Double = -64
    static let softwareTrimMax: Double = 6
    static let hardwareTrimMin: Double = -10
    static let hardwareTrimMax: Double = 0

    /// A plausible hardware fader level (finite, inside minDB…maxDB plus a
    /// little driver-rounding slack). Anything else — the -255 sentinel a
    /// wedged driver returns, NaN, etc. — must never reach the Quartet.
    static func isValidDB(_ db: Double) -> Bool {
        db.isFinite && db >= minDB - 1 && db <= maxDB + 1
    }

    /// Preamp gain is a positive 0…75 dB value, unlike the attenuating
    /// monitor faders. Invalid tree/event readings must not replace state.
    static func isValidInputGain(_ db: Double) -> Bool {
        db.isFinite && db >= 0 && db <= 75
    }

    /// Decode a direct-USB output gain byte (|dB|) without inventing a value
    /// for sentinels such as 0xFF. Nil means failed/unknown, not 0 dB.
    static func outputGain(fromByte byte: UInt8) -> Double? {
        let db = -Double(byte)
        return isValidDB(db) ? db : nil
    }

    /// Menu/tooltip presentation never turns unknown or corrupt state into
    /// a real zero. A known zero still renders as 0.0 dB.
    static func displayDB(_ db: Double?) -> String {
        guard let db, isValidDB(db) else { return "—" }
        return String(format: "%.1f dB", db)
    }

    /// The driver's key-grid step for a dB value.
    static func gridStep(_ db: Double) -> Int {
        let norm = (db - minDB) / (maxDB - minDB)
        return Int((16.0 * norm * norm).rounded())
    }
}

enum OutputTarget: String, CaseIterable, Codable {
    case mainOut = "Main Out"
    case headphones = "Headphones"

    var gainId: [UInt8] { self == .mainOut ? PathIds.active.hwout0Gain : PathIds.active.hwout1Gain }
    var muteId: [UInt8] { self == .mainOut ? PathIds.active.hwout0Mute : PathIds.active.hwout1Mute }

    /// The vendor-request channel (the wIndex in bRequest 0x33/0x35):
    /// hwout0 = Main Out → ch0, hwout1 = HP → ch1.
    var usbChannel: UInt16 { self == .mainOut ? 0 : 1 }
}

/// The selectable Talkback sources and their current selection. This is a
/// domain value, not an AppDelegate implementation detail.
struct TalkbackSourceDescription {
    var sources: [(device: String, channels: Int)]
    var selectedDevice: String
    var selectedChannel: Int
}

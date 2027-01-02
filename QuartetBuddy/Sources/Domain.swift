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

    /// Decode a direct-USB output gain byte (|dB|). The hardware fader is an
    /// exact integer in 0…64 dB; values outside that range (including the
    /// 0xFF sentinel and 0x41) are unknown, not a plausible reading with
    /// driver-rounding slack. Nil means failed/unknown, not 0 dB.
    static func outputGain(fromByte byte: UInt8) -> Double? {
        let magnitude = Int(-minDB)
        guard byte <= UInt8(magnitude) else { return nil }
        return -Double(byte)
    }

    /// Direct-USB line-output reference level (0xb6): 0 = +4 dBu (raw
    /// mode 2), 1 = −10 dBV (raw mode 3). Every other byte is unknown.
    static func lineOutRefLevel(fromByte byte: UInt8) -> Int? {
        switch byte {
        case 0: return 2
        case 1: return 3
        default: return nil
        }
    }

    /// Direct-USB hardware trim (0x18): attenuation in tenths of a dB.
    /// Decode only inside the hardware trim domain; sentinels and other
    /// bytes must remain unknown rather than becoming plausible levels.
    static func hardwareTrim(fromByte byte: UInt8) -> Double? {
        let db = -Double(byte) / 10.0
        guard db >= hardwareTrimMin, db <= hardwareTrimMax else { return nil }
        return db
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

/// Wire-level boolean rules shared by direct USB, Glue events, state, and UI.
/// Keeping the decoder here prevents the transport and presentation layers
/// from developing different definitions of a known flag.
enum ProtocolDomain {
    /// Direct-USB flag registers contain exactly one 0/1 byte. Every other
    /// byte is corrupt/unknown and must not be coerced to a Boolean.
    static func boolean(fromByte byte: UInt8) -> Bool? {
        switch byte {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    /// A Glue SetProperty boolean payload is exactly one 0/1 byte. Truncated,
    /// multi-byte, and invalid payloads remain unknown.
    static func boolean(from value: Data) -> Bool? {
        guard value.count == 1, let byte = value.first else { return nil }
        return boolean(fromByte: byte)
    }
}

/// Transport-neutral SetProperty value shared by the socket client, state
/// reducer, Learn controller, and hardware-free tests. Keeping this value out
/// of GlueClient preserves the domain boundary without breaking legacy
/// `GlueClient.SetPropertyEvent` call sites (a typealias remains there).
struct GlueSetPropertyEvent {
    var id: [UInt8]
    var tag: UInt8
    var value: Data

    var boolValue: Bool? {
        ProtocolDomain.boolean(from: value)
    }
}

/// Pure ValueTree traversal and property decoding. DeviceState and the other
/// non-transport layers use these rules directly instead of depending on a
/// socket client or compatibility wrappers.
enum TreeDomain {
    static func findNode(in node: [String: Any], type: String) -> [String: Any]? {
        if node["type"] as? String == type { return node }
        for child in node["children"] as? [[String: Any]] ?? [] {
            if let found = findNode(in: child, type: type) { return found }
        }
        return nil
    }

    /// Index the requested node types in one depth-first walk. The first
    /// occurrence of each type is retained, matching `findNode` semantics.
    static func nodes(in node: [String: Any], types: Set<String>) -> [String: [String: Any]] {
        var found: [String: [String: Any]] = [:]
        collectNodes(in: node, types: types, into: &found)
        return found
    }

    private static func collectNodes(in node: [String: Any], types: Set<String>,
                                     into found: inout [String: [String: Any]]) {
        if let type = node["type"] as? String, types.contains(type), found[type] == nil {
            found[type] = node
        }
        for child in node["children"] as? [[String: Any]] ?? [] {
            collectNodes(in: child, types: types, into: &found)
        }
    }

    /// The connected Quartet's serial: the device node's `type` (for example
    /// `quartet1528B15CEE547FA`). Path-ids are hashed per-serial.
    static func quartetSerial(in node: [String: Any]) -> String? {
        if let type = node["type"] as? String, type.hasPrefix("quartet") { return type }
        for child in node["children"] as? [[String: Any]] ?? [] {
            if let serial = quartetSerial(in: child) { return serial }
        }
        return nil
    }

    static func doubleProp(_ node: [String: Any]?, _ name: String) -> Double? {
        let value = (node?["props"] as? [String: Any])?[name]
        return (value as? Double) ?? (value as? NSNumber)?.doubleValue
    }

    static func intProp(_ node: [String: Any]?, _ name: String) -> Int? {
        guard let props = (node?["props"] as? [String: Any]) else { return nil }
        return intIn(props, name)
    }

    static func boolProp(_ node: [String: Any]?, _ name: String) -> Bool? {
        guard let props = (node?["props"] as? [String: Any]) else { return nil }
        return boolIn(props, name)
    }

    /// Validate the original value rather than truncating it through
    /// `intIn`: fractional numbers and fractional numeric strings stay unknown.
    static func boolIn(_ props: [String: Any], _ name: String) -> Bool? {
        guard let value = props[name] else { return nil }
        if let bool = value as? Bool { return bool }
        if let string = value as? String {
            guard let integer = Int(string), integer == 0 || integer == 1 else {
                return nil
            }
            return integer == 1
        }
        guard let number = value as? NSNumber else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == 0 || double == 1 else { return nil }
        return double == 1
    }

    /// Integer properties retain the existing Bool/Int/string/NSNumber
    /// conversions. Boolean properties use `boolIn` above so they never inherit
    /// NSNumber's fractional-to-integer truncation.
    static func intIn(_ props: [String: Any], _ name: String) -> Int? {
        guard let value = props[name] else { return nil }
        if let bool = value as? Bool { return bool ? 1 : 0 }
        if let integer = value as? Int { return integer }
        if let string = value as? String { return Int(string) }
        return (value as? NSNumber)?.intValue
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

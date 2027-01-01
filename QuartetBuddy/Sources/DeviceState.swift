import Foundation

/// One observable device-state store shared by AppDelegate (menu, shortcuts,
/// and the OS mirror) and QuartetControlController. Their computed properties
/// and state helpers forward to this store; they are not competing copies.
final class DeviceState {
    static let shared = DeviceState()

    var onChange: (() -> Void)?

    var gainKnown = false

    var inputs: [InputState] = (0..<4).map { _ in InputState() }
    /// Canonical output state. AppDelegate's menu/shortcut/OS-mirror access
    /// and the control window both read and write these same MonitorStates.
    var monitors: [MonitorState] = [.init(), .init()]

    private init() {}

    /// State mutators on AppDelegate and the controller call this after a
    /// writeback, so every consumer observes the same state changes.
    func notify() {
        onChange?()
    }
}

struct InputState {
    var name: String?
    var refLevel: InputMode?
    var micGain: Double?
    var instGain: Double?
    var phantom: Bool?
    var softLimit: Bool?
    var polarity: Bool?
    /// The input's ganging bit (hwin<i>.group — the touchscreen's linked
    /// faders). Hardware does NOT mirror externally written gains when
    /// ganged, so the app mirrors the ACTIVE gain write itself.
    var group: Bool?

    /// Apply one direct-USB input register read. This is deliberately pure
    /// and hardware-free: the sweep and regression tests use the same rule.
    /// Gain reads are accepted only for the ACTIVE mode's register and only
    /// in the documented 0...75 dB range; unknown/line modes never fall back
    /// to the other mode's gain.
    @discardableResult
    mutating func applyDirectRead(_ register: UInt8, _ value: UInt8) -> Bool {
        switch register {
        case 0x34, 0x3e:
            guard let mode = refLevel,
                  mode.gainRegister == register,
                  (0...75).contains(value) else { return false }
            let gain = Double(value)
            if mode == .mic {
                guard micGain != gain else { return false }
                micGain = gain
                return true
            } else {
                guard instGain != gain else { return false }
                instGain = gain
                return true
            }
        case 0x16:
            guard let mode = InputMode.fromDeviceByte(value), refLevel != mode else {
                return false
            }
            refLevel = mode
            return true
        case 0x15:
            let newValue = value != 0
            guard phantom != newValue else { return false }
            phantom = newValue
            return true
        case 0x11:
            let newValue = value != 0
            guard softLimit != newValue else { return false }
            softLimit = newValue
            return true
        case 0x13:
            let newValue = value != 0
            guard polarity != newValue else { return false }
            polarity = newValue
            return true
        case 0x44:
            let newValue = value != 0
            guard group != newValue else { return false }
            group = newValue
            return true
        default:
            return false
        }
    }
}

/// Monitor outputs: 0 = Main Out (speakers), 1 = Headphones.
struct MonitorState {
    var gain: Double?
    var mute: Bool?
    var dim: Bool?
    var sum: Bool?
}

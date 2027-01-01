import Foundation

/// One observable device-state store shared by AppDelegate (menu, shortcuts,
/// and the OS mirror) and QuartetControlController. Their computed properties
/// and state helpers forward to this store; they are not competing copies.
///
/// Ownership contract: all reads and writes are main-thread confined. A
/// background USB sweep must snapshot any state it needs on main before
/// dispatching, then apply the read-back on main.
final class DeviceState {
    static let shared = DeviceState()

    var onChange: (() -> Void)?

    var gainKnown = false

    var inputs: [InputState] = (0..<4).map { _ in InputState() }
    /// Canonical output state. AppDelegate's menu/shortcut/OS-mirror access
    /// and the control window both read and write these same MonitorStates.
    var monitors: [MonitorState] = [.init(), .init()]

    init() {}

    /// Commit one logical state change and notify once. Unchanged arrays or
    /// flags are deliberately cheap: an idle sweep must not trigger a full
    /// menu/settings/window reconcile.
    func update(inputs newInputs: [InputState]? = nil,
                monitors newMonitors: [MonitorState]? = nil,
                gainKnown newGainKnown: Bool? = nil) {
        var changed = false
        if let newInputs, newInputs != inputs {
            inputs = newInputs
            changed = true
        }
        if let newMonitors, newMonitors != monitors {
            monitors = newMonitors
            changed = true
        }
        if let newGainKnown, newGainKnown != gainKnown {
            gainKnown = newGainKnown
            changed = true
        }
        if changed { notify() }
    }

    /// Explicit notification for a caller that already performed a logical
    /// mutation. New code should prefer `update` so equality is checked.
    func notify() {
        onChange?()
    }
}

extension DeviceState {
    /// Merge only properties actually present and valid in a tree node.
    /// Missing nodes/properties and corrupt values retain last-known state.
    static func mergedInputState(_ current: InputState, tree: [String: Any], index: Int) -> InputState {
        var merged = current
        guard let node = TreeDomain.findNode(in: tree, type: "hwin\(index)") else {
            return merged
        }
        if let name = (node["props"] as? [String: Any])?["name"] as? String {
            merged.name = name
        }
        if let raw = TreeDomain.intProp(node, "analogRefLevel"),
           let mode = InputMode(rawValue: raw) {
            merged.refLevel = mode
        }
        if let value = TreeDomain.boolProp(node, "softLimit") { merged.softLimit = value }
        if let value = TreeDomain.boolProp(node, "polarityInvert") { merged.polarity = value }
        if let value = TreeDomain.boolProp(node, "group") { merged.group = value }
        if let mic = TreeDomain.findNode(in: node, type: "micSettings") {
            if let value = TreeDomain.boolProp(mic, "phantom") { merged.phantom = value }
            if let pre = TreeDomain.findNode(in: mic, type: "PreModelQuartet"),
               let gain = TreeDomain.doubleProp(pre, "gain"),
               GainDomain.isValidInputGain(gain) {
                merged.micGain = gain
            }
        }
        if let inst = TreeDomain.findNode(in: node, type: "instSettings"),
           let pre = TreeDomain.findNode(in: inst, type: "PreModelQuartet"),
           let gain = TreeDomain.doubleProp(pre, "gain"),
           GainDomain.isValidInputGain(gain) {
            merged.instGain = gain
        }
        return merged
    }

    /// Output tree values use the attenuating fader domain. Invalid gains and
    /// non-0/1 flags are ignored rather than replacing known state.
    static func mergedMonitorState(_ current: MonitorState, tree: [String: Any], output: Int) -> MonitorState {
        var merged = current
        guard (0..<2).contains(output),
              let node = TreeDomain.findNode(in: tree, type: "hwout\(output)") else {
            return merged
        }
        if let gain = TreeDomain.doubleProp(node, "gain"), GainDomain.isValidDB(gain) {
            merged.gain = gain
        }
        if let value = TreeDomain.boolProp(node, "mute") { merged.mute = value }
        if let value = TreeDomain.boolProp(node, "dim") { merged.dim = value }
        if let value = TreeDomain.boolProp(node, "sum") { merged.sum = value }
        return merged
    }

    /// Pure tree-application path shared by the state store, window wrapper,
    /// and hardware-free regression tests. The returned gains describe this
    /// tree only; nil means that live gain was missing/invalid, not that
    /// last-known state was erased.
    static func mergedTreeStates(_ tree: [String: Any],
                                 currentInputs: [InputState],
                                 currentMonitors: [MonitorState]) -> (
        inputs: [InputState], monitors: [MonitorState],
        mainGain: Double?, headphonesGain: Double?
    ) {
        var nextInputs = currentInputs
        var nextMonitors = currentMonitors
        for i in 0..<min(4, currentInputs.count) {
            nextInputs[i] = mergedInputState(currentInputs[i], tree: tree, index: i)
        }
        var mainGain: Double?
        var headphonesGain: Double?
        for output in 0..<min(2, currentMonitors.count) {
            nextMonitors[output] = mergedMonitorState(currentMonitors[output], tree: tree, output: output)
            if let node = TreeDomain.findNode(in: tree, type: "hwout\(output)"),
               let gain = TreeDomain.doubleProp(node, "gain"),
               GainDomain.isValidDB(gain) {
                if output == 0 { mainGain = gain } else { headphonesGain = gain }
            }
        }
        return (nextInputs, nextMonitors, mainGain, headphonesGain)
    }

    /// Main-thread-confined canonical tree application. The composition root
    /// can mutate the shared store without going through the UI singleton;
    /// the control window's `updateTree` remains a thin UI wrapper.
    func apply(tree: [String: Any]) -> (mainGain: Double?, headphonesGain: Double?) {
        let merged = Self.mergedTreeStates(tree, currentInputs: inputs, currentMonitors: monitors)
        update(inputs: merged.inputs, monitors: merged.monitors)
        return (merged.mainGain, merged.headphonesGain)
    }
}

struct InputState: Equatable {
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
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  phantom != newValue else { return false }
            phantom = newValue
            return true
        case 0x11:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  softLimit != newValue else { return false }
            softLimit = newValue
            return true
        case 0x13:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  polarity != newValue else { return false }
            polarity = newValue
            return true
        case 0x44:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  group != newValue else { return false }
            group = newValue
            return true
        default:
            return false
        }
    }
}

/// Monitor outputs: 0 = Main Out (speakers), 1 = Headphones.
struct MonitorState: Equatable {
    var gain: Double?
    var mute: Bool?
    var dim: Bool?
    var sum: Bool?

    /// Pure output-side counterpart to InputState.applyDirectRead. Invalid
    /// gain sentinels and non-0/1 flag bytes leave the last-known state intact.
    @discardableResult
    mutating func applyDirectRead(_ register: UInt8, _ value: UInt8) -> Bool {
        switch register {
        case 0x33:
            guard let db = GainDomain.outputGain(fromByte: value), gain != db else {
                return false
            }
            gain = db
            return true
        case 0x35:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  mute != newValue else { return false }
            mute = newValue
            return true
        case 0x40:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  dim != newValue else { return false }
            dim = newValue
            return true
        case 0x46:
            guard let newValue = ProtocolDomain.boolean(fromByte: value),
                  sum != newValue else { return false }
            sum = newValue
            return true
        default:
            return false
        }
    }
}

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

    /// The canonical result of one SetProperty event. State arrays are the
    /// proposed commit; side-effect fields let the composition root update
    /// the macOS slider and talkback without decoding the event again.
    struct SetPropertyReduction {
        var inputs: [InputState]
        var monitors: [MonitorState]
        var changed: Bool
        var gainOutput: OutputTarget?
        var gain: Double?
        var talkbackOn: Bool?
    }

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
    /// Merge one already-indexed input node. Missing nodes/properties and
    /// corrupt values retain last-known state.
    private static func mergeInputNode(_ current: InputState,
                                       node: [String: Any]?) -> InputState {
        var merged = current
        guard let node else { return merged }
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

    static func mergedInputState(_ current: InputState, tree: [String: Any], index: Int) -> InputState {
        mergeInputNode(current, node: TreeDomain.findNode(in: tree, type: "hwin\(index)"))
    }

    /// Merge one already-indexed output node and return its live gain from
    /// the same decode, avoiding a second property lookup/traversal.
    private static func mergeMonitorNode(_ current: MonitorState,
                                         node: [String: Any]?) -> (
        state: MonitorState, liveGain: Double?
    ) {
        var merged = current
        var liveGain: Double?
        guard let node else { return (merged, liveGain) }
        if let gain = TreeDomain.doubleProp(node, "gain"), GainDomain.isValidDB(gain) {
            merged.gain = gain
            liveGain = gain
        }
        if let value = TreeDomain.boolProp(node, "mute") { merged.mute = value }
        if let value = TreeDomain.boolProp(node, "dim") { merged.dim = value }
        if let value = TreeDomain.boolProp(node, "sum") { merged.sum = value }
        return (merged, liveGain)
    }

    static func mergedMonitorState(_ current: MonitorState, tree: [String: Any], output: Int) -> MonitorState {
        guard (0..<2).contains(output) else { return current }
        return mergeMonitorNode(current,
                                node: TreeDomain.findNode(in: tree, type: "hwout\(output)")).state
    }

    /// Pure tree-application path shared by the state store, window wrapper,
    /// and hardware-free regression tests. One walk indexes every needed
    /// input/output node; the same nodes and gain decode feed both merging
    /// and the returned live-gain status.
    static func mergedTreeStates(_ tree: [String: Any],
                                 currentInputs: [InputState],
                                 currentMonitors: [MonitorState]) -> (
        inputs: [InputState], monitors: [MonitorState],
        mainGain: Double?, headphonesGain: Double?
    ) {
        var types = Set<String>()
        for i in 0..<min(4, currentInputs.count) { types.insert("hwin\(i)") }
        for output in 0..<min(2, currentMonitors.count) { types.insert("hwout\(output)") }
        let nodes = TreeDomain.nodes(in: tree, types: types)

        var nextInputs = currentInputs
        for i in 0..<min(4, currentInputs.count) {
            nextInputs[i] = mergeInputNode(currentInputs[i], node: nodes["hwin\(i)"])
        }
        var nextMonitors = currentMonitors
        var mainGain: Double?
        var headphonesGain: Double?
        for output in 0..<min(2, currentMonitors.count) {
            let merged = mergeMonitorNode(currentMonitors[output], node: nodes["hwout\(output)"])
            nextMonitors[output] = merged.state
            if let gain = merged.liveGain {
                if output == 0 { mainGain = gain } else { headphonesGain = gain }
            }
        }
        return (nextInputs, nextMonitors, mainGain, headphonesGain)
    }

    /// Decode and reduce one SetProperty event without touching the store.
    /// Input updates can be suppressed during Learn mode; output updates and
    /// the app-scoped talkback value still follow the existing stream path.
    static func reduceSetProperty(_ event: GlueClient.SetPropertyEvent,
                                  currentInputs: [InputState],
                                  currentMonitors: [MonitorState],
                                  table: PathIds.DeviceTable,
                                  groupIDs: [[UInt8]],
                                  updateInputs: Bool = true) -> SetPropertyReduction {
        var nextInputs = currentInputs
        var nextMonitors = currentMonitors
        var gainOutput: OutputTarget?
        var gain: Double?
        var talkbackOn: Bool?
        let boolValue = event.boolValue

        if updateInputs {
            // Ganging echoes use the same serial-derived ids as the window's
            // link controls, but the state commit happens only here.
            if event.tag == 3, let index = groupIDs.firstIndex(of: event.id),
               index < nextInputs.count, let value = boolValue {
                nextInputs[index].group = value
            }
            for i in 0..<min(4, nextInputs.count) {
                if event.tag == 1, let id = table.hwinRefLevel[i], id == event.id,
                   let raw = GlueProtocol.int32(from: event.value),
                   let mode = InputMode(rawValue: Int(raw)) {
                    nextInputs[i].refLevel = mode
                }
                if event.tag == 4, let id = table.hwinMicGain[i], id == event.id,
                   let value = GlueProtocol.double(from: event.value),
                   GainDomain.isValidInputGain(value) {
                    nextInputs[i].micGain = value
                }
                if event.tag == 4, let id = table.hwinInstGain[i], id == event.id,
                   let value = GlueProtocol.double(from: event.value),
                   GainDomain.isValidInputGain(value) {
                    nextInputs[i].instGain = value
                }
                if event.tag == 3, let id = table.hwinPhantom[i], id == event.id,
                   let value = boolValue {
                    nextInputs[i].phantom = value
                }
                if event.tag == 3, let id = table.hwinSoftLimit[i], id == event.id,
                   let value = boolValue {
                    nextInputs[i].softLimit = value
                }
                if event.tag == 3, let id = table.hwinPolarity[i], id == event.id,
                   let value = boolValue {
                    nextInputs[i].polarity = value
                }
            }
        }

        for output in 0..<min(2, nextMonitors.count) {
            let gainID = output == 0 ? table.hwout0Gain : table.hwout1Gain
            if event.tag == 4, gainID == event.id,
               let value = GlueProtocol.double(from: event.value),
               GainDomain.isValidDB(value) {
                nextMonitors[output].gain = value
                gainOutput = output == 0 ? .mainOut : .headphones
                gain = value
            }
            let muteID = output == 0 ? table.hwout0Mute : table.hwout1Mute
            if event.tag == 3, muteID == event.id, let value = boolValue {
                nextMonitors[output].mute = value
            }
            let dimID: [UInt8]? = output == 0 ? table.hwout0Dim : table.hwout1Dim
            if event.tag == 3, let id = dimID, id == event.id, let value = boolValue {
                nextMonitors[output].dim = value
            }
            let sumID: [UInt8]? = output == 0 ? table.hwout0Sum : table.hwout1Sum
            if event.tag == 3, let id = sumID, id == event.id, let value = boolValue {
                nextMonitors[output].sum = value
            }
        }

        if event.tag == 3, event.id == PathIds.talkbackOn, let value = boolValue {
            talkbackOn = value
        }
        return SetPropertyReduction(
            inputs: nextInputs, monitors: nextMonitors,
            changed: nextInputs != currentInputs || nextMonitors != currentMonitors,
            gainOutput: gainOutput, gain: gain, talkbackOn: talkbackOn)
    }

    /// Main-thread-confined canonical event application. One logical event
    /// produces at most one store notification, regardless of how many fields
    /// the event addresses.
    @discardableResult
    func applySetProperty(_ event: GlueClient.SetPropertyEvent,
                          updateInputs: Bool = true) -> SetPropertyReduction {
        let groupIDs = (0..<4).map { PathIds.dev("hwin/hwin\($0)/group") ?? [] }
        let reduction = Self.reduceSetProperty(
            event, currentInputs: inputs, currentMonitors: monitors,
            table: PathIds.active, groupIDs: groupIDs, updateInputs: updateInputs)
        if reduction.changed {
            update(inputs: reduction.inputs, monitors: reduction.monitors)
        }
        return reduction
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

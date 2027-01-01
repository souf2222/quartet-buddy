import Foundation

// Path-ids captured from live traffic (see docs/protocol-notes.md).
// They are a deterministic hash of the property path INCLUDING the device
// serial — Apogee's own apps use the same values — so each physical
// Quartet has its OWN id table (verified live: two units side by side
// needed different ids for every device-scoped property). App-scoped
// properties (talkback, under Apps/Apogee Talkback helper) are identical
// on every unit.
//
// The app picks the table by the serial found in the glue tree (see
// AppDelegate.setupGlue). Path-ids are computed from the hash formula,
// so every Quartet works out of the box — no setup wizard needed.
enum PathIds {
    struct DeviceTable {
        var hwout0Gain: [UInt8]   // Main Out fader (double)
        var hwout1Gain: [UInt8]   // Headphones fader (double)
        var hwout0Mute: [UInt8]   // Main Out mute (bool)
        var hwout1Mute: [UInt8]   // Headphones mute (bool)
        var hwout0Dim: [UInt8]    // Main Out dim (bool)

        // Console-window additions (Quartet Console). All optional/defaulted:
        // tables captured before these existed decode with empty values, and
        // every control still works if its id was never captured — the
        // console window shows a Learn button for it instead.

        // Per analog input (key = input index 0…3):
        var hwinRefLevel: [Int: [UInt8]] = [:]   // analogRefLevel (int32)
        var hwinMicGain: [Int: [UInt8]] = [:]    // micSettings.PreModelQuartet.gain (double)
        var hwinInstGain: [Int: [UInt8]] = [:]   // instSettings.PreModelQuartet.gain (double)
        var hwinPhantom: [Int: [UInt8]] = [:]    // micSettings.phantom +48V (bool)
        var hwinSoftLimit: [Int: [UInt8]] = [:]  // softLimit (bool)
        var hwinPolarity: [Int: [UInt8]] = [:]   // polarityInvert (bool)

        // Output extras:
        var hwout0Sum: [UInt8]? = nil            // Main Out sum/mono (bool)
        var hwout1Sum: [UInt8]? = nil            // Headphones sum/mono (bool)
        var hwout1Dim: [UInt8]? = nil            // Headphones dim (bool)

        /// Debug-friendly form: `1f1d4c1d`-style hex.
        func hex(_ id: [UInt8]) -> String { id.map { String(format: "%02x", $0) }.joined() }
        var summary: String {
            "gain0=\(hex(hwout0Gain)) gain1=\(hex(hwout1Gain)) mute0=\(hex(hwout0Mute)) " +
            "mute1=\(hex(hwout1Mute)) dim0=\(hex(hwout0Dim))"
        }

        /// Every id already assigned in this table — used by the console
        /// Learn mode and the wizard to never re-capture a known control.
        var knownIds: [[UInt8]] {
            var ids: [[UInt8]] = [hwout0Gain, hwout1Gain, hwout0Mute, hwout1Mute, hwout0Dim,
                                  hwout0Sum, hwout1Sum, hwout1Dim].compactMap { $0 }
            ids += Array(hwinRefLevel.values) + Array(hwinMicGain.values) + Array(hwinInstGain.values)
            ids += Array(hwinPhantom.values) + Array(hwinSoftLimit.values) + Array(hwinPolarity.values)
            return ids
        }
    }

    /// App-scoped — identical on every device (hashes to the same value by
    /// the formula below; kept as a compile-time constant for the log/tests).
    static let talkbackOn: [UInt8] = [0x8f, 0x0a, 0x6a, 0x00]

    /// The original captured unit's output ids — only used before the first
    /// tree arrives (serial unknown). Once the tree lands, every id is
    /// computed (see `computedTable`).
    static let defaultTable = DeviceTable(
        hwout0Gain: [0xc5, 0xa2, 0xbd, 0xb5],
        hwout1Gain: [0x64, 0x7b, 0x72, 0xb7],
        hwout0Mute: [0x5f, 0xa9, 0xc0, 0xb5],
        hwout1Mute: [0xfe, 0x81, 0x75, 0xb7],
        hwout0Dim:  [0x82, 0x2c, 0x69, 0x37])

    // MARK: - The descriptor hash
    //
    // The path-id of a property is a Java string hash (h = h·31 + UTF-8
    // byte, 32-bit wrapping) of its slash path from the tree root, sent as
    // the 32-bit result little-endian:
    //
    //   device-scoped:  /dev/<serial>/<node>/<node>/…/<property>
    //   app-scoped:     /Apps/Apogee Talkback helper/Talkback/<property>
    //
    // Verified against 22 live-captured pairs across two physical units
    // (outputs, both gain modes, phantom, soft limit, polarity, ref level),
    // plus a live write test against a never-captured id (hwin2.softLimit).
    // Consequence: every id for ANY Quartet is computable from the serial —
    // no capture wizard, no Learn mode, nothing.
    static func hash(_ path: String) -> [UInt8] {
        var h: Int32 = 0
        for b in path.utf8 { h = h &* 31 &+ Int32(b) }
        let v = UInt32(bitPattern: h)
        return [UInt8(v & 0xff), UInt8((v >> 8) & 0xff),
                UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    }

    /// Path-id of ANY property under the connected Quartet's device node,
    /// computed on the fly — the sample-rate precedent (protocol-notes.md,
    /// "Device sample rate — WRITABLE via Glue"): every path-id is the
    /// java31 hash of the slash path, so nothing beyond the serial is
    /// needed. nil when no device is tree-connected (nothing to hash
    /// against — callers must handle the nil and log).
    static func dev(_ rel: String) -> [UInt8]? {
        guard let serial = activeSerial else { return nil }
        return hash("/dev/\(serial)/" + rel)
    }

    /// Path-id of an app-scoped property — `/Apps/<rel>` (Talkback lives
    /// under `/Apps/Apogee Talkback helper/Talkback/…`; identical on
    /// every unit because it carries no serial).
    static func app(_ rel: String) -> [UInt8] {
        hash("/Apps/" + rel)
    }

    /// The complete id table for a serial — every control the console and
    /// menubar features touch, computed, nothing captured.
    static func computedTable(serial: String) -> DeviceTable {
        func id(_ rel: String) -> [UInt8] { Self.hash("/dev/\(serial)/" + rel) }
        var t = DeviceTable(
            hwout0Gain: id("hwout/hwout0/gain"),
            hwout1Gain: id("hwout/hwout1/gain"),
            hwout0Mute: id("hwout/hwout0/mute"),
            hwout1Mute: id("hwout/hwout1/mute"),
            hwout0Dim:  id("hwout/hwout0/dim"))
        t.hwout0Sum = id("hwout/hwout0/sum")
        t.hwout1Sum = id("hwout/hwout1/sum")
        t.hwout1Dim = id("hwout/hwout1/dim")
        for i in 0..<4 {
            let h = "hwin\(i)"
            t.hwinRefLevel[i] = id("hwin/\(h)/analogRefLevel")
            t.hwinMicGain[i]  = id("hwin/\(h)/micSettings/PreModelQuartet/gain")
            t.hwinInstGain[i] = id("hwin/\(h)/instSettings/PreModelQuartet/gain")
            t.hwinPhantom[i]  = id("hwin/\(h)/micSettings/phantom")
            t.hwinSoftLimit[i] = id("hwin/\(h)/softLimit")
            t.hwinPolarity[i] = id("hwin/\(h)/polarityInvert")
        }
        return t
    }

    /// The table for the connected Quartet.
    private(set) static var active = defaultTable

    /// The connected device's serial (from the tree), for the log.
    private(set) static var activeSerial: String?

    /// Pick the id table for the connected Quartet's serial — computed from
    /// the hash formula; works for ANY Quartet, known or brand new.
    static func select(serial: String?) {
        guard serial != activeSerial else { return }
        activeSerial = serial
        if let serial {
            active = computedTable(serial: serial)
            QBLog.log("path-ids: computed table for \(serial): \(active.summary)")
        } else {
            active = defaultTable
        }
    }

    /// Legacy capture endpoint. The hash formula computes every id now, so
    /// captured tables are never stored or consulted — this is a no-op
    /// re-select kept for the one internal `learn` caller.
    static func adopt(table: DeviceTable, for serial: String) {
        select(serial: serial)  // computed tables ignore the passed table anyway
    }

    /// Assign a newly captured id to a console-window control and persist it
    /// (Quartet Console Learn mode). Key format: "hwinMicGain.2" for input
    /// controls (input index suffix) or "hwout0Sum" / "hwout0Gain" for output
    /// properties. Unknown keys are ignored.
    static func learn(id: [UInt8], key: String) {
        var t = active
        let parts = key.split(separator: ".").map(String.init)
        let idx = parts.count > 1 ? Int(parts[1]) ?? -1 : -1
        switch parts[0] {
        case "hwinRefLevel" where idx >= 0: t.hwinRefLevel[idx] = id
        case "hwinMicGain" where idx >= 0: t.hwinMicGain[idx] = id
        case "hwinInstGain" where idx >= 0: t.hwinInstGain[idx] = id
        case "hwinPhantom" where idx >= 0: t.hwinPhantom[idx] = id
        case "hwinSoftLimit" where idx >= 0: t.hwinSoftLimit[idx] = id
        case "hwinPolarity" where idx >= 0: t.hwinPolarity[idx] = id
        case "hwout0Sum": t.hwout0Sum = id
        case "hwout1Sum": t.hwout1Sum = id
        case "hwout1Dim": t.hwout1Dim = id
        case "hwout0Gain": t.hwout0Gain = id
        case "hwout1Gain": t.hwout1Gain = id
        case "hwout0Mute": t.hwout0Mute = id
        case "hwout1Mute": t.hwout1Mute = id
        case "hwout0Dim": t.hwout0Dim = id
        default: return
        }
        if let serial = activeSerial {
            adopt(table: t, for: serial)
        } else {
            active = t
        }
        QBLog.log("path-ids: learned \(key) = \(t.hex(id))")
    }
}


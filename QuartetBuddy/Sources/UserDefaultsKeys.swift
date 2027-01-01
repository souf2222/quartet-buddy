import Foundation

/// UserDefaults key constants — one place for every persisted-key string,
/// so a typo can't silently fork the settings storage.
///
/// Note: InsertServer keeps its own private key helpers (the
/// `insertPair.<i>.*` family) inside the type that owns them.
enum UserDefaultsKeys {
    // AutoGain settings
    static let autoGainTargetDBFS = "autoGainTargetDBFS"
    static let autoGainListenSeconds = "autoGainListenSeconds"

    // AdatGain (Optical Gain Assistant) settings
    static let adatAssistTargetDBFS = "adatAssistTargetDBFS"
    static let adatAssistDurationSeconds = "adatAssistDurationSeconds"
    static let adatAssistToleranceDB = "adatAssistToleranceDB"

    // ADAT per-channel names (Settings ▸ Channel Names)
    static func adatName(_ index: Int) -> String { "adatName.\(index)" }

    // Hardware output trims
    static func hwoutTrim(_ pair: Int) -> String { "hwout.trim.\(pair)" }

    // Plug-in migration (v1 single-plugin → pair 0)
    static let insertPluginDesc = "insertPluginDesc"

    // Plug-in slot picker (Quartet Control window)
    static func insertPairPlugin(_ pair: Int) -> String { "insertPair.\(pair).plugin" }

    // Shortcuts
    static let volumeStep = "volumeStep"
    static let fineStep = "fineStep"
    static let shortcutDefaultsVersion = "shortcutDefaultsVersion"
    static let shortcutBindings = "shortcutBindings"
    static let globalShortcutsEnabled = "globalShortcutsEnabled"

    // Plug-in insert / talkback / login / knob interaction
    static let insertEnabled = "insertEnabled"
    static let talkbackMomentary = "momentary"
    static let midiTrigger = "midiTrigger"
    static let launchAtLogin = "launchAtLogin"
    static let invertKnobScroll = "invertKnobScroll"
    static let inputsBankPinned = "inputsBankPinned"
    static let talkbackSourceInput = "talkback.sourceInput"

    // Hardware output routing
    static func hwoutRoute(_ slot: Int) -> String { "hwout.route.\(slot)" }

    // Hardware mixer mute/solo flags
    static func mixerChannel(_ key: String, _ plane: String, _ row: Int) -> String { "mixer.\(key).\(plane).\(row)" }
}

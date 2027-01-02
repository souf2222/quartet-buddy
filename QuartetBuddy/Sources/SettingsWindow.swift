import AppKit
import ServiceManagement

/// A checkbox that can display an unknown reading without AppKit's
/// off → mixed → on click cycle. Programmatic `.mixed` remains supported;
/// user intent always toggles between `.off` and `.on` and sends the action.
final class TouchscreenCheckbox: NSButton {
    private func toggleAndSendAction() {
        guard isEnabled else { return }
        state = state == .on ? .off : .on
        _ = sendAction(action, to: target)
    }

    override func performClick(_ sender: Any?) {
        toggleAndSendAction()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        // Track a press-and-release inside just like the custom function
        // buttons. Bypassing the cell is intentional: its tri-state nextState
        // would otherwise turn the first click on an unknown checkbox mixed.
        while true {
            guard let ev = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { return }
            if ev.type == .leftMouseUp {
                let point = convert(ev.locationInWindow, from: nil)
                if bounds.contains(point) { toggleAndSendAction() }
                return
            }
        }
    }
}

/// "Quartet Buddy Settings" — a sidebar shell with one pane per area,
/// organized by ownership (app vs. hardware vs. audio feature):
///
///     ⚙ General · ⌘ Shortcuts · ▣ Quartet · ≈ Processing · ◉ Talkback · ⓘ About
///
/// General holds the application's own preferences (launch at login, knob
/// interaction). Quartet holds everything that is written to the hardware
/// (touchscreen flags, front-panel pads, channel names, output routing /
/// trim / reference levels) with Controls / Channel Names / Outputs
/// sub-sections.
/// Processing combines the audio-engine config with Auto Gain and plug-in
/// configuration. Hotkey registration is owned by ShortcutManager /
/// HotKeyManager (wired in as `shortcuts`); MIDI learning is wired via
/// the `onMidiLearn` / `onMidiClear` / `isMidiLearning` / `onMidiCancel`
/// closures AppDelegate sets up.
final class SettingsWindowController: NSObject, NSWindowDelegate, NSTextFieldDelegate {

    /// Wired by AppDelegate.
    var onMidiLearn: (() -> Void)?
    var onMidiClear: (() -> Void)?
    /// The MIDI-learn state lives with the MIDI watcher (AppDelegate);
    /// `onMidiCancel` abandons a learn in progress.
    var isMidiLearning: (() -> Bool)?
    var onMidiCancel: (() -> Void)?
    /// The shortcut engine (bindings, conflicts, defaults).
    var shortcuts: ShortcutManager?

    /// Device-node plumbing (wired by AppDelegate):
    /// - `readDeviceProps` → the connected Quartet's dev-node props dict
    ///   (nil = no tree/Quartet away).
    /// - `writeDeviceFlag` → a 0/1 hardware preference write (identified
    ///   by its property name).
    var readDeviceProps: (() -> [String: Any]?)?
    var writeDeviceFlag: ((String, Bool) -> Void)?
    /// 11.7 offline: the flag's live byte straight from the device
    /// (peakHold=0x1f, overHold=0x20, lockHomeScreen=0x4a, keyboard=0x51).
    var readFlagDirect: ((String) -> UInt8?)?
    /// 11.7 offline: the flag write straight to the device. Returns false
    /// when the register is unknown — the checkbox then reverts.
    var writeFlagDirect: ((String, Bool) -> Bool)?

    /// Talkback source picker: `readTalkback` → the helper app's subtree
    /// description (sources + selection), `writeTalkbackSource` → the
    /// source-device + channel writes.
    var readTalkback: (() -> TalkbackSourceDescription?)?
    var writeTalkbackSource: ((String, Int) -> Void)?

    /// Hardware mixers (Settings ▸ Quartet ▸ Hardware Mixers): the two
    /// hardware mixers. VERIFIED 11/8: the input gains = the 0x10 blocks,
    /// one per stereo side (Mixer 1 = blocks 0 L + 1 R, Mixer 2 = 2 L +
    /// 3 R; 12×(gain, marker) + tail; gain = dB+48), PAN = the L/R gain
    /// difference; the Playback bus = the 0x4C cells (wValue = the mixer,
    /// ch12/13 stereo). `readMixer(plane)` → one row per channel with the
    /// L/R gain bytes; `writeMixerGains(plane, ch, lByte, rByte)` writes
    /// both sides (the block markers preserved).
    var readMixer: ((Int) -> [(ch: Int, lFader: Int, rFader: Int, present: Bool)]?)?
    var writeMixerGains: ((Int, Int, UInt8, UInt8) -> Void)?

    /// Front-panel pad assignments: `readPadAssignments` → the tree's
    /// four `actionButton` values (Touchpad_A/B/C, Encoder_Push, nil when
    /// absent), `writePadAssignment(slot, actionValue)` → one int32
    /// setProperty (live-verified remap path).
    var readPadAssignments: (() -> [Int?])?
    var writePadAssignment: ((Int, Int) -> Void)?

    private var window: NSWindow?
    private var sidebarButtons: [Pane: NSButton] = [:]
    private var paneViews: [Pane: NSView] = [:]
    private var currentPane: Pane = .general

    // MARK: Names (Quartet ▸ Channel Names)

    /// Renames live here instead of the control window's inline
    /// double-click (which never stuck reliably). Three groups:
    /// the Quartet's hardware input names, its hardware output names
    /// (both written THROUGH ApogeeGlue — the touchscreen follows), and
    /// the app-side stereo-pair display names.
    ///
    /// `readNames` → current values in ROW ORDER (nil = not connected),
    /// `writeName` is routed by the row's kind + index.
    struct NameRow {
        enum Kind { case hwInput, hwOutput, pair, adat }
        let kind: Kind
        /// hardware/pair index for the write routing
        let index: Int
    }
    var readNames: (() -> [String]?)?
    var writeName: ((Int, String) -> Void)?

    /// The FIXED row list (order = the read/write callback order).
    private let nameRows: [NameRow] = (0..<4).map { NameRow(kind: .hwInput, index: $0) }
        + (0..<8).map { NameRow(kind: .hwOutput, index: $0) }
        + (0..<4).map { NameRow(kind: .pair, index: $0) }
        + (0..<8).map { NameRow(kind: .adat, index: $0) }
    /// Static row labels — fixed physical channel identifiers, so a
    /// renamed input doesn't shift the row the user is looking for. The
    /// editable field beside each shows the current (hardware) name.
    private static let hwInLabels = ["Input 1 (Mic/line)", "Input 2 (Mic/line)",
                                     "Input 3 (Mic/line)", "Input 4 (Mic/line)"]
    private static let hwOutLabels = ["Main output", "Headphones", "Analog output 1", "Analog output 2",
                                      "Analog output 3", "Analog output 4", "Analog output 5",
                                      "Analog output 6"]
    private static let pairLabels = ["Pair 1", "Pair 2", "Pair 3", "Pair 4"]
    private static let adatLabels = (0..<8).map { "Optical \($0 + 1)" }

    private var nameFields: [NSTextField] = []
    private var nameSuppress = false
    /// Value captured when a name field gains its editor — Escape
    /// restores it and skips the write.
    private var nameEditOriginals: [ObjectIdentifier: String] = [:]

    enum Pane: Int, CaseIterable {
        case general, shortcuts, quartet, processing, talkback, about

        var icon: String {
            switch self {
            case .general: return "⚙"
            case .shortcuts: return "⌘"
            case .quartet: return "▣"
            case .processing: return "≈"
            case .talkback: return "◉"
            case .about: return "ⓘ"
            }
        }
        var title: String {
            switch self {
            case .general: return "General"
            case .shortcuts: return "Shortcuts"
            case .quartet: return "Quartet"
            case .processing: return "Processing"
            case .talkback: return "Talkback"
            case .about: return "About"
            }
        }
    }

    func show() {
        if window == nil { build() }
        selectPane(currentPane)
        // visible BEFORE the refresh — refreshQuartet skips its hardware
        // sections while the window is hidden, and the first open must not
        // show build defaults until the reconnect loop's next tick
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refresh()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // open at the TOP of every scrolling pane (docs are unflipped —
        // their origin is the bottom edge, so top == bounds.maxY).
        window?.contentView?.layoutSubtreeIfNeeded()
        for (_, doc) in docViews {
            doc.scroll(NSPoint(x: 0, y: doc.bounds.maxY))
        }
    }

    /// Open straight to the Shortcuts pane.
    func showShortcuts() {
        show()
        selectPane(.shortcuts)
    }

    /// Which visible surfaces a refresh may touch. The hardware mixer window
    /// is independent of Settings: closing Settings must not starve its live
    /// read-backs, while hidden Settings pages must not be rebuilt.
    static func refreshTargets(settingsVisible: Bool, mixerVisible: Bool) -> (settings: Bool, mixers: Bool) {
        (settingsVisible, settingsVisible || mixerVisible)
    }

    func refresh() {
        let targets = Self.refreshTargets(settingsVisible: window?.isVisible == true,
                                          mixerVisible: mixerWindow?.isVisible == true)
        guard targets.settings || targets.mixers else { return }
        if targets.settings {
            rebuildTalkback()
            refreshTalkbackSource()
            rebuildProcessing()
            rebuildShortcuts()
            refreshQuartet()
        }
        if targets.mixers {
            refreshMixers()
        }
    }

    // MARK: - build (the shared page shell)

    private func build() {
        let content = NSView(frame: NSRect(origin: .zero,
                                           size: SettingsLayout.pageSize))
        let sidebar = makeSidebar()
        content.addSubview(sidebar)

        for pane in Pane.allCases {
            let view = makePane(pane)
            paneViews[pane] = view
            content.addSubview(view)
            view.isHidden = true
        }

        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: content.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: SettingsLayout.sidebarWidth),
        ])
        for view in paneViews.values {
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                view.topAnchor.constraint(equalTo: content.topAnchor),
                view.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }

        let w = QuartetWindow(contentRect: content.bounds,
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Quartet Buddy Settings"
        w.isReleasedWhenClosed = false
        w.contentView = content
        w.delegate = self
        w.center()
        w.minSize = SettingsLayout.minPageSize
        w.maxSize = NSSize(width: 1600, height: 1200)
        // THEME surface — the same neutral charcoal as Quartet Control's
        // flat backdrop, no system material.
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = GGTheme.background
        window = w
    }

    /// Sidebar: the THEME's darker sidebar surface — a flat charcoal one
    /// step darker than the content pane (like a console's edge bay),
    /// light text, and a lighter-graphite selected-row pill.
    ///
    /// NB never assign a dynamic color's `.cgColor` to a layer here: it
    /// resolves against whatever appearance is CURRENT at that moment
    /// (before the window's darkAqua is guaranteed), yielding the LIGHT
    /// variant — a white sidebar with white text.
    private func makeSidebar() -> NSView {
        let sidebar = NSView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.wantsLayer = true
        sidebar.layer?.backgroundColor = GGTheme.sidebarFill.cgColor
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 8, bottom: 14, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: sidebar.topAnchor),
            stack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
        ])
        for pane in Pane.allCases {
            // Full-width row: the row carries the selected highlight, the
            // button stays transparent — a recessed bezel would fight it.
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.wantsLayer = true
            row.layer?.cornerRadius = 6
            let b = NSButton(title: "\(pane.icon)  \(pane.title)", target: self,
                             action: #selector(sidebarClicked(_:)))
            b.isBordered = false
            b.alignment = .left
            b.tag = pane.rawValue
            b.font = .systemFont(ofSize: 13, weight: .medium)
            b.contentTintColor = GGTheme.primary
            b.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(b)
            NSLayoutConstraint.activate([
                b.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
                b.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                row.heightAnchor.constraint(equalToConstant: 30),
            ])
            stack.addArrangedSubview(row)
            // equal widths — every pill spans the sidebar's content width
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            paneRows[pane] = row
            sidebarButtons[pane] = b
        }
        return sidebar
    }

    /// Sidebar rows (the highlight carriers).
    private var paneRows: [Pane: NSView] = [:]

    /// A pane = title + body. The Shortcuts / Quartet / Processing panes
    /// may exceed the window — they scroll. Everything else hugs its
    /// content (a scroll view around a plain NSView stretches it, which
    /// pushed the controls down and showed a phantom scrollbar).
    private func makePane(_ pane: Pane) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: pane.title)
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.textColor = GGTheme.primary
        title.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(title)
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: v.topAnchor, constant: SettingsLayout.titleTopInset),
            title.leadingAnchor.constraint(equalTo: v.leadingAnchor,
                                           constant: SettingsLayout.contentPadding),
        ])
        let body = formStack()
        bodyViews[pane] = body

        if pane == .shortcuts || pane == .quartet || pane == .processing {
            // These panes can outgrow the window — they scroll. The
            // document view is FULLY chained to the body (top, leading,
            // trailing AND bottom) and width-locked to the clip view, so
            // its height derives from the table — without the bottom link
            // Auto Layout cannot size a plain NSView document and the
            // scroll view renders it zero-height (empty pane) with its
            // own background as a stray darker rectangle.
            let doc = NSView()
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(body)
            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            scroll.backgroundColor = .clear
            scroll.documentView = doc
            v.addSubview(scroll)
            docViews[pane] = doc
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: title.bottomAnchor,
                                            constant: SettingsLayout.titleBodyGap),
                scroll.leadingAnchor.constraint(equalTo: v.leadingAnchor,
                                                constant: SettingsLayout.contentPadding),
                scroll.trailingAnchor.constraint(equalTo: v.trailingAnchor,
                                                 constant: -SettingsLayout.contentPadding),
                scroll.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -16),
                body.topAnchor.constraint(equalTo: doc.topAnchor),
                body.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                body.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                // <= (NOT ==): the doc may stretch taller than the table
                // (doc.height >= clip.height); an equality pin would drag
                // the body to the doc's BOTTOM edge, opening the pane
                // scrolled to the end. The stack hugs the TOP — same
                // pattern as the control window's scroll area.
                body.bottomAnchor.constraint(lessThanOrEqualTo: doc.bottomAnchor),
                doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                // content fills at least the visible area, never a stub.
                doc.heightAnchor.constraint(
                    greaterThanOrEqualTo: scroll.contentView.heightAnchor),
            ])
        } else {
            // Top-pinned, hugs its content — no expanding gap, no scrollbar.
            v.addSubview(body)
            NSLayoutConstraint.activate([
                body.topAnchor.constraint(equalTo: title.bottomAnchor,
                                          constant: SettingsLayout.titleBodyGap),
                body.leadingAnchor.constraint(equalTo: v.leadingAnchor,
                                              constant: SettingsLayout.contentPadding),
                body.trailingAnchor.constraint(equalTo: v.trailingAnchor,
                                               constant: -SettingsLayout.contentPadding),
            ])
        }
        switch pane {
        case .general: buildGeneral(into: body)
        case .shortcuts: buildShortcuts(into: body)
        case .quartet: buildQuartet(into: body)
        case .processing: buildProcessing(into: body)
        case .talkback: buildTalkback(into: body)
        case .about: buildAbout(into: body)
        }
        body.addArrangedSubview(gap(SettingsLayout.bottomPadding))
        return v
    }

    private var bodyViews: [Pane: NSStackView] = [:]
    /// Document views of the scrolling panes (top-scroll on show).
    private var docViews: [Pane: NSView] = [:]

    /// The standard vertical form stack every pane (and every Quartet
    /// sub-section) builds into — one row/section spacing everywhere.
    private func formStack() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = SettingsLayout.rowSpacing
        s.translatesAutoresizingMaskIntoConstraints = false
        return s
    }

    @objc private func sidebarClicked(_ sender: NSButton) {
        guard let pane = Pane(rawValue: sender.tag) else { return }
        selectPane(pane)
    }

    private func selectPane(_ pane: Pane) {
        currentPane = pane
        for (p, view) in paneViews { view.isHidden = p != pane }
        for (p, row) in paneRows {
            row.layer?.backgroundColor = (p == pane)
                ? GGTheme.control.cgColor   // selected: lighter graphite pill
                : NSColor.clear.cgColor
        }
        for (p, button) in sidebarButtons {
            button.font = .systemFont(ofSize: 13, weight: p == pane ? .semibold : .medium)
        }
    }

    private func gap(_ h: CGFloat) -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.heightAnchor.constraint(equalToConstant: h).isActive = true
        return v
    }

    // MARK: - General (application preferences)

    private var loginCheck: NSButton!
    private var scrollDirPopup: NSPopUpButton!

    /// UserDefaults key: when true, scrolling DOWN on a knob increases
    /// the value (classic mouse-wheel convention — "wheel down = more"),
    /// the reverse of the natural trackpad direction. Read live by
    /// GainKnob.scrollWheel.
    static let invertScrollKey = UserDefaultsKeys.invertKnobScroll

    private func buildGeneral(into body: NSStackView) {
        // STARTUP — app-local concern.
        SettingsSection.add(to: body, "Startup")
        loginCheck = NSButton(checkboxWithTitle: "Launch Quartet Buddy at login",
                              target: self, action: #selector(loginChanged(_:)))
        // The checkbox mirrors the actual registration (SMAppService) —
        // previously it never read state back and desynced from the
        // menubar toggle and the `launchAtLogin` key.
        loginCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off
        body.addArrangedSubview(loginCheck)

        // KNOB INTERACTION — scroll-direction preference, live-read by
        // the control window's knobs (no restart needed).
        SettingsSection.add(to: body, "Knob interaction")
        scrollDirPopup = NSPopUpButton()
        scrollDirPopup.addItems(withTitles: ["Standard", "Inverted"])
        scrollDirPopup.selectItem(
            at: UserDefaults.standard.bool(forKey: Self.invertScrollKey) ? 1 : 0)
        scrollDirPopup.action = #selector(scrollDirectionChanged(_:))
        scrollDirPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Scroll direction",
                                                  control: scrollDirPopup,
                                                  controlWidth: 160))
        body.addArrangedSubview(SettingsHelpText.label(
            "Standard: scroll up increases the value; Inverted goes the other way\n" +
            "(classic wheel — down = more). Applies only to the knobs in Quartet\n" +
            "Buddy (gain, trim, monitor level) — never to system scrolling."))

        // TROUBLESHOOTING
        SettingsSection.add(to: body, "Troubleshooting")
        body.addArrangedSubview(NSButton(title: "Open Debug Log…", target: self,
                                         action: #selector(openLog(_:))))
    }

    // MARK: - Shortcuts (the Keyboard Shortcuts table)

    private var globalCheck: NSButton!
    private var searchField: NSSearchField!
    private var filterPopup: NSPopUpButton!
    private var shortcutStack: NSStackView!
    /// The pane's form stack (the page's fixed-width content area) — every
    /// table row and the column header pin to ITS width, so all rows share
    /// one grid regardless of how long each action name is.
    private var shortcutBody: NSStackView?
    private var volStepLabel: NSTextField!
    private var fineStepLabel: NSTextField!
    private var expandedSections: Set<String> = [
        "Window & Navigation", "Speakers", "Headphones",
        "Volume-Control Target", "Talkback", "Plug-ins", "Safety"]
    private var pendingScope: [ShortcutAction: Bool] = [:]
    /// The Global checkbox of each visible row (rebuilt with the table).
    private var scopeChecks: [ShortcutAction: NSButton] = [:]

    /// THE SHARED COLUMN GRID — one definition for the header and every
    /// row, in order: stretchable Action | Shortcut | clear | Global.
    /// Column positions never depend on label or shortcut-text lengths.
    private enum ShortcutColumns {
        static let recordWidth: CGFloat = 140
        static let clearWidth: CGFloat = 26
        static let globalWidth: CGFloat = 40
        static let spacing: CGFloat = 8
    }

    private func buildShortcuts(into body: NSStackView) {
        shortcutBody = body
        let controls = NSStackView()
        controls.orientation = .horizontal
        controls.spacing = 10
        controls.translatesAutoresizingMaskIntoConstraints = false
        searchField = NSSearchField()
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Search actions…"
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.sendsWholeSearchString = false
        searchField.sendsSearchStringImmediately = true
        controls.addArrangedSubview(searchField)
        filterPopup = NSPopUpButton()
        filterPopup.translatesAutoresizingMaskIntoConstraints = false
        filterPopup.addItems(withTitles: ["All shortcuts", "Global shortcuts", "App-only shortcuts"])
        filterPopup.target = self
        filterPopup.action = #selector(filterChanged(_:))
        controls.addArrangedSubview(filterPopup)
        body.addArrangedSubview(controls)

        // the table: column header + groups + rows, rebuilt on each change
        shortcutStack = NSStackView()
        shortcutStack.orientation = .vertical
        shortcutStack.alignment = .leading
        shortcutStack.spacing = 3
        shortcutStack.translatesAutoresizingMaskIntoConstraints = false
        body.addArrangedSubview(shortcutStack)
        let header = shortcutHeaderRow()
        shortcutStack.addArrangedSubview(header)
        pinRowWidth(header)

        // footer
        SettingsSection.add(to: body, "Options")
        globalCheck = NSButton(checkboxWithTitle: "Enable global shortcuts",
                               target: self, action: #selector(globalToggled(_:)))
        body.addArrangedSubview(globalCheck)
        body.addArrangedSubview(SettingsHelpText.label(
            "Global shortcuts work while another app is active."))

        body.addArrangedSubview(LabeledSettingRow(
            "Volume step", control: stepperRow(tag: 1), controlWidth: 110))
        body.addArrangedSubview(LabeledSettingRow(
            "Fine step", control: stepperRow(tag: 2), controlWidth: 110))
        body.addArrangedSubview(SettingsHelpText.label(
            ""))  // placeholder keeps a consistent row; text set in rebuild
        fineStepHelp = body.arrangedSubviews.last as? NSTextField

        let restore = NSButton(title: "Restore Defaults…", target: self,
                               action: #selector(restoreDefaults(_:)))
        body.addArrangedSubview(restore)

        NSLayoutConstraint.activate([
            searchField.widthAnchor.constraint(equalToConstant: 200),
            filterPopup.widthAnchor.constraint(equalToConstant: 170),
        ])
    }

    private var fineStepHelp: NSTextField?

    /// The column header row — the same shared grid as the action rows:
    /// stretchable Action | Shortcut (right-aligned in its column) |
    /// clear-cell spacer | Global (centered in its column). Its cells
    /// therefore sit exactly above the rows' controls. Pinned to the page
    /// width together with the rows, so the columns can't drift.
    private func shortcutHeaderRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = ShortcutColumns.spacing
        row.translatesAutoresizingMaskIntoConstraints = false

        let action = NSTextField(labelWithString: "Action")
        action.font = .systemFont(ofSize: 11)
        action.textColor = .secondaryLabelColor
        action.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)   // stretches
        row.addArrangedSubview(action)

        let shortcut = NSTextField(labelWithString: "Shortcut")
        shortcut.font = .systemFont(ofSize: 11)
        shortcut.textColor = .secondaryLabelColor
        shortcut.alignment = .right
        row.addArrangedSubview(shortcut)

        // empty cell over the clear column keeps the column pitch
        row.addArrangedSubview(centeredCell(NSView(), width: ShortcutColumns.clearWidth))

        let global = NSTextField(labelWithString: "Global")
        global.font = .systemFont(ofSize: 11)
        global.textColor = .secondaryLabelColor
        global.alignment = .center
        row.addArrangedSubview(centeredCell(global, width: ShortcutColumns.globalWidth))
        return row
    }

    /// A fixed-width column CELL with its control centered horizontally
    /// and vertically — used for the clear buttons and the Global
    /// checkboxes (and their header captions), so a checkbox sits in the
    /// exact center of its column whatever its own bounds.
    private func centeredCell(_ control: NSView, width: CGFloat) -> NSView {
        let cell = NSView()
        cell.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(control)
        NSLayoutConstraint.activate([
            cell.widthAnchor.constraint(equalToConstant: width),
            cell.heightAnchor.constraint(greaterThanOrEqualToConstant: 20),
            control.centerXAnchor.constraint(equalTo: cell.centerXAnchor),
            control.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    /// One fixed-column shortcut row built from the SAME grid as the
    /// header: the stretchable Action cell takes the remaining width, and
    /// the Shortcut / clear / Global cells have identical widths on every
    /// row — nothing depends on the length of a name or a combo.
    private func makeShortcutRow(_ action: ShortcutAction, shortcuts: ShortcutManager) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = ShortcutColumns.spacing
        row.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: action.title)
        label.font = .systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingTail
        label.cell?.wraps = false
        // stretches to fill the Action column, truncates only if needed
        label.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        row.addArrangedSubview(label)

        let record = NSButton(title: "", target: self, action: #selector(recordShortcut(_:)))
        record.bezelStyle = .rounded
        record.controlSize = .regular
        record.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
        setShortcutTitle(record, action, shortcuts)
        row.addArrangedSubview(record)

        let clear = NSButton(title: "×", target: self, action: #selector(clearShortcut(_:)))
        clear.bezelStyle = .recessed
        clear.toolTip = "Clear shortcut"
        clear.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
        clear.font = .systemFont(ofSize: 12)
        clear.isEnabled = shortcuts.bindings[action] != nil
        row.addArrangedSubview(centeredCell(clear, width: ShortcutColumns.clearWidth))

        let global = NSButton(checkboxWithTitle: "", target: self,
                              action: #selector(scopeToggled(_:)))
        global.toolTip = "Global — works while another app is active"
        global.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
        global.state = (shortcuts.bindings[action]?.isGlobal ?? action.defaultGlobal) ? .on : .off
        scopeChecks[action] = global
        row.addArrangedSubview(centeredCell(global, width: ShortcutColumns.globalWidth))

        NSLayoutConstraint.activate([
            record.widthAnchor.constraint(equalToConstant: ShortcutColumns.recordWidth),
        ])
        return row
    }

    /// Rows must span the page content width — pinned AFTER the row enters
    /// the hierarchy (a cross-hierarchy constraint may only be activated
    /// once the anchors share a common ancestor), and to the PAGE's fixed
    /// content width, not the stack's own width.
    private func pinRowWidth(_ v: NSView) {
        guard let body = shortcutBody else { return }
        v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
    }

    /// Recorder title = the binding (or "Not set"), tinted orange with an
    /// explanatory tooltip when another action holds the same combo in
    /// the same scope. Reassignment still asks first (see recordShortcut).
    private func setShortcutTitle(_ button: NSButton, _ action: ShortcutAction,
                                  _ shortcuts: ShortcutManager) {
        guard let binding = shortcuts.bindings[action] else {
            button.title = "Not set"
            button.toolTip = "Record a key combination"
            return
        }
        if let other = sameScopeConflict(of: action, in: shortcuts) {
            button.attributedTitle = NSAttributedString(
                string: binding.combo.displayString,
                attributes: [.foregroundColor: GGTheme.monitorOrange,
                             .font: NSFont.systemFont(ofSize: 13)])
            button.toolTip = "\"\(binding.combo.displayString)\" is also assigned to " +
                "\"\(other.title)\" in the same scope."
            QBLog.log("shortcuts: conflict — \(action) shares \(binding.combo.displayString) " +
                      "with \(other) (same scope)")
        } else {
            button.title = binding.combo.displayString
            button.toolTip = nil
        }
    }

    /// Another action with the SAME key combination AND scope (global vs
    /// app-only) — visible conflicts, never silently replaced.
    private func sameScopeConflict(of action: ShortcutAction,
                                   in shortcuts: ShortcutManager) -> ShortcutAction? {
        guard let b = shortcuts.bindings[action] else { return nil }
        for other in ShortcutAction.allCases where other != action {
            if let ob = shortcuts.bindings[other],
               ob.combo.keyCode == b.combo.keyCode,
               ob.combo.modifiers == b.combo.modifiers,
               ob.isGlobal == b.isGlobal {
                return other
            }
        }
        return nil
    }

    private func makeStepStepper(_ tag: Int) -> NSStepper {
        let key = tag == 2 ? UserDefaultsKeys.fineStep : UserDefaultsKeys.volumeStep
        let s = NSStepper()
        s.minValue = 0.5
        s.maxValue = 6
        s.increment = 0.5
        s.valueWraps = false
        s.doubleValue = (UserDefaults.standard.double(forKey: key) > 0
            ? UserDefaults.standard.double(forKey: key) : (tag == 2 ? 0.5 : 2))
        s.tag = tag
        s.target = self
        s.action = #selector(stepChanged(_:))
        return s
    }

    private func stepLabel() -> NSTextField {
        let f = NSTextField(labelWithString: "")
        f.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        return f
    }

    private func stepperRow(tag: Int) -> NSView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let s = makeStepStepper(tag)
        s.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(s)
        let l = tag == 2 ? {
            fineStepLabel = stepLabel(); return fineStepLabel!
        }() : {
            volStepLabel = stepLabel(); return volStepLabel!
        }()
        l.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(l)
        return stack
    }

    @objc private func stepChanged(_ sender: NSStepper) {
        let key = sender.tag == 2 ? UserDefaultsKeys.fineStep : UserDefaultsKeys.volumeStep
        UserDefaults.standard.set(sender.doubleValue, forKey: key)
        (sender.tag == 2 ? fineStepLabel : volStepLabel)?
            .stringValue = String(format: "%.1f dB", sender.doubleValue)
    }

    @objc private func searchChanged(_ sender: NSSearchField) { rebuildShortcuts() }
    @objc private func filterChanged(_ sender: NSPopUpButton) { rebuildShortcuts() }

    @objc private func globalToggled(_ sender: NSButton) {
        shortcuts?.globalEnabled = sender.state == .on
        rebuildShortcuts()
    }

    @objc private func restoreDefaults(_ sender: NSButton) {
        let alert = NSAlert()
        alert.messageText = "Restore default shortcuts?"
        alert.informativeText = "Your current bindings will be replaced."
        alert.addButton(withTitle: "Restore Defaults")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            shortcuts?.restoreDefaults()
            rebuildShortcuts()
        }
    }

    /// Rebuild the shortcut table: groups in catalog order, plain
    /// disclosure headers, fixed-column rows. A search reveals matches
    /// inside collapsed groups (groups force-expand while searching).
    private func rebuildShortcuts() {
        guard let shortcuts, let shortcutStack else { return }
        globalCheck.state = shortcuts.globalEnabled ? .on : .off
        volStepLabel.stringValue = String(format: "%.1f dB", shortcuts.volumeStep)
        fineStepLabel.stringValue = String(format: "%.1f dB", shortcuts.fineStep)
        fineStepHelp?.stringValue =
            "Steps for the volume/monitor keyboard shortcuts — apply only when a shortcut is used."

        let q = (searchField.stringValue).trimmingCharacters(in: .whitespaces).lowercased()
        let filter = filterPopup.indexOfSelectedItem

        // keep the column header at the top while the groups rebuild
        let header = shortcutStack.arrangedSubviews.first
        shortcutStack.views.forEach { shortcutStack.removeView($0) }
        scopeChecks.removeAll()
        if let header {
            shortcutStack.addArrangedSubview(header)
            pinRowWidth(header)
        }

        for section in orderedSections() {
            let actions = ShortcutAction.allCases.filter { $0.section == section }.filter { action in
                if filter == 1, !(shortcuts.bindings[action]?.isGlobal ?? action.defaultGlobal) { return false }
                if filter == 2, (shortcuts.bindings[action]?.isGlobal ?? action.defaultGlobal) { return false }
                if !q.isEmpty,
                   !action.title.lowercased().contains(q),
                   !action.section.lowercased().contains(q) { return false }
                return true
            }
            guard !actions.isEmpty else { continue }
            let expanded = !q.isEmpty || expandedSections.contains(section)
            shortcutStack.addArrangedSubview(sectionHeader(section, expanded: expanded))
            guard expanded else { continue }
            for action in actions {
                let row = makeShortcutRow(action, shortcuts: shortcuts)
                shortcutStack.addArrangedSubview(row)
                pinRowWidth(row)
            }
        }
        let spacer = gap(4)
        shortcutStack.addArrangedSubview(spacer)
    }

    /// A plain disclosure heading (no recessed pill) that toggles its
    /// group — triangle + section name in the standard heading style.
    private func sectionHeader(_ section: String, expanded: Bool) -> NSView {
        let b = NSButton(title: "\(expanded ? "▾" : "▸")  \(section)", target: self,
                         action: #selector(sectionToggled(_:)))
        b.isBordered = false
        b.alignment = .left
        b.font = .systemFont(ofSize: 12, weight: .semibold)
        b.contentTintColor = .labelColor
        b.identifier = NSUserInterfaceItemIdentifier(section)
        b.translatesAutoresizingMaskIntoConstraints = false
        return b
    }

    private func orderedSections() -> [String] {
        var seen: [String] = []
        for a in ShortcutAction.allCases where !seen.contains(a.section) { seen.append(a.section) }
        return seen
    }

    @objc private func sectionToggled(_ sender: NSButton) {
        guard let section = sender.identifier?.rawValue else { return }
        if expandedSections.contains(section) { expandedSections.remove(section) }
        else { expandedSections.insert(section) }
        rebuildShortcuts()
    }

    @objc private func recordShortcut(_ sender: NSButton) {
        guard let action = ShortcutAction(rawValue: sender.identifier?.rawValue ?? "") else { return }
        // capture the row's current scope before the async recorder runs
        pendingScope[action] = (scopeChecks[action]?.state ?? (action.defaultGlobal ? .on : .off)) == .on
        HotKeyRecorder.record(title: "\(action.title) Shortcut") { [weak self] combo in
            guard let self, let shortcuts = self.shortcuts else { return }
            guard let combo else { return }   // Esc = keep current binding
            if let other = shortcuts.conflict(for: combo, excluding: action) {
                let alert = NSAlert()
                alert.messageText = "\"\(combo.displayString)\" is already assigned"
                alert.informativeText =
                    "It is currently used by \"\(other.title)\" (\(other.section))."
                alert.addButton(withTitle: "Reassign")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() != .alertFirstButtonReturn { return }
            }
            shortcuts.assign(action, combo: combo,
                             isGlobal: self.pendingScope[action] ?? action.defaultGlobal)
            self.pendingScope[action] = nil
            self.rebuildShortcuts()
        }
    }

    @objc private func clearShortcut(_ sender: NSButton) {
        guard let shortcuts,
              let action = ShortcutAction(rawValue: sender.identifier?.rawValue ?? "") else { return }
        shortcuts.assign(action, combo: nil, isGlobal: false)
        rebuildShortcuts()
    }

    @objc private func scopeToggled(_ sender: NSButton) {
        guard let shortcuts, let action = ShortcutAction(rawValue: sender.identifier?.rawValue ?? ""),
              var binding = shortcuts.bindings[action] else { return }
        binding.isGlobal = sender.state == .on
        shortcuts.assign(action, combo: binding.combo, isGlobal: binding.isGlobal)
        rebuildShortcuts()
    }

    // MARK: - Quartet (hardware configuration)

    private var quartetStatusField: NSTextField!
    private var hardwareNotice: HardwareAvailabilityNotice!
    private var quartetSegment: NSSegmentedControl!
    /// The three sub-sections of the Quartet page (Controls / Channel
    /// Names / Outputs) — one visible at a time.
    private var quartetSectionStacks: [NSStackView] = []

    private func buildQuartet(into body: NSStackView) {
        // status + one clear availability message for the whole page
        quartetStatusField = NSTextField(labelWithString: "Apogee Quartet")
        quartetStatusField.font = .systemFont(ofSize: 11)
        quartetStatusField.textColor = .secondaryLabelColor
        body.addArrangedSubview(quartetStatusField)
        hardwareNotice = HardwareAvailabilityNotice(
            text: "Quartet disconnected. Showing last-known settings. Connect the device to make changes.")
        hardwareNotice.isHidden = true
        body.addArrangedSubview(hardwareNotice)

        quartetSegment = NSSegmentedControl(
            labels: ["Controls", "Channel Names", "Outputs", "Hardware Mixers"],
            trackingMode: .selectOne, target: self,
            action: #selector(quartetSectionChanged(_:)))
        quartetSegment.selectedSegment = 0
        body.addArrangedSubview(quartetSegment)

        let controls = formStack()
        buildQuartetControls(controls)
        let names = formStack()
        buildQuartetNames(names)
        let levels = formStack()
        buildQuartetLevels(levels)
        let mixers = formStack()
        buildQuartetMixers(mixers)
        quartetSectionStacks = [controls, names, levels, mixers]
        body.addArrangedSubview(controls)
        body.addArrangedSubview(names)
        body.addArrangedSubview(levels)
        body.addArrangedSubview(mixers)
        names.isHidden = true
        levels.isHidden = true
        mixers.isHidden = true
    }

    @objc private func quartetSectionChanged(_ sender: NSSegmentedControl) {
        for (i, stack) in quartetSectionStacks.enumerated() {
            stack.isHidden = i != sender.selectedSegment
        }
        if sender.selectedSegment == quartetSectionStacks.count - 1 {
            refreshMixers()   // the mixers' read-backs fetch on open
        }
    }

    // --- Controls: touchscreen flags + front-panel pads, hardware-backed

    /// The Touchscreen checkboxes (keyed by dev-node property name).
    private var touchscreenChecks: [String: NSButton] = [:]
    /// True while refresh is copying tree state into the checkboxes.
    private var touchscreenSyncing = false

    /// Front-panel pad assignment popups (Pad A/B/C, Encoder press),
    /// plus the action enum captured from Apogee Control 2 (Oct 25–26
    /// 2026) — `padGroups` mirrors AC2's dropdown structure; `padActions`
    /// is the flat reverse lookup used by refresh.
    private var padPopups: [NSPopUpButton] = []
    private var padSyncing = false
    static let padGroups: [(group: String, items: [(name: String, value: Int)])] = [
        ("Mute", [("Speaker", 0x20002), ("Headphone", 0x20003), ("All Outputs", 0x20004)]),
        ("Dim", [("Speaker", 0x30002), ("Headphone", 0x30003), ("All Outputs", 0x30004)]),
        ("Sum to Mono", [("Speaker", 0x40002), ("Headphone", 0x40003), ("All Outputs", 0x40004)]),
        ("Clear Meters", [("", 0x60001)]),
        ("Engage Speaker Set", [("Set 1", 0x70005), ("Set 2", 0x70006), ("Set 3", 0x70007)]),
    ]
    /// Encoder press restricted set — Apogee Control 2 gives the encoder
    /// a SHORTER menu than the pads (Mute ▸… + Toggle ▸ Mute Speaker/HP).
    /// An out-of-menu value written to the encoder left its action at 0x0
    /// (inert — verified), so the pads and the encoder keep separate
    /// option sets.
    static let encoderGroups: [(group: String, items: [(name: String, value: Int)])] = [
        ("Mute", [("Speaker", 0x20002), ("Headphone", 0x20003), ("All Outputs", 0x20004)]),
        ("Toggle", [("Mute Speaker/HP", 0x5000B)]),
    ]
    /// Flat list in AC2's dropdown order — labels exactly mirrored from
    /// the group structure. Used by refresh + app-side mapping.
    static var padActions: [(name: String, value: Int)] {
        padGroups.flatMap { g in
            g.items.map { item in
                (g.items.count == 1 ? g.group : "\(g.group) — \(item.name)", item.value)
            }
        }
    }

    /// Touchscreen checkboxes must be able to represent an unknown reading;
    /// AppKit otherwise coerces `.mixed` to `.on` when this is not enabled.
    static func makeTouchscreenCheckbox(title: String, target: AnyObject?, action: Selector?) -> NSButton {
        let check = TouchscreenCheckbox(checkboxWithTitle: title, target: target, action: action)
        check.allowsMixedState = true
        return check
    }

    static func touchscreenCheckboxState(_ value: Bool?) -> NSControl.StateValue {
        guard let value else { return .mixed }
        return value ? .on : .off
    }

    private func buildQuartetControls(_ stack: NSStackView) {
        // Touchscreen preferences — the same bits the Quartet's own
        // touchscreen settings page flips, written straight through
        // ApogeeGlue (dev/<serial>/{peakHold, overHold, lockHomeScreen}).
        SettingsSection.add(to: stack, "Touchscreen")
        for (key, title, tip) in [
            ("peakHold", "Hold meter peaks",
             "Level meters hold a peak marker on the touchscreen."),
            ("overHold", "Hold overload indicators",
             "Hold the red clip indicator until acknowledged."),
            ("lockHomeScreen", "Lock home screen",
             "Locks the touchscreen to its home screen (needs the touchscreen to unlock again)."),
        ] {
            let check = Self.makeTouchscreenCheckbox(title: title, target: self,
                                                     action: #selector(deviceFlagChanged(_:)))
            check.identifier = NSUserInterfaceItemIdentifier(key)
            check.toolTip = tip
            stack.addArrangedSubview(check)
            touchscreenChecks[key] = check
        }

        // FRONT-PANEL ASSIGNMENTS — the three A/B/C touchpads + the
        // encoder push, assignable like any output action (verified live:
        // writing Touchpad_A.actionButton remaps the pad; the enum was
        // captured by driving Apogee Control 2 — see docs/protocol-notes.md).
        SettingsSection.add(to: stack, "Front-panel assignments")
        for (i, title) in ["Pad A", "Pad B", "Pad C", "Encoder press"].enumerated() {
            let p = NSPopUpButton()
            p.translatesAutoresizingMaskIntoConstraints = false
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (group, items) in (i == 3 ? Self.encoderGroups : Self.padGroups) {
                if items.count == 1 {
                    let item = menu.addItem(withTitle: group, action: nil, keyEquivalent: "")
                    item.representedObject = items[0].value
                    continue
                }
                // GROUP HEADER — non-selectable, like AC2's dropdown
                menu.addItem(.sectionHeader(title: group))
                for (leaf, value) in items {
                    let item = menu.addItem(withTitle: "\(group) — \(leaf)",
                                            action: nil, keyEquivalent: "")
                    item.representedObject = value
                    item.indentationLevel = 1
                }
            }
            p.menu = menu
            p.action = #selector(padAssignmentChanged(_:))
            p.target = self
            p.tag = 3700 + i
            stack.addArrangedSubview(LabeledSettingRow(title, control: p, controlWidth: 260))
            padPopups.append(p)
        }
        stack.addArrangedSubview(SettingsHelpText.label(
            "What each pad does at a touch — the same assignments Apogee Control 2\nedits."))
        // One section-level note instead of repeated explanations.
        stack.addArrangedSubview(SettingsHelpText.label(
            "Changes are written to the connected Quartet."))
    }

    /// Copy the tree's pad assignments into the popups (bound to the
    /// actionButtons children's `actionButton` values, latest tree state
    /// is picked up by our tree polling).
    private var lastPadValues: [Int?] = []

    private func refreshPads() {
        guard !padPopups.isEmpty else { return }
        padSyncing = true
        defer { padSyncing = false }
        var values = readPadAssignments?() ?? []
        if values.count != padPopups.count { values = lastPadValues }
        // 11.7 anti-flicker: a failed read keeps the LAST good value (no
        // disable/re-enable churn — the device answers ~always but a busy
        // instant must not blink the whole section); the popups are touched
        // only when the value actually changed.
        for (i, popup) in padPopups.enumerated() {
            let v = i < values.count ? values[i] : nil
            let last = i < lastPadValues.count ? lastPadValues[i] : nil
            if v == nil, last != nil {
                continue   // one failed read — keep showing the last state
            }
            if v != last {
                popup.isEnabled = v != nil
                if let v, let item = deepItem(in: popup.menu, value: v) {
                    popup.select(item)
                }
            }
        }
        lastPadValues = values
    }

    /// Hierarchical menu lookup — the pad popups are NSMenus with
    /// submenus, so selectItem(at:) alone can't reach the leaves.
    private func deepItem(in menu: NSMenu?, value: Int) -> NSMenuItem? {
        guard let menu else { return nil }
        for it in menu.items {
            if let r = it.representedObject as? Int, r == value { return it }
            if let sub = it.submenu, let found = deepItem(in: sub, value: value) { return found }
        }
        return nil
    }

    /// A pad action was picked — 11.7: the touchscreen's MCU re-asserts
    /// the pad registers every ~5 s from its own store, so vendor writes
    /// get reverted (the flicker + the snap-back). The pads = the
    /// touchscreen's territory: the popup reverts to the device's state.
    @objc private func padAssignmentChanged(_ sender: NSPopUpButton) {
        guard !padSyncing, let v = sender.selectedItem?.representedObject as? Int else { return }
        let slot = sender.tag - 3700
        writePadAssignment?(slot, v)
        // the honest revert: the MCU owns the value — re-sync on the next
        // refresh (kept enabled so the user sees the live assignments)
        QBLog.log("settings: pad \(slot) → \(String(v, radix: 16))")
    }

    /// Copy the tree's current flag values into the checkboxes (disabled
    /// while the Quartet is away / no tree yet).
    private func refreshTouchscreen() {
        guard !touchscreenChecks.isEmpty else { return }
        let props = readDeviceProps?()
        touchscreenSyncing = true
        defer { touchscreenSyncing = false }
        for (key, check) in touchscreenChecks {
            let value: Bool?
            if let props, let glued = TreeDomain.boolIn(props, key) {
                value = glued
            } else if let v = readFlagDirect?(key),
                      let direct = ProtocolDomain.boolean(fromByte: v) {
                // 11.7 offline: only protocol 0/1 bytes are valid flags.
                value = direct
            } else {
                value = nil
            }
            // Unknown is not a stale ON/OFF: show mixed and expose "unknown"
            // to accessibility before disabling the checkbox.
            check.state = Self.touchscreenCheckboxState(value)
            if let value {
                check.setAccessibilityValue(value ? "on" : "off")
                check.isEnabled = true
            } else {
                check.setAccessibilityValue("unknown")
                check.isEnabled = false
            }
        }
    }

    /// A Touchscreen checkbox flipped — one setProperty (bool) through the
    /// glue; the hardware echoes it back and the tree refreshes the row.
    @objc private func deviceFlagChanged(_ sender: NSButton) {
        guard !touchscreenSyncing,
              let key = sender.identifier?.rawValue else { return }
        if writeDeviceFlag != nil, readFlagDirect?(key) == nil {
            writeDeviceFlag?(key, sender.state == .on)
        } else if writeFlagDirect?(key, sender.state == .on) != true {
            QBLog.log("settings: flag \(key) write failed offline — reverting")
            sender.state = sender.state == .on ? .off : .on
        }
    }

    // --- Channel Names

    /// One rename row: fixed physical-channel label + editable field
    /// with the current name. Commits on Return / lost focus; Escape
    /// cancels (see the field-editor delegate below).
    private func nameRow(_ title: String, tag: Int) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = SettingsLayout.labelControlGap
        row.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(label)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 20))
        field.font = .systemFont(ofSize: 12)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.delegate = self
        field.tag = tag
        row.addArrangedSubview(field)
        nameFields.append(field)
        NSLayoutConstraint.activate([
            label.widthAnchor.constraint(equalToConstant: SettingsLayout.labelColumn),
            field.widthAnchor.constraint(equalToConstant: SettingsLayout.controlWidth),
        ])
        return row
    }

    private func nameBlock(into stack: NSStackView, _ title: String, _ subtitle: String,
                           _ labels: [String], _ baseTag: Int) {
        SettingsSection.add(to: stack, title)
        stack.addArrangedSubview(SettingsHelpText.label(subtitle))
        for (i, label) in labels.enumerated() {
            stack.addArrangedSubview(nameRow(label, tag: baseTag + i))
        }
    }

    private func buildQuartetNames(_ stack: NSStackView) {
        nameBlock(into: stack, "Inputs",
                  "Renames are written to the connected Quartet — the touchscreen and\nApogee Control 2 show these names.",
                  Self.hwInLabels, 5000)
        nameBlock(into: stack, "Outputs",
                  "Main Out, Headphones and the six ¼\" outputs — also written to\nthe hardware.",
                  Self.hwOutLabels, 5010)
        nameBlock(into: stack, "Stereo Pair Names",
                  "Shown only in Quartet Buddy's window (defaults like \"Out 1–2\");\nleave empty to fall back to the physical pair name.",
                  Self.pairLabels, 5020)
        nameBlock(into: stack, "Optical Inputs",
                  "App-side names for the eight optical inputs via ADAT (shown\nin the Optical bank and Gain Assistant); leave empty to show\njust \"Optical n\".",
                  Self.adatLabels, 5030)
        stack.addArrangedSubview(SettingsHelpText.label(
            "Press Return (or click away) to commit a rename; Esc cancels the edit."))
    }

    /// Tree → the fields. Skips a field while it has an editor, so a
    /// hardware refresh never clobbers an in-progress edit.
    private func rebuildNames() {
        guard !nameFields.isEmpty else { return }
        nameSuppress = true
        defer { nameSuppress = false }
        let values = readNames?() ?? []
        let connected = values.count == nameRows.count
        for (i, field) in nameFields.enumerated() {
            let v = i < values.count ? values[i] : ""
            if field.stringValue != v, field.currentEditor() == nil {
                field.stringValue = v
            }
            field.isEnabled = connected
        }
    }

    /// A rename commit — on Return or when the field loses focus
    /// (never per keystroke). Hardware names skip empty strings (the
    /// hardware can hold an empty name but that looks like a bug on the
    /// screen); pair names empty = revert to the physical pair name.
    func controlTextDidEndEditing(_ obj: Notification) {
        guard !nameSuppress, let field = obj.object as? NSTextField,
              field.tag >= 5000, field.tag < nameFields.count + 5000,
              let i = nameFields.firstIndex(of: field) else { return }
        let value = field.stringValue.trimmingCharacters(in: .whitespaces)
        let original = nameEditOriginals[ObjectIdentifier(field)]
        nameEditOriginals[ObjectIdentifier(field)] = nil
        // restore without a write: Escape restores first, then ends the
        // edit; a lost focus with a value equal to the captured one is
        // also a no-op.
        if let original, value == original { return }
        let row = nameRows[i]
        if row.kind == .pair || row.kind == .adat {
            writeName?(i, value)          // empty = revert (handled app-side)
        } else if !value.isEmpty {
            writeName?(i, value)
        }
        rebuildNames()
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              nameFields.firstIndex(of: field) != nil else { return }
        nameEditOriginals[ObjectIdentifier(field)] = field.stringValue
    }

    /// Escape in a name field cancels the edit: restore the captured
    /// value and end editing without a hardware write (the end-edit pass
    /// runs while suppressed so no commit handler fires).
    func control(_ control: NSControl, textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)),
              let field = control as? NSTextField,
              nameFields.firstIndex(of: field) != nil else { return false }
        field.stringValue = nameEditOriginals[ObjectIdentifier(field)] ?? field.stringValue
        nameEditOriginals[ObjectIdentifier(field)] = nil
        nameSuppress = true
        field.window?.makeFirstResponder(nil)
        nameSuppress = false
        return true
    }

    // --- Outputs (routing + hardware trim + reference levels; formerly
    //     the "Output Levels" sub-page)

    var readLineOutLevels: (() -> [(name: String, refLevel: Int?)])?
    var writeLineOutLevel: ((Int, Int) -> Void)?

    /// Line-output firmware trim (pairs 1…3 = Analog Out 1/2…5/6). Expects
    /// `(name, trim?)` triples — trim nil = unknown/unreadable (the row
    /// shows a dash and NO slider handle, so an unknown setting never
    /// looks like a chosen position).
    var readHwoutTrims: (() -> [(name: String, trim: Double?)])?
    var writeHwoutTrim: ((Int, Double) -> Void)?

    // --- Hardware mixers (Quartet ▸ Hardware Mixers)

    /// The two hardware mixers as rows: fader (dB+48) and pan (byte =
    /// pan×128) per channel, live read-backs at refresh. VERIFIED 11/8:
    /// wValue = the mixer (0 = Mixer 1, 1 = Mixer 2), wIndex = the source
    /// (0-11 inputs, 12/13 = the stereo playback pair), and the FADER is
    /// the gate (the 0x4F byte does not mute — no mute checkbox here).
    /// Route an output to "Mixer 1"/"Mixer 2" (bytes 4/5) to play a mix.
    private var mixerStrips: [MixerStrip] = []
    private var mixerPlane = 0
    private var mixerSuppress = false
    private var mixerSegmented: NSSegmentedControl?
    private var mixerBankScroll: NSScrollView?
    private var mixerAwayNote: NSTextField?
    private var mixerOpenButton: NSButton?
    private var mixerWindow: NSWindow?
    private var mixerBank: MixerBankView?
    private var mixerWindowSegmented: NSSegmentedControl?

    // MARK: mixer mute/solo (APP-LEVEL — the hardware has no mute register;
    // a muted row's both side slots sit at −48 while the fader/pan stay on
    // the sliders; the pre-suppression state = the sliders themselves, and
    // the flags persist in defaults)

    private func mixFlag(_ key: String, _ plane: Int, _ row: Int) -> Bool {
        UserDefaults.standard.bool(forKey: UserDefaultsKeys.mixerChannel(key, String(plane), row))
    }
    private func setMixFlag(_ key: String, _ plane: Int, _ row: Int, _ v: Bool) {
        UserDefaults.standard.set(v, forKey: UserDefaultsKeys.mixerChannel(key, String(plane), row))
    }

    /// A row is silent when muted, or when another row in the mixer solos.
    private func mixerRowSuppressed(_ plane: Int, _ row: Int) -> Bool {
        if mixFlag("mute", plane, row) { return true }
        let anySolo = (0..<Self.mixerRows.count).contains {
            mixFlag("solo", plane, $0)
        }
        return anySolo && !mixFlag("solo", plane, row)
    }

    /// Rewrite every row of one mixer per the mute/solo state: suppressed
    /// rows = both sides at −48; live rows = their fader/pan strips.
    private func applyMixState(_ plane: Int) {
        for (row, def) in Self.mixerRows.enumerated() {
            guard row < mixerStrips.count else { continue }
            let strip = mixerStrips[row]
            let faderDB = strip.faderDB
            let panByte = strip.panByte
            if mixerRowSuppressed(plane, row) {
                for ch in def.channels {
                    writeMixerGains?(plane, Int(ch), 0, 0)
                }
            } else {
                let gains = Self.mixerGains(faderDB: faderDB, panByte: panByte)
                for ch in def.channels {
                    writeMixerGains?(plane, Int(ch), gains.l, gains.r)
                }
            }
        }
    }

    private func mixerMuteChanged(row: Int, on: Bool) {
        guard !mixerSuppress else { return }
        setMixFlag("mute", mixerPlane, row, on)
        applyMixState(mixerPlane)
    }

    private func mixerSoloChanged(row: Int, on: Bool) {
        guard !mixerSuppress else { return }
        setMixFlag("solo", mixerPlane, row, on)
        applyMixState(mixerPlane)
    }

    /// The row model: label + the register channels the row drives (the
    /// Playback = one logical stereo channel, slot 12 in each side block).
    private static let mixerRows: [(label: String, channels: [UInt16])] = [
        ("A1", [0]), ("A2", [1]), ("A3", [2]), ("A4", [3]),
        ("O1", [4]), ("O2", [5]), ("O3", [6]),
        ("O4", [7]), ("O5", [8]), ("O6", [9]),
        ("O7", [10]), ("O8", [11]),
        ("Playback", [12]),
    ]

    private static func mixerFaderFormat(_ db: Int) -> String {
        db == 0 ? "0 dB" : "\(db) dB"
    }

    private static func mixerPanFormat(_ byte: Int) -> String {
        byte == 64 ? "C" : (byte < 64 ? "L \(64 - byte)" : "R \(byte - 64)")
    }

    private func buildQuartetMixers(_ stack: NSStackView) {
        SettingsSection.add(to: stack, "Hardware Mixers")
        // the header: the mixer selector + the info + the window button
        let header = NSStackView()
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY
        header.translatesAutoresizingMaskIntoConstraints = false
        let seg = NSSegmentedControl(labels: ["Mixer 1", "Mixer 2"],
                                     trackingMode: .selectOne, target: self,
                                     action: #selector(mixerPlaneChanged(_:)))
        seg.selectedSegment = 0
        mixerSegmented = seg
        header.addArrangedSubview(seg)
        let info = NSButton(title: "ⓘ", target: self,
                            action: #selector(mixerInfoClicked(_:)))
        info.bezelStyle = .circular
        info.font = .systemFont(ofSize: 11)
        info.translatesAutoresizingMaskIntoConstraints = false
        info.widthAnchor.constraint(equalToConstant: 22).isActive = true
        info.heightAnchor.constraint(equalToConstant: 22).isActive = true
        header.addArrangedSubview(info)
        let open = NSButton(title: "Open Mixer Window", target: self,
                            action: #selector(mixerWindowClicked(_:)))
        mixerOpenButton = open
        header.addArrangedSubview(open)
        stack.addArrangedSubview(header)

        // the bank in a horizontal scroll (the strips never shrink)
        let bank = MixerBankView(rowTitles: Self.mixerRows.map { $0.label })
        mixerBank = bank
        mixerStrips = bank.strips
        for (row, _) in Self.mixerRows.enumerated() {
            let strip = bank.strips[row]
            strip.fader.onValue = { [weak self] db in self?.mixerFaderChanged(row: row, db: db) }
            strip.pan.onValue = { [weak self] byte in self?.mixerPanChanged(row: row, byte: byte) }
            strip.muteButton.onToggle = { [weak self] on in self?.mixerMuteChanged(row: row, on: on) }
            strip.soloButton.onToggle = { [weak self] on in self?.mixerSoloChanged(row: row, on: on) }
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = bank
        scroll.translatesAutoresizingMaskIntoConstraints = false
        // the width = the PANE's body, not this sub-stack (the sub-stack
        // hugs its subviews — pinning to it is a mutually-exclusive cycle
        // that crashed the settings build). The pin must run AFTER the
        // caller adds this stack to the body — hence the deferred tick.
        DispatchQueue.main.async { [weak self, weak stack, weak scroll] in
            guard let self, let stack, let scroll, let body = stack.superview else { return }
            stack.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
            scroll.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        scroll.heightAnchor.constraint(equalToConstant: MixerBankView.height + 4).isActive = true
        mixerBankScroll = scroll
        stack.addArrangedSubview(scroll)
        stack.addArrangedSubview(gap(2))

        // the one visible hint; the long note lives behind the info button
        stack.addArrangedSubview(SettingsHelpText.label(
            "Select an output's source as Mixer 1 or Mixer 2 (Outputs ▸\n" +
            "Routing & hardware trim) to hear that mix."))

        // the placeholder while the strips live in the mixer window
        let away = NSTextField(labelWithString:
            "The mixer is open in its own window — close it to return the strips here.")
        away.font = .systemFont(ofSize: 12)
        away.textColor = .secondaryLabelColor
        away.isHidden = true
        mixerAwayNote = away
        stack.addArrangedSubview(away)
    }

    @objc private func mixerPlaneChanged(_ sender: NSSegmentedControl) {
        setMixerPlane(sender.selectedSegment)
    }

    /// The implementation notes behind the info button.
    @objc private func mixerInfoClicked(_ sender: NSButton) {
        showInfoPopover(Self.mixerTechNote, from: sender)
    }

    private static let mixerTechNote = """
        Each mixer mixes all inputs + the stereo playback bus. Route an output
        pair's source to “Mixer 1”/“Mixer 2” (Outputs ▸ Routing & hardware
        trim) to hear that mix.

        Verified on the registers (11/8): the channel gains live in the unit's
        mixer blocks — one per stereo side (Mixer 1 = blocks 0/1, Mixer 2 =
        blocks 2/3); slots 0-11 = the inputs, the stereo playback spans the
        side blocks. Fader range −48…+6 dB. The factory ships Mixer 1's
        inputs at −48 dB and Mixer 2's at −26 dB — which is why Mixer 2's
        inputs “were always on”. Pan = the L/R gain balance. The hardware has
        no mute/solo register: M and S are applied by the app (a muted row's
        gains sit at −48 dB while the fader/pan remember the level; the flags
        survive relaunches).

        Gestures: drag a fader or a pan; ⌘+click = reset to 0 dB / center;
        the scroll wheel nudges. Direct mode only (no Apogee daemon).
        """

    /// The shared mixer selection: both segmented controls (Settings + the
    /// window) and the window's title reflect it; switching edits which mix
    /// is shown — never the routing.
    private func setMixerPlane(_ plane: Int) {
        mixerPlane = plane
        mixerSegmented?.selectedSegment = plane
        mixerWindowSegmented?.selectedSegment = plane
        mixerWindow?.title = "Hardware Mixers — Mixer \(plane + 1)"
        refreshMixers()
    }


    /// The resizable mixer window: the SAME bank view re-parented here (one
    /// live instance, no state to sync), with its own header carrying the
    /// shared Mixer 1 / Mixer 2 selector and the info button.
    @objc private func mixerWindowClicked(_ sender: NSButton) {
        guard let scroll = mixerBankScroll, let bank = mixerBank else { return }
        if mixerWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 320),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable],
                             backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            // THEME: the same flat charcoal as the settings pane, so the
            // strips sit on one continuous surface in either host.
            w.appearance = NSAppearance(named: .darkAqua)
            w.backgroundColor = GGTheme.background
            w.minSize = NSSize(width: 560, height: 300)
            w.delegate = self
            mixerWindow = w

            // the window's header: the shared selector + the info button
            let header = NSStackView()
            header.orientation = .horizontal
            header.spacing = 8
            header.alignment = .centerY
            header.translatesAutoresizingMaskIntoConstraints = false
            let seg = NSSegmentedControl(labels: ["Mixer 1", "Mixer 2"],
                                         trackingMode: .selectOne, target: self,
                                         action: #selector(mixerPlaneChanged(_:)))
            seg.selectedSegment = mixerPlane
            mixerWindowSegmented = seg
            header.addArrangedSubview(seg)
            let info = NSButton(title: "ⓘ", target: self,
                                action: #selector(mixerInfoClicked(_:)))
            info.bezelStyle = .circular
            info.font = .systemFont(ofSize: 11)
            header.addArrangedSubview(info)
            let content = NSView()
            content.addSubview(header)
            let sv = NSScrollView()
            sv.hasVerticalScroller = false
            sv.hasHorizontalScroller = true
            sv.autohidesScrollers = true
            sv.drawsBackground = false
            sv.documentView = bank
            sv.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(sv)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
                header.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
                sv.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                sv.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                sv.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
                sv.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
            w.contentView = content
        }
        guard let w = mixerWindow else { return }
        if bank.window !== w {
            // re-parent: the settings' scroll loses the bank, the window's
            // scroll gains it (the documentView setter moves the view)
            if let content = w.contentView,
               let sv = content.subviews.first(where: { $0 is NSScrollView }) as? NSScrollView {
                sv.documentView = bank
            }
            scroll.isHidden = true
            mixerAwayNote?.isHidden = false
            mixerOpenButton?.title = "Show Mixer Window"
        }
        setMixerPlane(mixerPlane)   // the selector + the title + a refresh
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }


    /// The row's gains from its fader + pan: PAN = the L/R balance —
    /// the pan byte 0…128 (64 = center) attenuates the opposite side in
    /// dB (64 dB of travel = silent at the hard sides).
    private static func mixerGains(faderDB: Double, panByte: Int) -> (l: UInt8, r: UInt8) {
        let offset = panByte - 64
        let lDB = faderDB - Double(max(0, offset))
        let rDB = faderDB - Double(max(0, -offset))
        let l = UInt8(max(0, min(54, Int(lDB.rounded()) + 48)))
        let r = UInt8(max(0, min(54, Int(rDB.rounded()) + 48)))
        return (l, r)
    }

    private func mixerFaderChanged(row: Int, db: Double) {
        guard !mixerSuppress else { return }
        let plane = mixerPlane
        // a suppressed row's gains stay at −48 — the fader move just
        // updates the remembered level, applied on unmute/unsolo
        guard !mixerRowSuppressed(plane, row) else { return }
        let panByte = mixerStrips[row].panByte
        let gains = Self.mixerGains(faderDB: db, panByte: panByte)
        for ch in Self.mixerRows[row].channels {
            writeMixerGains?(plane, Int(ch), gains.l, gains.r)
        }
    }

    private func mixerPanChanged(row: Int, byte: Int) {
        guard !mixerSuppress else { return }
        let plane = mixerPlane
        guard !mixerRowSuppressed(plane, row) else { return }
        let db = mixerStrips[row].faderDB
        let gains = Self.mixerGains(faderDB: db, panByte: byte)
        for ch in Self.mixerRows[row].channels {
            writeMixerGains?(plane, Int(ch), gains.l, gains.r)
        }
    }

    /// Copy the live read-backs into the strips; no device → everything
    /// disabled. Suppressed (muted/soloed-out) rows read −48 from the
    /// hardware — the strips keep the user's positions instead, with the
    /// M/S buttons showing the state. The fader displays the louder side;
    /// the pan derives from the L/R difference.
    private func refreshMixers() {
        guard !mixerStrips.isEmpty else { return }
        guard window?.isVisible == true || mixerWindow?.isVisible == true else { return }
        mixerSuppress = true
        defer { mixerSuppress = false }
        let plane = mixerPlane
        let cells = readMixer?(plane)
        for (row, def) in Self.mixerRows.enumerated() {
            let strip = mixerStrips[row]
            strip.setMute(mixFlag("mute", plane, row))
            strip.setSolo(mixFlag("solo", plane, row))
            let suppressed = mixerRowSuppressed(plane, row)
            guard let r = cells?.first(where: { $0.ch == Int(def.channels[0]) }),
                  r.present else {
                strip.faderEnabled = false
                continue
            }
            strip.faderEnabled = true
            guard !suppressed else { continue }   // keep the remembered positions
            let l = min(54, max(0, r.lFader))
            let rr = min(54, max(0, r.rFader))
            strip.setFader(Double(max(l, rr) - 48))
            strip.setPan(max(0, min(128, 64 + (rr - l))))
        }
    }

    // --- Hardware output routing (11.7): the 0x53 register — the APOGEE
    // ORIGINAL source list: 0=Playback 1-2, 1=PB 3-4, 2=PB 5-6, 3=PB 7-8,
    // 4=Mixer 1, 5=Mixer 2. (11/8 ear status: byte 5 audible with music +
    // inputs; byte 4 read silent in one test — under re-verification with
    // fader-gating; the mixer planes = wValue 0/1 per the touchscreen diff.)
    static let routingSources = ["Playback 1-2", "Playback 3-4", "Playback 5-6",
                                 "Playback 7-8", "Mixer 1", "Mixer 2"]
    var readHwoutRouting: (() -> [Int?])?
    var writeHwoutRouting: ((Int, Int) -> Void)?
    // --- Routing & hardware trim — ONE table, one row per destination.
    // MAPPING (re-corrected Nov 9 2026 against live listening tests — the
    // Nov 8 table was one pair off): the DAC strips' numbering starts AT
    // Main Out — hwoutN feeds jack N−1. Main Out = Out 1-2 (hwout2/3; its
    // LEVEL rides the hwout0 monitor fader), Out 3-4 = hwout4/5, Out 5-6 =
    // hwout6/7. The tree exposes no strips beyond hwout7 and the hwout1
    // "HP" monitor strip carries gain, not trim — so the headphone jack
    // has NO hardware trim (its row shows a dash). The three trim rows
    // plus the all-four routing slots (0…3) stand.
    private static let outputRows: [(label: String, secondary: String,
                                     slot: Int?, pair: Int?)] = [
        ("Main Out", "Out 1–2", 0, 0),
        ("Out 3–4", "", 1, 1),
        ("Out 5–6", "", 2, 2),
        ("Headphones", "Out 7–8", 3, nil),
    ]

    /// Fixed row geometry so every destination's controls share columns.
    private static let outputNameWidth: CGFloat = 140
    private static let outputJackWidth: CGFloat = 56
    private static let outputSourceWidth: CGFloat = 150

    private var routingPopups: [NSPopUpButton] = []
    /// The 0x53 slot each popup drives, parallel to `routingPopups` —
    /// one per destination row (Main, Out 3-4, Out 5-6, Headphones).
    private var routingPopupSlots: [Int] = []
    private var routingSuppress = false
    private var lastRoutingValues: [Int?] = []

    private var lineOutPopups: [NSPopUpButton] = []
    private var lineOutSuppress = false

    private var hwoutTrimSliders: [NSSlider] = []
    private var hwoutTrimDashes: [NSTextField] = []
    private var hwoutTrimReadouts: [NSTextField] = []
    private var hwoutTrimSuppress = false

    /// The Outputs page: ONE destination table — the routing source and
    /// the hardware trim share each row where the destination has them —
    /// then the six independent reference levels in a 2 × 3 grid. The
    /// register / connector-map / persistence notes live behind the ⓘ
    /// buttons; only one short task line per section stays visible.
    private func buildQuartetLevels(_ stack: NSStackView) {
        // --- Routing & hardware trim
        stack.addArrangedSubview(sectionHeader(
            "Routing & hardware trim", info: #selector(outputsInfoClicked(_:))))

        var pinned: [NSView] = []

        // the shared column captions (the widths mirror the row cells)
        let head = NSStackView()
        head.orientation = .horizontal
        head.spacing = 12
        head.alignment = .centerY
        head.translatesAutoresizingMaskIntoConstraints = false
        let outputCaption = columnCaption("Output")
        let sourceCaption = columnCaption("Source")
        let trimCaption = columnCaption("Hardware trim")
        head.addArrangedSubview(outputCaption)
        head.addArrangedSubview(sourceCaption)
        head.addArrangedSubview(trimCaption)
        pinned.append(head)
        stack.addArrangedSubview(head)
        NSLayoutConstraint.activate([
            outputCaption.widthAnchor.constraint(equalToConstant:
                Self.outputNameWidth + 6 + Self.outputJackWidth),
            sourceCaption.widthAnchor.constraint(
                equalToConstant: Self.outputSourceWidth),
        ])

        // one subtle rule under the captions — a table, not cards
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        pinned.append(rule)
        stack.addArrangedSubview(rule)

        for row in Self.outputRows {
            // the destination: the jack identity leads; the gray secondary
            // only carries the jack pair where the label doesn't already
            // say it (Main Out, Headphones)
            let primary = NSTextField(labelWithString: row.label)
            primary.font = .systemFont(ofSize: 13)
            primary.lineBreakMode = .byTruncatingTail
            primary.setContentCompressionResistancePriority(
                NSLayoutConstraint.Priority(751), for: .horizontal)
            primary.translatesAutoresizingMaskIntoConstraints = false
            let secondary = NSTextField(labelWithString: row.secondary)
            secondary.font = .systemFont(ofSize: 11)
            secondary.textColor = .secondaryLabelColor
            secondary.lineBreakMode = .byTruncatingTail
            secondary.setContentCompressionResistancePriority(
                NSLayoutConstraint.Priority(751), for: .horizontal)
            secondary.translatesAutoresizingMaskIntoConstraints = false
            let nameCell = NSStackView(views: [primary, secondary])
            nameCell.orientation = .horizontal
            nameCell.spacing = 6
            nameCell.alignment = .firstBaseline
            nameCell.translatesAutoresizingMaskIntoConstraints = false

            // the source popup (or a dash where no routing slot exists)
            let source: NSView
            if let slot = row.slot {
                let p = NSPopUpButton()
                p.translatesAutoresizingMaskIntoConstraints = false
                for (v, name) in Self.routingSources.enumerated() {
                    p.addItem(withTitle: name)
                    p.lastItem?.representedObject = v
                }
                p.action = #selector(routingChanged(_:))
                p.target = self
                routingPopups.append(p)
                routingPopupSlots.append(slot)
                source = p
            } else {
                let dash = NSTextField(labelWithString: "—")
                dash.font = .systemFont(ofSize: 13)
                dash.textColor = .tertiaryLabelColor
                dash.translatesAutoresizingMaskIntoConstraints = false
                source = dash
            }

            // the trim cell: slider + readout while a value is known, a
            // dash while it isn't (never a handle at a made-up position)
            let trimCell: NSView
            if row.pair != nil {
                let slider = HwoutTrimSlider(value: 0, minValue: -10, maxValue: 0,
                                             target: self,
                                             action: #selector(hwoutTrimChanged(_:)))
                slider.tag = 3700 + row.pair!
                slider.translatesAutoresizingMaskIntoConstraints = false
                slider.isHidden = true   // unknown until the first read
                slider.setContentHuggingPriority(
                    NSLayoutConstraint.Priority(1), for: .horizontal)
                slider.widthAnchor.constraint(
                    greaterThanOrEqualToConstant: 140).isActive = true
                let dash = NSTextField(labelWithString: "—")
                dash.font = .systemFont(ofSize: 13)
                dash.textColor = .tertiaryLabelColor
                dash.translatesAutoresizingMaskIntoConstraints = false
                let readout = NSTextField(labelWithString: "—")
                readout.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
                readout.alignment = .right
                readout.translatesAutoresizingMaskIntoConstraints = false
                readout.widthAnchor.constraint(equalToConstant: 60).isActive = true
                let cell = NSStackView(views: [slider, dash, readout])
                cell.orientation = .horizontal
                cell.spacing = 8
                cell.alignment = .centerY
                cell.translatesAutoresizingMaskIntoConstraints = false
                cell.setContentHuggingPriority(
                    NSLayoutConstraint.Priority(1), for: .horizontal)
                hwoutTrimSliders.append(slider)
                hwoutTrimDashes.append(dash)
                hwoutTrimReadouts.append(readout)
                trimCell = cell
            } else {
                let dash = NSTextField(labelWithString: "—")
                dash.font = .systemFont(ofSize: 13)
                dash.textColor = .tertiaryLabelColor
                dash.translatesAutoresizingMaskIntoConstraints = false
                trimCell = dash
            }

            let wrap = NSStackView(views: [nameCell, source, trimCell])
            wrap.orientation = .horizontal
            wrap.spacing = 12
            wrap.alignment = .centerY
            wrap.translatesAutoresizingMaskIntoConstraints = false
            // every destination row carries a 24 pt control, so the row
            // pitch stays even even where a column reads "—"
            wrap.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
            pinned.append(wrap)
            stack.addArrangedSubview(wrap)

            NSLayoutConstraint.activate([
                primary.widthAnchor.constraint(
                    equalToConstant: Self.outputNameWidth),
                secondary.widthAnchor.constraint(
                    equalToConstant: Self.outputJackWidth),
                nameCell.widthAnchor.constraint(equalToConstant:
                    Self.outputNameWidth + 6 + Self.outputJackWidth),
                source.widthAnchor.constraint(
                    equalToConstant: Self.outputSourceWidth),
            ])
        }

        // the one visible task line; the long notes live behind the ⓘ
        stack.addArrangedSubview(SettingsHelpText.label(
            "Source chooses what each output plays; trim attenuates the pair in hardware — it affects every app."))

        // --- Reference levels: six independent line outputs, 2 × 3 grid
        if let last = stack.arrangedSubviews.last {
            stack.setCustomSpacing(SettingsLayout.sectionSpacing, after: last)
        }
        stack.addArrangedSubview(sectionHeader(
            "Reference levels", info: #selector(refLevelInfoClicked(_:))))
        var leftCells: [NSView] = []
        var rightCells: [NSView] = []
        for i in 0..<6 {
            // the reference-level popup for one hardware line output (the
            // same analogRefLevel enum as the inputs: 2 = +4 dBu, 3 = −10 dBV).
            // Jacks 1…6 = the hwout2…7 strips (the strip behind jack N is
            // hwoutN+1); the headphone jack (Out 7-8) has no ref level —
            // its level rides the hwout1 "HP" monitor fader.
            let label = NSTextField(labelWithString: "Out \(1 + i)")
            label.font = .systemFont(ofSize: 13)
            label.setContentCompressionResistancePriority(
                NSLayoutConstraint.Priority(751), for: .horizontal)
            label.translatesAutoresizingMaskIntoConstraints = false
            if i < 2 { label.toolTip = "Main Out — the Out 1–2 pair" }
            let p = NSPopUpButton()
            p.translatesAutoresizingMaskIntoConstraints = false
            p.addItem(withTitle: "+4 dBu")
            p.addItem(withTitle: "−10 dBV")
            p.item(at: 0)?.representedObject = 2
            p.lastItem?.representedObject = 3
            p.action = #selector(lineOutLevelChanged(_:))
            p.target = self
            p.tag = 3600 + i
            lineOutPopups.append(p)
            let cell = NSStackView(views: [label, p])
            cell.orientation = .horizontal
            cell.spacing = 8
            cell.alignment = .centerY
            cell.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                label.widthAnchor.constraint(equalToConstant: 56),
                p.widthAnchor.constraint(equalToConstant: 110),
            ])
            if i % 2 == 0 {
                leftCells.append(cell)
            } else {
                rightCells.append(cell)
            }
        }
        let left = NSStackView(views: leftCells)
        left.orientation = .vertical
        left.spacing = 10
        left.alignment = .leading
        left.translatesAutoresizingMaskIntoConstraints = false
        let right = NSStackView(views: rightCells)
        right.orientation = .vertical
        right.spacing = 10
        right.alignment = .leading
        right.translatesAutoresizingMaskIntoConstraints = false
        let refGrid = NSStackView(views: [left, right])
        refGrid.orientation = .horizontal
        refGrid.distribution = .fillEqually
        refGrid.spacing = 16
        refGrid.translatesAutoresizingMaskIntoConstraints = false
        pinned.append(refGrid)
        stack.addArrangedSubview(refGrid)

        stack.addArrangedSubview(SettingsHelpText.label(
            "Set each line output's reference level independently — pairs are not linked."))

        // The table + grid pin to the PANE body (not this hugging
        // sub-stack — pinning to it is a mutually-exclusive cycle that
        // crashed the settings build). The pin must run AFTER the caller
        // adds this stack to the body — hence the deferred tick.
        DispatchQueue.main.async { [weak stack] in
            guard let stack, let body = stack.superview else { return }
            for v in pinned {
                v.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
            }
        }
    }

    /// Slider that ⌘+click snaps to 0 dB (unity) instead of jumping to the
    /// click position — the reset gesture for the hardware trims.
    final class HwoutTrimSlider: NSSlider {
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                doubleValue = 0
                if let target, let action {
                    NSApp.sendAction(action, to: target, from: self)
                }
                return
            }
            super.mouseDown(with: event)
        }
    }

    @objc private func hwoutTrimChanged(_ sender: NSSlider) {
        let pair = sender.tag - 3700
        guard !hwoutTrimSuppress, (0...2).contains(pair) else { return }
        let db = min(GainDomain.hardwareTrimMax, max(GainDomain.hardwareTrimMin,
            (sender.doubleValue * 2).rounded() / 2))   // 0.5 dB steps, clamped
        sender.doubleValue = db
        hwoutTrimReadouts[pair].stringValue = String(format: "%.1f dB", db)
        writeHwoutTrim?(pair, db)
        QBLog.log(String(format: "settings: hardware trim pair %d → %.1f dB", pair, db))
    }

    @objc private func lineOutLevelChanged(_ sender: NSPopUpButton) {
        guard !lineOutSuppress,
              let i = lineOutPopups.firstIndex(of: sender),
              let v = sender.selectedItem?.representedObject as? Int else { return }
        writeLineOutLevel?(i, v)
        QBLog.log("settings: line out \(i + 1) level → \(v == 3 ? "−10 dBV" : "+4 dBu")")
    }

    /// A routing source picked — both strips of the pair (the HP = one).
    /// The popup's row maps to its 0x53 slot through `routingPopupSlots`
    /// (the analog-5/6 row has no popup at all).
    @objc private func routingChanged(_ sender: NSPopUpButton) {
        guard !routingSuppress,
              let i = routingPopups.firstIndex(of: sender),
              routingPopupSlots.indices.contains(i),
              let v = sender.selectedItem?.representedObject as? Int else { return }
        writeHwoutRouting?(routingPopupSlots[i], v)
        QBLog.log("settings: routing slot \(routingPopupSlots[i]) → \(Self.routingSources[v])")
    }

    /// One refresh for the whole Outputs page: the routing selections,
    /// the trim values and the reference levels. `connected` gates EVERY
    /// control uniformly — when the device is out of reach the page keeps
    /// showing (disabled) last-known values, and a trim with no readable
    /// value shows a dash with NO slider handle, so an unknown setting
    /// never looks like a chosen position.
    private func refreshOutputs(connected: Bool) {
        guard !lineOutPopups.isEmpty, !hwoutTrimSliders.isEmpty,
              !routingPopups.isEmpty else { return }

        // routing selections (slots 0-3; the popup list skips the rows
        // without a verified slot)
        routingSuppress = true
        let routingRead = readHwoutRouting?() ?? []
        for (i, popup) in routingPopups.enumerated() {
            let slot = routingPopupSlots[i]
            let v = slot < routingRead.count ? routingRead[slot] : nil
            let last = slot < lastRoutingValues.count ? lastRoutingValues[slot] : nil
            popup.isEnabled = connected && v != nil
            if v != last, let v, (0..<Self.routingSources.count).contains(v) {
                popup.selectItem(at: v)   // stable values — don't touch the popup
            }
        }
        lastRoutingValues = routingRead
        routingSuppress = false

        // hardware trims (pairs 0…2 = the trim rows in order; the
        // Headphones row has no trim register and keeps its dash)
        hwoutTrimSuppress = true
        let trims = readHwoutTrims?() ?? []
        for pair in 0...2 {
            let i = pair
            let slider = hwoutTrimSliders[i]
            let dash = hwoutTrimDashes[i]
            let readout = hwoutTrimReadouts[i]
            let db = i < trims.count ? trims[i].trim : nil
            guard let db else {
                slider.isEnabled = false
                slider.isHidden = true
                dash.isHidden = false
                readout.isHidden = true
                continue
            }
            // tree values outside the hard range can't be shown — the
            // slider clamps them (the next change writes the clamp back)
            let shown = min(GainDomain.hardwareTrimMax, max(GainDomain.hardwareTrimMin, db))
            dash.isHidden = true
            slider.isHidden = false
            slider.isEnabled = connected
            slider.doubleValue = shown
            readout.isHidden = false
            readout.stringValue = String(format: "%.1f dB", shown)
        }
        hwoutTrimSuppress = false

        // reference levels (six independent line outputs)
        lineOutSuppress = true
        let levels = readLineOutLevels?() ?? []
        for i in 0..<6 {
            let popup = lineOutPopups[i]
            if connected, i < levels.count, let v = levels[i].refLevel {
                popup.isEnabled = true
                popup.selectItem(at: v == 3 ? 1 : 0)
            } else {
                popup.isEnabled = false   // the selection stays last-known
            }
        }
        lineOutSuppress = false
    }

    // MARK: Outputs page help

    /// A section heading with an ⓘ button (the long notes live behind it).
    private func sectionHeader(_ title: String, info: Selector) -> NSStackView {
        let h = NSStackView()
        h.orientation = .horizontal
        h.spacing = 6
        h.alignment = .centerY
        h.translatesAutoresizingMaskIntoConstraints = false
        h.addArrangedSubview(SettingsSection.label(title))
        let b = NSButton(title: "ⓘ", target: self, action: info)
        b.bezelStyle = .circular
        b.font = .systemFont(ofSize: 11)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 22).isActive = true
        b.heightAnchor.constraint(equalToConstant: 22).isActive = true
        h.addArrangedSubview(b)
        return h
    }

    /// A small secondary column caption for the outputs table.
    private func columnCaption(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11, weight: .medium)
        l.textColor = .secondaryLabelColor
        l.translatesAutoresizingMaskIntoConstraints = false
        return l
    }

    /// The ⓘ popover: a read-only scrolling text view with the note.
    private func showInfoPopover(_ note: String, from sender: NSButton) {
        let pop = NSPopover()
        pop.behavior = .transient
        let vc = NSViewController()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 260))
        text.isEditable = false
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.string = note
        text.font = .systemFont(ofSize: 11)
        text.textColor = .labelColor
        let sv = NSScrollView()
        sv.documentView = text
        sv.hasVerticalScroller = true
        sv.frame = NSRect(x: 0, y: 0, width: 400, height: 260)
        vc.view = sv
        pop.contentViewController = vc
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
    }

    @objc private func outputsInfoClicked(_ sender: NSButton) {
        showInfoPopover(Self.outputsTechNote, from: sender)
    }

    @objc private func refLevelInfoClicked(_ sender: NSButton) {
        showInfoPopover(Self.refLevelTechNote, from: sender)
    }

    /// The implementation notes behind the routing/trim ⓘ button.
    private static let outputsTechNote = """
        WHAT THE CONTROLS WRITE

        Source — the DAC's per-pair source register (0x53), one byte per
        pair slot: 0 = Main Out (Out 1-2), 1 = Out 3-4, 2 = Out 5-6,
        3 = Headphones. Values 0-3 = the USB playback pairs, 4/5 = the
        hardware mixers. Written straight to the unit (its flash keeps
        it); ear-verified 11/8 (byte 5 audible with music + inputs;
        byte 4 read silent in one test — under re-verification with the
        fader-gating). The app remembers the choice and re-pushes it
        whenever the direct session opens. Keep the headphones on a
        Playback pair for normal listening — the monitor mix carries the
        inputs OPEN and nothing gates them.

        Hardware trim — the firmware strips' trim register (0x18,
        |dB|×10), applied at the DAC, downstream of everything macOS
        sends, so it affects every app. A write goes to BOTH strips of
        the pair so they track together; a read shows the left strip's
        value (a pair trimmed apart on the touchscreen shows the left
        one until touched). Range −10…0 dB, attenuation only.
        ⌘+click a slider to reset it to 0 dB. Values survive power
        cycles and are re-pushed from the saved settings on every
        reconnect.

        CONNECTOR MAP (re-corrected Nov 9 against live listening tests —
        the Nov 8 map was one pair off; ear tests then showed the Out 3-4
        trim changing Main Out, Out 5-6 changing jacks 3-4 and Headphones
        changing jacks 5-6)

        The DAC strips' numbering starts AT Main Out — the strip behind
        jack N is hwout(N+1), so the strips pair up as:

            Main Out             = jack Out 1-2 (level = hwout0 monitor
                                   fader, trim = hwout2/3)
            Out 3-4              = strips hwout4/5
            Out 5-6              = strips hwout6/7
            Headphones (Out 7-8) = NO trim — the jack's level rides the
                                   hwout1 "HP" monitor fader (the tree
                                   exposes no strips beyond hwout7)

        The headphone jack plays the Out 7-8 pair, so all FOUR
        destinations have a routing slot (0-3) — the headphone slot's
        default source = Playback 7-8. This page uses the jack
        identities throughout; the unit's own strip names ("Analog Out
        1…6", renamable in Settings ▸ Quartet ▸ Channel Names) are what
        the touchscreen shows.
        """

    /// The implementation notes behind the reference-level ⓘ button.
    private static let refLevelTechNote = """
        Each DAC strip carries its own reference level — the same
        analogRefLevel setting the touchscreen's output page drives
        (hwout2…7 = jacks 1…6, Main Out included: 2 = +4 dBu,
        3 = −10 dBV, the same enum as the input levels). The six strips
        stay independent: pairs are NOT linked, so the two halves of a
        jack pair may differ. The headphone jack (Out 7-8) has no ref
        level — its level rides the hwout1 "HP" monitor fader.

        Reads come from the glue tree while Apogee's daemon is up,
        otherwise straight from the registers; the values live in the
        unit itself.
        """

    /// Page-level hardware refresh: status line, availability notice and
    /// the four hardware-backed sections (one consistent rule: hardware
    /// editing is enabled only while the device is reachable — the
    /// disconnected page keeps the last-known values readable).
    private func refreshQuartet() {
        guard hardwareNotice != nil else { return }
        // 11.7: the reconnect loop fires refreshes every ~5 s — the sections
        // must not churn while the window is hidden (or mid-interaction!)
        guard window?.isVisible == true else { return }
        let connected = readDeviceProps?() != nil
        quartetStatusField.stringValue = connected
            ? "Apogee Quartet · Connected" : "Apogee Quartet · Not connected"
        hardwareNotice.isHidden = connected
        refreshTouchscreen()
        refreshPads()
        rebuildNames()
        refreshOutputs(connected: connected)
    }

    // MARK: - Processing (audio engine + Auto Gain + plug-ins)

    private var blockPopup: NSPopUpButton!
    private var blockActiveField: NSTextField!
    private var devBufPopup: NSPopUpButton!
    private var devBufField: NSTextField!
    private var rateField: NSTextField!
    private var gainTargetPopup: NSPopUpButton!
    private var gainDurationPopup: NSPopUpButton!
    private var assistTargetPopup: NSPopUpButton!
    private var assistDurationPopup: NSPopUpButton!
    private var assistTolerancePopup: NSPopUpButton!
    private var insertCheck: NSButton!
    private var bypassCheck: NSButton!
    private var audioSuppress = false
    private var gainSuppress = false
    private var pluginSuppress = false

    /// Classic HAL buffer sizes, snapped from the driver's 15…4096 range.
    private let deviceBufferChoices: [UInt32] = [32, 64, 128, 256, 512, 1024, 2048, 4096]

    private func buildProcessing(into body: NSStackView) {
        // AUDIO ENGINE — two genuinely different buffers (verified in
        // InsertServer): the plug-in engine's own IO slice vs. the
        // Quartet's CoreAudio device buffer.
        SettingsSection.add(to: body, "Audio engine")
        blockPopup = NSPopUpButton()
        blockPopup.translatesAutoresizingMaskIntoConstraints = false
        for choice in InsertServer.bufferChoices {
            blockPopup.addItem(withTitle: "\(choice.frames) frames")
            blockPopup.lastItem?.representedObject = choice.frames
        }
        blockPopup.action = #selector(blockSizeChanged(_:))
        blockPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Processing block size",
                                                  control: blockPopup))
        body.addArrangedSubview(SettingsHelpText.label(
            "The block size Quartet Buddy's plug-in engine renders in — larger\n" +
            "blocks add buffer duration (16 frames ≈ 0.3 ms at 48 kHz); this is a\n" +
            "buffer size, not measured round-trip latency. Changing it restarts\nthe engine."))
        blockActiveField = SettingsHelpText.label("")
        body.addArrangedSubview(blockActiveField)

        // DEVICE BUFFER — the Quartet's own IO buffer size. The glue
        // tree's `preferredBufferSize` is a dead preference (verified:
        // never reaches the HAL even across a replug), so this writes the
        // CoreAudio property directly — the same knob the DAW buffer
        // panels work through. The insert restarts after a change.
        devBufPopup = NSPopUpButton()
        devBufPopup.translatesAutoresizingMaskIntoConstraints = false
        for frames in deviceBufferChoices {
            devBufPopup.addItem(withTitle: "\(frames) frames")
            devBufPopup.lastItem?.representedObject = frames
        }
        devBufPopup.action = #selector(deviceBufferChanged(_:))
        devBufPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Device buffer size",
                                                  control: devBufPopup))
        body.addArrangedSubview(SettingsHelpText.label(
            "Buffer size requested from the Quartet's audio driver — the device's\n" +
            "own IO buffer, independent of the processing block. Core Audio\n" +
            "reconfigures the device after a change (a brief audio hiccup)."))
        devBufField = SettingsHelpText.label("")
        body.addArrangedSubview(devBufField)

        rateField = NSTextField(labelWithString: "")
        rateField.font = .systemFont(ofSize: 13)
        rateField.translatesAutoresizingMaskIntoConstraints = false
        body.addArrangedSubview(LabeledSettingRow("Sample rate", control: rateField,
                                                  controlWidth: 110))

        // AUTO GAIN — one configuration for both per-input and Auto Gain
        // All; applies to the NEXT operation.
        SettingsSection.add(to: body, "Auto Gain")
        gainTargetPopup = NSPopUpButton()
        gainTargetPopup.translatesAutoresizingMaskIntoConstraints = false
        for v in AutoGainEngine.targetOptions {
            gainTargetPopup.addItem(withTitle: String(format: "%.0f dBFS", v))
            gainTargetPopup.lastItem?.representedObject = NSNumber(value: v)
        }
        gainTargetPopup.action = #selector(gainTargetChanged(_:))
        gainTargetPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Target peak", control: gainTargetPopup))

        gainDurationPopup = NSPopUpButton()
        gainDurationPopup.translatesAutoresizingMaskIntoConstraints = false
        for v in AutoGainEngine.listenOptions {
            gainDurationPopup.addItem(withTitle: String(format: "%.0f s", v))
            gainDurationPopup.lastItem?.representedObject = NSNumber(value: v)
        }
        gainDurationPopup.action = #selector(gainDurationChanged(_:))
        gainDurationPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Measurement duration",
                                                  control: gainDurationPopup))
        body.addArrangedSubview(SettingsHelpText.label(
            "Used for individual inputs and Auto Gain All. Changes apply to\nthe next measurement — a run in flight keeps its own settings."))

        // GAIN ASSISTANCE (DIGITAL 1–8) — measurement-and-guidance for the
        // external preamps. The assistant compares a captured peak with
        // these numbers; these are proposed defaults, not standards.
        assistTargetPopup = NSPopUpButton()
        assistTargetPopup.translatesAutoresizingMaskIntoConstraints = false
        for v in AdatGainEngine.targetOptions {
            assistTargetPopup.addItem(withTitle: String(format: "%.0f dBFS", v))
            assistTargetPopup.lastItem?.representedObject = NSNumber(value: v)
        }
        assistTargetPopup.action = #selector(assistTargetChanged(_:))
        assistTargetPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Target peak", control: assistTargetPopup))

        assistDurationPopup = NSPopUpButton()
        assistDurationPopup.translatesAutoresizingMaskIntoConstraints = false
        for v in AdatGainEngine.durationOptions {
            assistDurationPopup.addItem(withTitle: String(format: "%.0f s", v))
            assistDurationPopup.lastItem?.representedObject = NSNumber(value: v)
        }
        assistDurationPopup.action = #selector(assistDurationChanged(_:))
        assistDurationPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Measurement duration",
                                                  control: assistDurationPopup))

        assistTolerancePopup = NSPopUpButton()
        assistTolerancePopup.translatesAutoresizingMaskIntoConstraints = false
        for v in AdatGainEngine.toleranceOptions {
            assistTolerancePopup.addItem(withTitle: String(format: "±%.0f dB", v))
            assistTolerancePopup.lastItem?.representedObject = NSNumber(value: v)
        }
        assistTolerancePopup.action = #selector(assistToleranceChanged(_:))
        assistTolerancePopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Acceptable range",
                                                  control: assistTolerancePopup))
        body.addArrangedSubview(SettingsHelpText.label(
            "Used by the Gain Assistant (Inputs ▸ Optical 1–8). Changes\napply to the next measurement — a running measurement keeps\nits own settings."))

        // PLUG-INS
        SettingsSection.add(to: body, "Plug-ins")
        insertCheck = NSButton(checkboxWithTitle: "Enable plug-in processing",
                               target: self, action: #selector(insertToggled(_:)))
        body.addArrangedSubview(insertCheck)
        body.addArrangedSubview(SettingsHelpText.label(
            "Runs Quartet Buddy's plug-in engine: it taps routed audio and hosts\nyour AU plug-ins. Turning it off stops the engine and unloads the\nplug-ins — routing and per-pair settings are preserved."))
        bypassCheck = NSButton(checkboxWithTitle: "Bypass all plug-ins",
                               target: self, action: #selector(bypassToggled(_:)))
        body.addArrangedSubview(bypassCheck)
        body.addArrangedSubview(SettingsHelpText.label(
            "Temporarily bypasses the effect of every plug-in without stopping\nthe engine. The control window has the same toggle."))
    }

    private func rebuildProcessing() {
        guard blockPopup != nil else { return }
        audioSuppress = true
        gainSuppress = true
        pluginSuppress = true
        defer { audioSuppress = false; gainSuppress = false; pluginSuppress = false }

        // Processing block size — what the engine is configured for.
        let current = InsertServer.savedBufferFrames()
        blockPopup.selectItem(
            at: InsertServer.bufferChoices.firstIndex { $0.frames == current } ?? 0)
        if InsertServer.shared.running {
            blockActiveField.stringValue =
                "Active: \(current) frames while the plug-in engine runs."
        } else {
            blockActiveField.stringValue =
                "Engine stopped — \(current) frames will be used when it starts."
        }

        // Device buffer — live value from Core Audio (the CONFIRMED active
        // value, not just what was requested); the readout carries the
        // buffer duration at the live rate.
        if let frames = InsertServer.deviceBufferFrames() {
            let idx = deviceBufferChoices.enumerated().min {
                abs(Int($0.element) - Int(frames)) < abs(Int($1.element) - Int(frames))
            }
            devBufPopup.selectItem(at: idx?.offset ?? 0)
            let rate = InsertServer.deviceSampleRate() ?? 48000
            let ms = Double(frames) / rate * 1000
            devBufField.stringValue = String(format: "Active: %d frames ≈ %.1f ms buffer duration",
                                             frames, ms)
            devBufPopup.isEnabled = true
        } else {
            devBufPopup.isEnabled = false
            devBufField.stringValue = "Quartet not connected"
        }

        let liveRate = InsertServer.shared.currentRate()
        let khz = liveRate / 1000
        rateField.stringValue =
            "\(khz == khz.rounded() ? "\(Int(khz))" : String(format: "%.1f", khz)) kHz"

        for item in gainTargetPopup.itemArray
        where (item.representedObject as? NSNumber)?.doubleValue == AutoGainEngine.targetDBFS {
            gainTargetPopup.select(item); break
        }
        for item in gainDurationPopup.itemArray
        where (item.representedObject as? NSNumber)?.doubleValue == AutoGainEngine.listenSeconds {
            gainDurationPopup.select(item); break
        }

        // Gain Assistance (ADAT) — the persisted departure
        for item in assistTargetPopup.itemArray
        where (item.representedObject as? NSNumber)?.doubleValue == AdatGainEngine.targetDBFS {
            assistTargetPopup.select(item); break
        }
        for item in assistDurationPopup.itemArray
        where (item.representedObject as? NSNumber)?.doubleValue == AdatGainEngine.durationSeconds {
            assistDurationPopup.select(item); break
        }
        for item in assistTolerancePopup.itemArray
        where (item.representedObject as? NSNumber)?.doubleValue == AdatGainEngine.toleranceDB {
            assistTolerancePopup.select(item); break
        }

        insertCheck.state = InsertServer.shared.running ? .on : .off
        bypassCheck.isEnabled = InsertServer.shared.running
        bypassCheck.state = InsertServer.shared.bypassAll ? .on : .off
    }

    /// A processing block pick: persists and restarts the insert with the
    /// new IO slice (InsertServer.setBufferFrames is the only writer of
    /// `insertBufferFrames`).
    @objc private func blockSizeChanged(_ sender: NSPopUpButton) {
        guard !audioSuppress, let frames = sender.selectedItem?.representedObject as? Int else { return }
        InsertServer.shared.setBufferFrames(frames)
        rebuildProcessing()
    }

    /// A device-buffer pick: write straight into Core Audio, then restart
    /// the insert (its aggregate was built against the old buffer).
    /// Persist the last REQUESTED size for a friendly restore read; the
    /// readout switches to the CONFIRMED value once the HAL settles.
    @objc private func deviceBufferChanged(_ sender: NSPopUpButton) {
        guard !audioSuppress,
              let frames = sender.selectedItem?.representedObject as? UInt32 else { return }
        let live = InsertServer.deviceBufferFrames()
        QBLog.log("settings: device buffer \(live.map(String.init) ?? "?") → \(frames)")
        guard InsertServer.setDeviceBufferFrames(frames) else {
            QBLog.log("settings: device buffer write rejected by Core Audio")
            return rebuildProcessing()
        }
        if InsertServer.shared.running {
            // re-close the tap/aggregate against the reconfigured stream;
            // the refresh after it re-reads the live device buffer
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                InsertServer.shared.setBufferFrames(InsertServer.savedBufferFrames())
                self?.rebuildProcessing()
            }
        }
        rebuildProcessing()
    }

    /// A change persists immediately and applies to the NEXT operation.
    @objc private func gainTargetChanged(_ sender: NSPopUpButton) {
        guard !gainSuppress,
              let v = sender.selectedItem?.representedObject as? NSNumber else { return }
        AutoGainEngine.targetDBFS = v.doubleValue
        QuartetControlController.shared.refresh()
    }

    @objc private func gainDurationChanged(_ sender: NSPopUpButton) {
        guard !gainSuppress,
              let v = sender.selectedItem?.representedObject as? NSNumber else { return }
        AutoGainEngine.listenSeconds = v.doubleValue
        QuartetControlController.shared.refresh()
    }

    // Gain Assistance (ADAT) — persist and apply to the NEXT measurement.
    @objc private func assistTargetChanged(_ sender: NSPopUpButton) {
        guard !gainSuppress,
              let v = sender.selectedItem?.representedObject as? NSNumber else { return }
        AdatGainEngine.targetDBFS = v.doubleValue
        QuartetControlController.shared.refresh()
    }
    @objc private func assistDurationChanged(_ sender: NSPopUpButton) {
        guard !gainSuppress,
              let v = sender.selectedItem?.representedObject as? NSNumber else { return }
        AdatGainEngine.durationSeconds = v.doubleValue
        QuartetControlController.shared.refresh()
    }
    @objc private func assistToleranceChanged(_ sender: NSPopUpButton) {
        guard !gainSuppress,
              let v = sender.selectedItem?.representedObject as? NSNumber else { return }
        AdatGainEngine.toleranceDB = v.doubleValue
        QuartetControlController.shared.refresh()
    }

    @objc private func insertToggled(_ sender: NSButton) {
        guard !pluginSuppress else { return }
        let on = sender.state == .on
        UserDefaults.standard.set(on, forKey: UserDefaultsKeys.insertEnabled)
        InsertServer.shared.setRunning(on)
        rebuildProcessing()
    }

    @objc private func bypassToggled(_ sender: NSButton) {
        guard !pluginSuppress else { return }
        InsertServer.shared.setBypassAll(sender.state == .on)
    }

    // MARK: - Talkback

    private var sourcePopup: NSPopUpButton!
    private var channelPopup: NSPopUpButton!
    private var behaviorPopup: NSPopUpButton!
    private var midiStatusField: NSTextField!
    private var midiLearnButton: NSButton!
    private var midiClearButton: NSButton!
    private var midiCancelButton: NSButton!
    private var sourceSuppress = false
    private var midiSuppress = false

    private func buildTalkback(into body: NSStackView) {
        // SOURCE
        SettingsSection.add(to: body, "Source")
        sourcePopup = NSPopUpButton()
        sourcePopup.translatesAutoresizingMaskIntoConstraints = false
        sourcePopup.target = self
        sourcePopup.action = #selector(talkbackSourceChanged(_:))
        body.addArrangedSubview(LabeledSettingRow("Input device", control: sourcePopup))
        channelPopup = NSPopUpButton()
        channelPopup.translatesAutoresizingMaskIntoConstraints = false
        channelPopup.target = self
        channelPopup.action = #selector(talkbackChannelChanged(_:))
        body.addArrangedSubview(LabeledSettingRow("Input channel", control: channelPopup))
        body.addArrangedSubview(SettingsHelpText.label(
            "Who the talkback listens to. Analog 1 is the device's first input,\n" +
            "Optical 1–8 are the optical/ADAT inputs — the same source Apogee\n" +
            "Control 2's Talkback pane writes."))

        // ACTIVATION
        SettingsSection.add(to: body, "Activation")
        behaviorPopup = NSPopUpButton()
        behaviorPopup.addItems(withTitles: ["Toggle", "Hold to talk"])
        behaviorPopup.action = #selector(behaviorChanged(_:))
        behaviorPopup.target = self
        body.addArrangedSubview(LabeledSettingRow("Behavior", control: behaviorPopup,
                                                  controlWidth: 140))
        body.addArrangedSubview(SettingsHelpText.label(
            "How the talkback trigger switches talkback: press toggles it on/off,\n" +
            "or hold to keep it open while pressed. Applies to the MIDI trigger and\n" +
            "the Talkback button/shortcut in the control panel and menu."))
        body.addArrangedSubview(SettingsHelpText.label(
            "The keyboard shortcuts “Hold to talk” / “Toggle talkback” act\n" +
            "momentary or toggling individually and ignore this setting."))

        // MIDI
        SettingsSection.add(to: body, "MIDI")
        let midiRow = NSStackView()
        midiRow.orientation = .horizontal
        midiRow.spacing = 10
        midiRow.alignment = .centerY
        midiRow.translatesAutoresizingMaskIntoConstraints = false
        midiStatusField = NSTextField(labelWithString: "Not assigned")
        midiStatusField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        midiStatusField.textColor = .secondaryLabelColor
        midiStatusField.translatesAutoresizingMaskIntoConstraints = false
        midiRow.addArrangedSubview(midiStatusField)
        midiLearnButton = NSButton(title: "Learn…", target: self, action: #selector(midiLearn(_:)))
        midiLearnButton.translatesAutoresizingMaskIntoConstraints = false
        midiRow.addArrangedSubview(midiLearnButton)
        midiClearButton = NSButton(title: "Clear", target: self, action: #selector(midiClear(_:)))
        midiClearButton.translatesAutoresizingMaskIntoConstraints = false
        midiRow.addArrangedSubview(midiClearButton)
        midiCancelButton = NSButton(title: "Cancel", target: self,
                                    action: #selector(midiCancel(_:)))
        midiCancelButton.translatesAutoresizingMaskIntoConstraints = false
        midiCancelButton.isHidden = true
        midiRow.addArrangedSubview(midiCancelButton)
        body.addArrangedSubview(LabeledSettingRow("Trigger", control: midiRow))
        body.addArrangedSubview(SettingsHelpText.label(
            "A MIDI note or control change on the Quartet's MIDI port that\noperates talkback."))
    }

    /// Copy the tree's talkback subtree into the source/channel popups.
    private func refreshTalkbackSource() {
        guard sourcePopup != nil else { return }
        sourceSuppress = true
        defer { sourceSuppress = false }
        guard let desc = readTalkback?(), !desc.sources.isEmpty else {
            sourcePopup.removeAllItems()
            sourcePopup.addItem(withTitle: "No sources")
            sourcePopup.isEnabled = false
            channelPopup.removeAllItems()
            channelPopup.addItem(withTitle: "—")
            channelPopup.isEnabled = false
            return
        }
        sourcePopup.isEnabled = true
        sourcePopup.removeAllItems()
        for (device, _) in desc.sources { sourcePopup.addItem(withTitle: device) }
        let target = desc.sources.first(where: { $0.device == desc.selectedDevice })
        if let target { sourcePopup.selectItem(withTitle: target.device) }
        rebuildChannelPopup(for: desc.selectedDevice, channels: target?.channels ?? 1,
                            selectedChannel: desc.selectedChannel)
    }

    private func rebuildChannelPopup(for device: String, channels: Int, selectedChannel: Int) {
        channelPopup.isEnabled = channels > 1
        channelPopup.removeAllItems()
        for c in 0..<max(1, channels) {
            channelPopup.addItem(withTitle: Self.channelTitle(inDevice: device, index: c))
        }
        channelPopup.lastItem?.representedObject = max(0, channels - 1)
        if selectedChannel < max(1, channels) {
            channelPopup.selectItem(at: selectedChannel)
        }
    }

    /// The Quartet's inputs in the app-wide naming (the control window's
    /// banks): 4 analog + 8 optical — "Analog 1…4", then "Optical 1…8".
    /// Any other device keeps its generic "Ch N".
    private static func channelTitle(inDevice device: String, index: Int) -> String {
        guard device == "Quartet" else { return "Ch \(index + 1)" }
        return index < 4 ? "Analog \(index + 1)" : "Optical \(index - 3)"
    }

    @objc private func talkbackSourceChanged(_ sender: NSPopUpButton) {
        guard !sourceSuppress,
              let device = sender.titleOfSelectedItem else { return }
        // A new device resets to its first input channel; the selected
        // device's channel count comes from the last description.
        let channels = readTalkback?()?
            .sources.first(where: { $0.device == device })?.channels ?? 1
        rebuildChannelPopup(for: device, channels: channels, selectedChannel: 0)
        writeTalkbackSource?(device, 0)
    }

    @objc private func talkbackChannelChanged(_ sender: NSPopUpButton) {
        guard !sourceSuppress,
              let device = sourcePopup.titleOfSelectedItem else { return }
        writeTalkbackSource?(device, sender.indexOfSelectedItem)
    }

    /// The MIDI row + behavior popup reflect current state: learning →
    /// "Press a MIDI control…" with Cancel; no trigger → Clear disabled.
    private func rebuildTalkback() {
        guard midiStatusField != nil, behaviorPopup != nil else { return }
        midiSuppress = true
        defer { midiSuppress = false }
        behaviorPopup.selectItem(
            at: UserDefaults.standard.bool(forKey: UserDefaultsKeys.talkbackMomentary) ? 1 : 0)
        if isMidiLearning?() == true {
            midiStatusField.stringValue = "Press a MIDI control…"
            midiLearnButton.isHidden = true
            midiClearButton.isHidden = true
            midiCancelButton.isHidden = false
            return
        }
        midiLearnButton.isHidden = false
        midiClearButton.isHidden = false
        midiCancelButton.isHidden = true
        if let data = UserDefaults.standard.data(forKey: UserDefaultsKeys.midiTrigger),
           let t = try? JSONDecoder().decode(MidiWatcher.Trigger.self, from: data) {
            midiStatusField.stringValue =
                "\(t.kind == .note ? "Note" : "CC") \(t.number) · Ch \(t.channel + 1)"
            midiClearButton.isEnabled = true
        } else {
            midiStatusField.stringValue = "Not assigned"
            midiClearButton.isEnabled = false   // nothing to clear
        }
    }

    @objc private func behaviorChanged(_ sender: NSPopUpButton) {
        guard !midiSuppress else { return }
        let momentary = sender.indexOfSelectedItem == 1
        UserDefaults.standard.set(momentary, forKey: UserDefaultsKeys.talkbackMomentary)
        NotificationCenter.default.post(name: .init("qb.momentaryChanged"), object: nil)
        QBLog.log("settings: talkback behavior = \(momentary ? "hold to talk" : "toggle")")
    }

    @objc private func midiLearn(_ sender: NSButton) {
        onMidiLearn?()
        rebuildTalkback()
    }

    @objc private func midiClear(_ sender: NSButton) {
        onMidiClear?()
        rebuildTalkback()
    }

    @objc private func midiCancel(_ sender: NSButton) {
        onMidiCancel?()
        rebuildTalkback()
    }

    // MARK: - About

    private func buildAbout(into body: NSStackView) {
        let name = NSTextField(labelWithString: "Quartet Buddy")
        name.font = .systemFont(ofSize: 16, weight: .semibold)
        body.addArrangedSubview(name)
        let info = Bundle.main.infoDictionary
        let ver = info?["CFBundleShortVersionString"] as? String ?? "0.2"
        let build = info?["CFBundleVersion"] as? String ?? "2"
        body.addArrangedSubview(SettingsHelpText.label("Version \(ver) (\(build))"))
        body.addArrangedSubview(SettingsHelpText.label(
            "Menubar companion for the Apogee Quartet — monitoring, talkback,\n" +
            "routing, AU plug-ins and Auto Gain, driven through ApogeeGlue.\n"))
        body.addArrangedSubview(SettingsHelpText.label("MIT License — see LICENSE"))
    }

    // MARK: - actions & helpers

    /// Login item — mirrored with the menubar toggle: the `launchAtLogin`
    /// key is written on success so both entrances own the same state,
    /// and a failure reverts the checkbox to the real registration state.
    @objc private func loginChanged(_ sender: NSButton) {
        let want = sender.state == .on
        let service = SMAppService.mainApp
        do {
            if want {
                try service.register()
            } else {
                try service.unregister()
            }
            UserDefaults.standard.set(want, forKey: UserDefaultsKeys.launchAtLogin)
            QBLog.log("settings: login item \(want ? "registered" : "unregistered")")
        } catch {
            QBLog.log("settings: login item error — \(error.localizedDescription)")
            sender.state = service.status == .enabled ? .on : .off
        }
    }

    /// Knob scroll-direction preference — GainKnob reads the default
    /// live, so no restart/rebuild is needed.
    @objc private func scrollDirectionChanged(_ sender: NSPopUpButton) {
        let inverted = sender.indexOfSelectedItem == 1
        UserDefaults.standard.set(inverted, forKey: Self.invertScrollKey)
        QBLog.log("settings: knob scroll \(inverted ? "inverted" : "standard")")
    }

    @objc private func openLog(_ sender: NSButton) {
        NSWorkspace.shared.open(QBLog.url)
    }

    func windowWillClose(_ notification: Notification) {
        // the mixer window closed → the strips return to the Settings page
        if let w = mixerWindow, notification.object as? NSWindow === w,
           let bank = mixerBank, bank.window === w {
            if let scroll = mixerBankScroll {
                scroll.documentView = bank
                scroll.isHidden = false
            }
            mixerAwayNote?.isHidden = true
            mixerOpenButton?.title = "Open Mixer Window"
        }
    }
}

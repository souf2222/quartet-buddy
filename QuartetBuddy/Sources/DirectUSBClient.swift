import Foundation
import IOUSBHost
import IOKit.hid
import IOKit

/// Direct USB control of the Quartet — no ApogeeGlue daemon required (11.6).
///
/// Uses the public IOUSBHost framework (the modern app-level USB API):
/// vendor requests on the control endpoint, per the decoded command table
/// (docs/standalone-plan.md — verified by the live identify blink):
///
///   bRequest 0x33  hwout gain, 1 B = |dB|, wIndex = output channel 0-3
///   bRequest 0x35  mute, 1 B (1 = on, 0 = off), wIndex = channel
///   bRequest 0xB6  identify (front-panel blink), 1 B (1 = on, 0 = off)
///   bRequest 0x29  state poll (IN), 7-byte response
///
/// bmRequestType: 0x40 = OUT|vendor|device, 0xC0 = IN|vendor|device.
///
/// Notes from the reverse-engineering battle (see the plan doc):
/// * the device has no USB Serial Number registry property — the serial
///   comes from the vendor protocol itself,
/// * the NS_REFINED_FOR_SWIFT members surface as the `__`-prefixed variants,
/// * the request's data buffer needs length ≥ wLength,
/// * if ApogeeGlue is running it holds the device exclusively — the init
///   fails with "Another client likely has exclusive access".
final class DirectUSBClient {

    /// Mutable session state is confined to `queue`. Public properties are
    /// read-only synchronized snapshots, so callers never race a String write
    /// or observe a half-open/half-closed device.
    private var _lastError = ""
    private var _device: IOUSBHostDevice?
    private var _opened = false
    private var _dead = false
    private var _healthy = false
    private let queue = DispatchQueue(label: "quartetbuddy.directusb")

    private func onQueue<T>(_ body: () -> T) -> T {
        queue.sync { body() }
    }

    /// The last error, for the UI/logging.
    var lastError: String { onQueue { _lastError } }

    /// The device session, created in open().
    /// True while a direct session owns the device (the app's offline mode).
    var hasSession: Bool { onQueue { _device != nil } }

    var opened: Bool { onQueue { _opened } }

    /// Nov 26 THE POWER-ON STALE HANDLE: a session opened while the Quartet
    /// is still BOOTING (it enumerates seconds before its firmware is up)
    /// dies the moment the device finishes — every later transfer fails with
    /// "Unable to send device request." while the device NEVER leaves the
    /// bus (no presence event → the close-on-arrival logic never runs; the
    /// Nov 26 log: opened +0 s, dead +14 s, 19 failed writes until relaunch).
    /// The client classifies that failure and fires this ONCE per session;
    /// the AppDelegate closes + reopens on it (the reopen's mirror re-read
    /// re-pins the macOS slider to the card's REAL level).
    private var _onSessionDead: (() -> Void)?
    var onSessionDead: (() -> Void)? {
        get { onQueue { _onSessionDead } }
        set { onQueue { _onSessionDead = newValue } }
    }
    /// True after a death-classified failure fired on THIS session (a fresh
    /// open() resets it). The AppDelegate's sync chain checks it so the
    /// mirror's retry steps never fight the recovery step for the schedule.
    var dead: Bool { onQueue { _dead } }
    /// TRUTHFUL AVAILABILITY (Nov 26): a session that is merely OPEN says
    /// nothing — during the power-on boot window the handle opens fine and
    /// then every transfer fails. healthy flips true on the FIRST successful
    /// transfer and false on a death-classified failure. The menubar icon,
    /// the menu state line and the control window's connected state all gate
    /// on this, so the app only claims "connected" when the card answers.
    var healthy: Bool { onQueue { _healthy } }

    /// EVERY control transfer and all mutable session state funnel through
    /// this serial queue. `withDevice` snapshots and uses the device inside
    /// the same queue, so close()/destroy cannot race an in-flight __send.
    /// Sync dispatch gives every caller the actual transfer result.
    private func sendSync(_ dev: IOUSBHostDevice, _ req: IOUSBDeviceRequest,
                          data: NSMutableData, timeout: Double) throws {
        do {
            try dev.__send(req, data: data, bytesTransferred: nil, completionTimeout: timeout)
            _healthy = true   // the card actually answered — it is usable
        } catch {
            noteDead(error as NSError)   // a dead handle announces itself here
            throw error
        }
    }

    /// Execute a complete device operation on the one ownership queue. The
    /// fallback is returned when no session exists; the body never touches
    /// session state outside this queue.
    private func withDevice<T>(_ fallback: T, _ body: (IOUSBHostDevice) -> T) -> T {
        onQueue {
            guard let dev = _device else { return fallback }
            return body(dev)
        }
    }

    /// True when an error means THIS handle is dead (the device finished
    /// booting under us / another client took the interfaces over) — as
    /// opposed to a mere busy/timeout. The dead handle's text is stable:
    /// "Unable to send device request." (Nov 26 log). A few detach-worded
    /// variants ride along for the other stale-handle flavors.
    private func classifiesDeadSession(_ error: NSError) -> Bool {
        let s = error.localizedDescription.lowercased()
        return s.contains("unable to send device request")
            || s.contains("device detached")
            || s.contains("not attached")
            || s.contains("no connection")
            || s.contains("exclusive access")
    }

    /// Fire onSessionDead once per session (reads swallow their errors and
    /// return nil, writes log theirs — BOTH call this so the recovery sees
    /// the death through whichever path touched the handle first).
    private func noteDead(_ error: NSError) {
        _healthy = false
        guard classifiesDeadSession(error), !_dead else { return }
        _dead = true
        QBLog.log("directUSB: session DEAD (\(error.localizedDescription)) — recovery requested")
        DispatchQueue.main.async { [weak self] in self?.onSessionDead?() }
    }

    // MARK: - open / close

    /// Find the Quartet and open a session. Returns false (and logs) when
    /// the device is absent, or the open is refused/already-held.
    @discardableResult
    func open() -> Bool {
        onQueue {
            closeOnQueue()
            _dead = false        // a fresh session re-arms the death detector
            _healthy = false     // …and is UNPROVEN until its first transfer lands
            guard let dict = IOServiceMatching("IOUSBHostDevice") else { return false }
            var iterator: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, dict, &iterator)
            guard kr == KERN_SUCCESS else { return false }
            defer { IOObjectRelease(iterator) }

            var found: io_service_t = 0
            repeat {
                let s = IOIteratorNext(iterator)
                if s == 0 { break }
                var name = ""
                var prop: Unmanaged<CFMutableDictionary>?
                if IORegistryEntryCreateCFProperties(s, &prop, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                   let props = prop?.takeRetainedValue() as? [String: Any] {
                    name = props["USB Product Name"] as? String ?? ""
                }
                if name == "Quartet" { found = s; break }
                IOObjectRelease(s)
            } while true
            guard found != 0 else {
                _lastError = "Quartet not present"
                return false
            }
            defer { IOObjectRelease(found) }

            do {
                _device = try IOUSBHostDevice(__ioService: found, options: [], queue: queue)
            } catch {
                _lastError = "IOUSBHostDevice: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
            _opened = true
            QBLog.log("directUSB: session open")
            return true
        }
    }

    private func closeOnQueue() {
        _device?.destroy()
        _device = nil
        _opened = false
        _healthy = false
    }

    func close() {
        onQueue { closeOnQueue() }
    }

    /// Nov 26 THE WEDGE SELF-HEAL. The card's control plane can go
    /// permanently unresponsive — "Unable to send device request." for
    /// EVERY client (the 11:34 independent probe proved it with the app
    /// fully quit; only a manual power cycle used to clear it). This asks
    /// the system to reset + re-enumerate the USB device from software:
    /// "Terminate the device and attempt to reenumerate it" — the current
    /// object dies, a NEW IOUSBHostDevice appears, the presence monitor
    /// sees the terminate/match pair and the app's sync chain reopens
    /// fresh. Audio drops for the re-enum's few seconds, so the callers
    /// fire it only in the boot-phase wedge (or explicitly from the menu).
    @discardableResult
    func resetDevice() -> Bool {
        onQueue {
            guard let dev = _device else {
                QBLog.log("directUSB: device RESET skipped — no session")
                return false
            }
            QBLog.log("directUSB: device RESET requested — the card will re-enumerate (audio drops briefly)")
            do { try dev.reset(); return true }
            catch {
                QBLog.log("directUSB: device RESET failed: \(error.localizedDescription)")
                return false
            }
        }
    }

    // MARK: - commands

    /// The front-panel identify blink. The daemon sends the on/off pair
    /// ~6 s apart; we mirror that so the blink terminates.
    @discardableResult
    func identify(on: Bool) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = 0xB6
            req.wLength = 1
            let d = NSMutableData(bytes: [on ? UInt8(1) : UInt8(0)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "identify: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// An output's gain in whole dB (negative = attenuation), 1 byte = |dB|.
    @discardableResult
    func setGain(channel: UInt16, minusDB: Int) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = 0x33
            req.wIndex = channel
            req.wLength = 1
            let clamped = Swift.max(0, Swift.min(255, abs(minusDB)))
            let d = NSMutableData(bytes: [UInt8(clamped)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "gain: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// An output's mute.
    @discardableResult
    func setMute(channel: UInt16, on: Bool) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = 0x35
            req.wIndex = channel
            req.wLength = 1
            let d = NSMutableData(bytes: [on ? UInt8(1) : UInt8(0)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "mute: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The active preamp register for an app input mode: Mic uses 0x34 and
    /// Instrument uses 0x3e. Line modes do not have a preamp gain register.
    static func gainRegister(forAppMode app: Int) -> UInt8? {
        InputMode(rawValue: app)?.gainRegister
    }

    /// Clamp before converting to Int: finite but enormous values must not
    /// trap, and NaN/infinity must be rejected rather than guessed.
    static func gainByte(for db: Double) -> UInt8? {
        guard db.isFinite else { return nil }
        let clamped = min(max(db, 0), 75)
        return UInt8(clamped.rounded())
    }

    /// An input's preamp gain, using the register for the ACTIVE mode.
    /// `appMode` is required: line and unknown modes cannot silently target
    /// Mic. The preamp range is 0…75 dB UP, so the byte is |dB|.
    @discardableResult
    func setInputGain(input: UInt16, db: Double, appMode: InputMode) -> Bool {
        withDevice(false) { dev in
            guard let bRequest = appMode.gainRegister,
                  let byte = Self.gainByte(for: db) else { return false }
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = bRequest
            req.wValue = 0
            req.wIndex = input
            req.wLength = 1
            let d = NSMutableData(bytes: [byte], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "input gain: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The app's input-mode enum (1=Mic 2=+4dBu 3=−10dBV 4=Instrument) →
    /// the device's 0x16 TYPE byte. COMPLETE, touchscreen-verified 11/7
    /// across three hardware switches: 0=+4dBu, 1=−10dBV, 2=Mic, 3=Instrument.
    static func deviceByte(forAppMode app: Int) -> UInt8? {
        InputMode(rawValue: app)?.deviceByte
    }
    static func appMode(forDeviceByte b: UInt8) -> InputMode? {
        InputMode.fromDeviceByte(b)
    }

    // MARK: HID event watcher — the encoder + touchscreen are a HID device
    // inside the Quartet; macOS PUSHES their input reports the instant
    // something moves. We don't decode them: any report = "something
    // changed" → the poll sweep fires immediately. Zero-CPU, zero-latency.

    private var hidManager: IOHIDManager?

    /// Subscribe to the Quartet's HID reports (the shared HID access —
    /// no conflict with the vendor session or CoreAudio).
    func startHIDWatcher(onChange: @escaping () -> Void) {
        guard hidManager == nil else { return }
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        // the string-literal keys (the HID's CFString keys — the Swift
        // overlay doesn't export the kIOHID* constants on this SDK)
        let match: [String: Any] = ["VendorID": 0x0C60,
                                    "ProductID": 0x14]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        // the closure boxed as an NSMutableArray holding one item (the
        // Swift closures aren't AnyObject; the box sidesteps the cast)
        let box = NSMutableArray(object: onChange)
        let ctx = Unmanaged.passRetained(box)
        IOHIDManagerRegisterInputReportCallback(
            mgr,
            { ctx, _, _, reportType, reportID, report, reportLen in
                guard let ctx else { return }
                // (ctx, result, sender, type, reportID, report*, reportLength)
                let box = Unmanaged<NSMutableArray>.fromOpaque(ctx).takeUnretainedValue()
                // 11.7 decode session: the report's bytes → the log (the
                // encoder/touch event format); the callback fires too
                // the report = UnsafeMutablePointer<UInt8>, the len = CFIndex
                let bytes = (0..<min(Int(reportLen), 12)).map {
                    String(format: "%02x", report[$0])
                }.joined(separator: " ")
                QBLog.log("hid: type=\(reportType.rawValue) id=\(reportID) len=\(reportLen) [\(bytes)]")
                if let cb = box.firstObject as? () -> Void { cb() }
            },
            ctx.toOpaque())
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if r == kIOReturnSuccess {
            hidManager = mgr
            QBLog.log("directUSB: HID watcher live (the device pushes its events)")
        } else {
            ctx.release()
            QBLog.log("directUSB: HID watcher failed \(r)")
        }
    }

    /// A raw 1-byte register write with a non-zero wValue — the monitor
    /// MATRIX's addressing (wValue = input, wIndex = output) needs it.
    @discardableResult
    func setRawByteValue(_ reg: UInt8, wValue: UInt16, index: UInt16, byte: UInt8) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = reg
            req.wValue = wValue
            req.wIndex = index
            req.wLength = 1
            let d = NSMutableData(bytes: [byte], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "raw \(reg): \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// A raw 1-byte register write — the general form of every decoded
    /// register (bRequest, wIndex, one byte). Used by the pad enum, the
    /// routing register and any future single-byte setting.
    @discardableResult
    func setRawByte(_ reg: UInt8, index: UInt16, byte: UInt8) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = reg
            req.wValue = 0
            req.wIndex = index
            req.wLength = 1
            let d = NSMutableData(bytes: [byte], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "raw \(reg): \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The per-input BOOL flags — sweep-VERIFIED 11/7: softLimit = 0x11
    /// (default ON), polarityInvert Ø = 0x13, phantom = 0x15. wIndex = input.
    @discardableResult
    func setInputFlag(_ reg: UInt8, input: UInt16, on: Bool) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = reg
            req.wValue = 0
            req.wIndex = input
            req.wLength = 1
            let d = NSMutableData(bytes: [on ? UInt8(1) : UInt8(0)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "input flag \(reg): \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// An input's TYPE — bRequest 0x16, wIndex = the input, 1 byte.
    /// COMPLETE enum, touchscreen-verified 11/7: 0=+4dBu, 1=−10dBV,
    /// 2=Mic, 3=Instrument. (0x36 is writable but NOT the type — parked.)
    @discardableResult
    func setInputType(input: UInt16, raw: UInt8) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = 0x16
            req.wValue = 0
            req.wIndex = input
            req.wLength = 1
            let d = NSMutableData(bytes: [raw], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "input type: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The read-back for an input property (bmReq 0xC0, 1-byte response;
    /// wValue = 0, wIndex = the input — verified 11/7 with 0x34/0x36).
    func readInput(input: UInt16, bRequest: UInt8) -> UInt8? {
        withDevice(nil) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0xC0
            req.bRequest = bRequest
            req.wValue = 0
            req.wIndex = input
            req.wLength = 1
            let d = NSMutableData(data: Data(repeating: 0, count: 1))
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return (d as Data).first
            } catch {
                noteDead(error as NSError)
                _lastError = "input read: \(error.localizedDescription)"
                return nil
            }
        }
    }

    /// The read-back for a matrix cell (bmReq 0xC0, 1-byte response;
    /// wValue = the input, wIndex = the output).
    func readCell(wValue input: UInt16, index: UInt16, bRequest: UInt8) -> UInt8? {
        withDevice(nil) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0xC0
            req.bRequest = bRequest
            req.wValue = input
            req.wIndex = index
            req.wLength = 1
            let d = NSMutableData(data: Data(repeating: 0, count: 1))
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return (d as Data).first
            } catch {
                noteDead(error as NSError)
                _lastError = "cell read: \(error.localizedDescription)"
                return nil
            }
        }
    }

    /// The read-back for a multi-byte block (bmReq 0xC0; wIndex = the
    /// block selector) — the 0x10 mixer snapshot blocks (28 bytes).
    func readBlock(index: UInt16, bRequest: UInt8, length: Int) -> [UInt8]? {
        withDevice(nil) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0xC0
            req.bRequest = bRequest
            req.wValue = 0
            req.wIndex = index
            req.wLength = UInt16(length)
            let d = NSMutableData(data: Data(repeating: 0, count: length))
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return (d as Data).map { $0 }
            } catch {
                noteDead(error as NSError)
                _lastError = "block read: \(error.localizedDescription)"
                return nil
            }
        }
    }

    /// The write for a multi-byte block (bmReq 0x40; wIndex = the block
    /// selector) — the 0x10 mixer snapshot blocks (28 bytes).
    @discardableResult
    func writeBlock(index: UInt16, bRequest: UInt8, bytes: [UInt8]) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = bRequest
            req.wValue = 0
            req.wIndex = index
            req.wLength = UInt16(bytes.count)
            let d = NSMutableData(bytes: bytes, length: bytes.count)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "block write: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The monitor-output flags — sweep-VERIFIED 11/7 (the daemon's own
    /// writes): dim = bRequest 0x40, sum = 0x46, wIndex = the output
    /// (0 = Main, 1 = HP), wValue = 0, 1 byte 0/1. (The old 0x4E/0x4F-at-
    /// register-0x0C guesses were wrong; 0x4E/0x4F are the mixer's
    /// solo/mute, 0x4C/0x4D the fader/pan.)
    @discardableResult
    func setOutputFlag(_ reg: UInt8, output: UInt16, on: Bool) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = reg
            req.wValue = 0
            req.wIndex = output
            req.wLength = 1
            let d = NSMutableData(bytes: [on ? UInt8(1) : UInt8(0)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "output flag: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

    /// The mixer channel fader — sweep-VERIFIED: 0x4C, wIndex = the channel
    /// (0…12, 14 = master), value = clamp(dB + 48, 0…54).
    /// The MIXER PLANE = wValue (0 = Mixer 1, 1 = Mixer 2 — ear/back-verified
    /// with the distinguishing-write probe: the planes read back separately).
    @discardableResult
    func setMixerVolume(mixer: UInt16, channel: UInt16, db: Double) -> Bool {
        let clamped = Swift.max(0, Swift.min(54, Int(db.rounded()) + 48))
        return setRawByteValue(0x4C, wValue: mixer, index: channel, byte: UInt8(clamped))
    }

    @discardableResult
    func setMixerVolume(channel: UInt16, db: Double) -> Bool {
        setMixerVolume(mixer: 0, channel: channel, db: db)
    }

    /// The mixer channel MUTE — sweep-VERIFIED: 0x4F, wIndex = the channel
    /// (0…12, 14 = the master), 1 byte 0/1. The plane = wValue (see the
    /// fader).
    @discardableResult
    func setMixerMute(mixer: UInt16, channel: UInt16, mute: Bool) -> Bool {
        setRawByteValue(0x4F, wValue: mixer, index: channel, byte: mute ? 1 : 0)
    }

    @discardableResult
    func setMixerMute(channel: UInt16, mute: Bool) -> Bool {
        setMixerMute(mixer: 0, channel: channel, mute: mute)
    }

    /// The analog-output TRIM — sweep-VERIFIED: 0x18, wIndex = out−2
    /// (hwout2…7 → 0…5), value = |dB| × 10, attenuation-only (0…240).
    @discardableResult
    func setOutputTrim(output: UInt16, db: Double) -> Bool {
        withDevice(false) { dev in
            var req = IOUSBDeviceRequest()
            req.bmRequestType = 0x40
            req.bRequest = 0x18
            req.wValue = 0
            req.wIndex = output
            req.wLength = 1
            let atten = Swift.max(0, Swift.min(240, Int((-db * 10).rounded())))
            let d = NSMutableData(bytes: [UInt8(atten)], length: 1)
            do {
                try sendSync(dev, req, data: d, timeout: 0.5)
                return true
            } catch {
                _lastError = "output trim: \(error.localizedDescription)"
                QBLog.log("directUSB: \(_lastError)")
                return false
            }
        }
    }

}

import Foundation

/// Client connection to ApogeeGlue (see docs/protocol-notes.md).
final class GlueClient: NSObject, StreamDelegate {

    enum State {
        case disconnected
        case connecting
        case connected
    }

    struct SetPropertyEvent {
        var id: [UInt8]
        var tag: UInt8
        var value: Data
    }

    var onState: ((State) -> Void)?
    var onTree: (([String: Any]) -> Void)?          // parsed setEntireTree
    var onSetProperty: ((SetPropertyEvent) -> Void)?

    /// Guards the one-time tree request per connection (hasSpaceAvailable
    /// fires repeatedly while the socket is idle).
    private var treeRequested = false

    private var inputStream: InputStream?
    private var outputStream: OutputStream?
    private var inBuffer = Data()
    private(set) var state: State = .disconnected

    // Thread ownership: ALL transport state, stream references, buffers, and
    // socket I/O are owned by the main thread. Connection methods marshal to
    // main, stream delegates are scheduled on main (and re-marshal defensively),
    // and send(_:) synchronously marshals from other threads so its Boolean
    // result describes the actual write rather than a queued intent.
    // INVARIANT: no thread that the main thread waits on may call send(_:).
    // A main → foreign-thread sync wait combined with send's foreign → main
    // sync wait would deadlock; callers must use asynchronous main dispatch
    // for that dependency instead.

    // MARK: connection

    func connect() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.setState(.connecting)
            for port in GlueProtocol.candidatePorts {
                if let (inp, out) = self.openSocket(port: port) {
                    self.inputStream = inp
                    self.outputStream = out
                    inp.delegate = self
                    out.delegate = self
                    inp.schedule(in: .main, forMode: .default)
                    out.schedule(in: .main, forMode: .default)
                    inp.open()
                    out.open()
                    self.treeRequested = false
                    // Do NOT claim .connected yet: Stream.getStreamsToHost
                    // hands back streams even when the port is refused — the
                    // failure only surfaces later (the streams error out, or
                    // the hello write fails). .connected is set in the
                    // hasSpaceAvailable handler — the moment the socket is
                    // actually writable — so a refused port never produces a
                    // zombie state (which reset the reconnect backoff and
                    // sent every write into the void).
                    // hello (getEntireTree) is sent when the output stream
                    // first reports .hasSpaceAvailable — writing any earlier
                    // (right after open(), even at .openCompleted) returns -1
                    // and the request is silently lost.
                    return
                }
            }
            self.setState(.disconnected)
        }
    }

    /// Ask the daemon for a fresh full-tree sync — e.g. after the Quartet was
    /// (re)plugged and the hardware state may have changed while away.
    func requestTree() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.outputStream != nil, self.state == .connected else { return }
            self.send(GlueProtocol.encode(VTSRecord(type: VTSType.getEntireTree.rawValue,
                                                    flag: true, data: Data())))
        }
    }

    func disconnect() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.inputStream?.close()
            self.outputStream?.close()
            self.inputStream = nil
            self.outputStream = nil
            self.inBuffer.removeAll()
            self.treeRequested = false
            self.sawMeter = false
            self.setState(.disconnected)
        }
    }

    private func openSocket(port: UInt16) -> (InputStream, OutputStream)? {
        var inp: InputStream?
        var out: OutputStream?
        Stream.getStreamsToHost(withName: "127.0.0.1", port: Int(port), inputStream: &inp, outputStream: &out)
        guard let i = inp, let o = out else { return nil }
        // probe connect timeout is handled by the OS; on failure the streams error out later
        return (i, o)
    }

    private func setState(_ s: State) {
        state = s
        DispatchQueue.main.async { [weak self] in self?.onState?(s) }
    }

    // MARK: sending

    @discardableResult
    func send(_ record: VTSRecord) -> Bool {
        send(GlueProtocol.encode(record))
    }

    @discardableResult
    func send(_ payload: Data) -> Bool {
        guard !Thread.isMainThread else { return sendOnMain(payload) }
        var result = false
        DispatchQueue.main.sync { result = sendOnMain(payload) }
        return result
    }

    /// Must run on the main thread; see the ownership note above.
    private func sendOnMain(_ payload: Data) -> Bool {
        guard let out = outputStream, state == .connected else { return false }
        let frame = GlueProtocol.wrapJuce(payload)
        var written = -1
        frame.withUnsafeBytes { (ptr: UnsafeRawBufferPointer) in
            guard let address = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            written = out.write(address, maxLength: frame.count)
        }
        if written != frame.count {
            QBLog.log("glue: WRITE FAILED: \(out.streamError?.localizedDescription ?? "?") (written \(written)/\(frame.count))")
            // A dead socket must stop pretending: the transport selection
            // checks `state`, and a zombie .connected sent every write into
            // the void while the mirror adopted levels the card never got.
            setState(.disconnected)
            return false
        }
        return true
    }

    /// Send a setProperty (double) for a known path-id.
    @discardableResult
    func setDouble(id: [UInt8], _ value: Double) -> Bool {
        var v = Data()
        withUnsafeBytes(of: value.bitPattern) { v.append(contentsOf: $0) }
        return send(VTSRecord(type: VTSType.setProperty.rawValue, flag: false,
                              data: GlueProtocol.setPropertyData(id: id, tag: .double, value: v)))
    }

    @discardableResult
    func setBool(id: [UInt8], _ value: Bool) -> Bool {
        return send(VTSRecord(type: VTSType.setProperty.rawValue, flag: false,
                              data: GlueProtocol.setPropertyData(id: id, tag: .bool, value: Data([value ? 1 : 0]))))
    }

    @discardableResult
    func setInt(id: [UInt8], _ value: Int32) -> Bool {
        var v = Data()
        withUnsafeBytes(of: value) { v.append(contentsOf: $0) }
        return send(VTSRecord(type: VTSType.setProperty.rawValue, flag: false,
                              data: GlueProtocol.setPropertyData(id: id, tag: .int32, value: v)))
    }

    /// Send a setProperty (string) — var-tag 5, raw UTF-8 bytes + NUL
    /// terminator (protocol-notes.md: "var-tags: … 5=string(NUL-term)"). Used
    /// by renaming (dev/hwin/hwout `name`) and talkback source selection.
    @discardableResult
    func setString(id: [UInt8], _ value: String) -> Bool {
        var v = Data(value.utf8)
        v.append(0)
        return send(VTSRecord(type: VTSType.setProperty.rawValue, flag: false,
                              data: GlueProtocol.setPropertyData(id: id, tag: .string, value: v)))
    }

    // MARK: receiving

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.stream(aStream, handle: eventCode)
            }
            return
        }
        switch eventCode {
        case .hasSpaceAvailable:
            // first moment the socket is actually writable: claim the
            // connection and send the hello
            if let out = outputStream, out == aStream, !treeRequested {
                treeRequested = true
                setState(.connected)
                QBLog.log("glue: connected, requesting tree")
                send(GlueProtocol.encode(VTSRecord(type: VTSType.getEntireTree.rawValue,
                                                  flag: true,
                                                  data: Data())))
            }
        case .hasBytesAvailable:
            guard let inp = inputStream, inp == aStream else { return }
            var buf = [UInt8](repeating: 0, count: 65536)
            while inp.hasBytesAvailable {
                let n = inp.read(&buf, maxLength: buf.count)
                if n > 0 {
                    inBuffer.append(buf, count: n)
                } else if n == 0 {
                    break
                } else {
                    disconnect()
                    return
                }
            }
            processBuffer()
        case .endEncountered, .errorOccurred:
            disconnect()
        default:
            break
        }
    }

    private func processBuffer() {
        // The pure parser owns resynchronization and checksum gating. It
        // returns only complete valid payloads and leaves any partial frame
        // (or garbage tail) in the buffer for the next stream read.
        let result = GlueFrameParser.parse(inBuffer)
        for payload in result.frames { handleFrame(payload) }
        inBuffer = result.remaining
    }

    private var sawMeter = false

    private func handleFrame(_ payload: Data) {
        // A frame must contain exactly one complete, checksum-valid record.
        // Trailing bytes or a partially decoded record never reach handlers.
        guard let record = GlueProtocol.decodeExact(payload) else {
            QBLog.log("glue: frame decode/exact-length/checksum failed (\(payload.count) bytes) — frame dropped")
            return
        }
        if record.type == VTSType.meterData.rawValue {
            if !sawMeter {
                sawMeter = true
                QBLog.log("glue: meter stream flowing")
            }
        } else {
            QBLog.log("glue: frame type \(record.type) checksumOK=\(record.checksumOK)")
        }
        switch record.type {
        case VTSType.setEntireTree.rawValue:
            if let tree = parseTree(record.data) {
                QBLog.log("glue: tree received")
                DispatchQueue.main.async { [weak self] in self?.onTree?(tree) }
            } else {
                QBLog.log("glue: tree parse FAILED")
            }
        case VTSType.setProperty.rawValue:
            let d = record.data
            guard d.count >= 5 else { return }
            let tag = d[d.startIndex]
            let id = Array(d.dropFirst(1).prefix(4))
            let value = Data(d.dropFirst(5))
            DispatchQueue.main.async { [weak self] in
                self?.onSetProperty?(SetPropertyEvent(id: id, tag: tag, value: value))
            }
        default:
            break
        }
    }

    private func parseTree(_ data: Data) -> [String: Any]? {
        guard let raw = JuceStreamReader.decompress(data) else { return nil }
        let reader = JuceStreamReader(raw)
        do {
            return try reader.tree()
        } catch {
            return nil
        }
    }
}

// MARK: - Tree helpers

extension GlueClient {

    static func findNode(in node: [String: Any], type: String) -> [String: Any]? {
        if node["type"] as? String == type { return node }
        for c in node["children"] as? [[String: Any]] ?? [] {
            if let r = findNode(in: c, type: type) { return r }
        }
        return nil
    }

    /// The connected Quartet's serial: the device node's `type` (e.g.
    /// "quartet1528B15CEE547FA"). Path-ids are hashed per-serial, so the
    /// serial selects the PathIds table — see PathIds.select.
    static func quartetSerial(in node: [String: Any]) -> String? {
        if let t = node["type"] as? String, t.hasPrefix("quartet") { return t }
        for c in node["children"] as? [[String: Any]] ?? [] {
            if let r = quartetSerial(in: c) { return r }
        }
        return nil
    }

    // Tree props arrive as the JUCE var types the reader decodes: doubles
    // as Double, ints as Int32, bools as Bool. A plain `as? Int` silently
    // fails on Int32 (and on Bool) — always nil — which made every int-ish
    // property (mute/dim/sum/phantom/…) read as unknown from the tree and
    // then "snap back" on the next tree poll. Go through NSNumber instead.
    static func doubleProp(_ node: [String: Any]?, _ name: String) -> Double? {
        let v = (node?["props"] as? [String: Any])?[name]
        return (v as? Double) ?? (v as? NSNumber)?.doubleValue
    }

    static func intProp(_ node: [String: Any]?, _ name: String) -> Int? {
        guard let props = (node?["props"] as? [String: Any]) else { return nil }
        return intIn(props, name)
    }

    /// Tree boolean properties are protocol 0/1 values. Invalid integers
    /// remain unknown instead of being coerced to false.
    static func boolProp(_ node: [String: Any]?, _ name: String) -> Bool? {
        guard let props = (node?["props"] as? [String: Any]) else { return nil }
        return boolIn(props, name)
    }

    /// Raw-props counterpart used by Settings' touchscreen flags.
    static func boolIn(_ props: [String: Any], _ name: String) -> Bool? {
        guard let value = intIn(props, name) else { return nil }
        switch value {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    /// Over a raw props dictionary (no node wrapper) — handles bool-typed,
    /// int-typed and string-stored numeric tree props.
    static func intIn(_ props: [String: Any], _ name: String) -> Int? {
        guard let v = props[name] else { return nil }
        if let b = v as? Bool { return b ? 1 : 0 }
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s) }
        return (v as? NSNumber)?.intValue
    }
}

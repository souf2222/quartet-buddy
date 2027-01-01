import Foundation

/// Pure JUCE frame splitting/resynchronization. GlueClient owns the buffer;
/// this type only decides which complete, checksum-valid payloads to emit and
/// which bytes must remain for a later read.
enum GlueFrameParser {
    struct Result {
        var frames: [Data]
        var remaining: Data
    }

    private static func index(_ buffer: Data, _ offset: Int) -> Data.Index {
        buffer.index(buffer.startIndex, offsetBy: offset)
    }

    private static func payload(_ buffer: Data, _ start: Int, _ length: Int) -> Data {
        let bodyStart = index(buffer, start + 8)
        let bodyEnd = index(buffer, start + 8 + length)
        return buffer.subdata(in: bodyStart..<bodyEnd)
    }

    /// A complete frame is strong evidence for resynchronization when an
    /// earlier candidate has an implausible/incomplete length. Checking the
    /// checksum avoids treating magic bytes inside a legitimate payload as a
    /// new frame merely because they happen to occur there.
    private static func isCompleteValidFrame(_ buffer: Data, at start: Int) -> Bool {
        guard start >= 0, buffer.count - start >= 8 else { return false }
        let base = index(buffer, start)
        let magic: UInt32 = buffer.readLE(at: base)
        guard magic == GlueProtocol.juceMagic else { return false }
        let length: Int = Int(buffer.readLE(at: index(buffer, start + 4)) as UInt32)
        guard GlueProtocol.isValidFrameLength(length), start + 8 + length <= buffer.count else {
            return false
        }
        let body = payload(buffer, start, length)
        guard let decoded = GlueProtocol.decodeOne(body) else { return false }
        return decoded.0.checksumOK
    }

    private static func nextCompleteFrame(after start: Int, in buffer: Data) -> Int? {
        guard buffer.count - start >= 8 else { return nil }
        for offset in start..<(buffer.count - 7) {
            if isCompleteValidFrame(buffer, at: offset) { return offset }
        }
        return nil
    }

    static func parse(_ buffer: Data) -> Result {
        var frames: [Data] = []
        var cursor = 0

        while buffer.count - cursor >= 8 {
            let base = index(buffer, cursor)
            let magic: UInt32 = buffer.readLE(at: base)
            guard magic == GlueProtocol.juceMagic else {
                cursor += 1 // resynchronize byte-by-byte through garbage
                continue
            }

            let length = Int(buffer.readLE(at: index(buffer, cursor + 4)) as UInt32)
            guard GlueProtocol.isValidFrameLength(length) else {
                cursor += 1
                continue
            }

            let frameEnd = cursor + 8 + length
            if frameEnd > buffer.count {
                // A corrupt length inside the nominal range can otherwise
                // pin the parser until that many bytes arrive and swallow a
                // real later frame. If a complete checksum-valid frame is
                // present later, resync to it; otherwise retain this partial
                // frame until more bytes arrive.
                if let next = nextCompleteFrame(after: cursor + 1, in: buffer) {
                    cursor = next
                    continue
                }
                break
            }

            let body = payload(buffer, cursor, length)
            guard let decoded = GlueProtocol.decodeOne(body), decoded.0.checksumOK else {
                // Do not consume a checksum-bad pseudo-frame: its declared
                // length may be corrupt. Skip one byte and look for the next
                // real magic instead, preserving a following valid frame.
                cursor += 1
                continue
            }
            frames.append(body)
            cursor = frameEnd
        }

        let remaining = cursor == 0 ? buffer : Data(buffer.dropFirst(cursor))
        return Result(frames: frames, remaining: remaining)
    }
}

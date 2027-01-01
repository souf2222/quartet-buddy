import Foundation

/// Pure JUCE frame splitting/resynchronization. GlueClient owns the buffer;
/// this type only decides which complete, checksum-valid payloads to emit and
/// which bytes must remain for a later read.
enum GlueFrameParser {
    struct Result {
        var frames: [Data]
        var remaining: Data
    }

    /// A corrupt candidate must not cause an unbounded full-buffer scan on
    /// every stream read. The scan is deliberately bounded; valid partial
    /// frames are retained, while invalid record headers are rejected below.
    private static let maxResyncBytes = 64 * 1024
    private static let maxResyncCandidates = 32

    private static func index(_ buffer: Data, _ offset: Int) -> Data.Index {
        buffer.index(buffer.startIndex, offsetBy: offset)
    }

    private static func payload(_ buffer: Data, _ start: Int, _ length: Int) -> Data {
        let bodyStart = index(buffer, start + 8)
        let bodyEnd = index(buffer, start + 8 + length)
        return buffer.subdata(in: bodyStart..<bodyEnd)
    }

    private static func hasMagic(_ buffer: Data, at start: Int) -> Bool {
        guard start >= 0, buffer.count - start >= 4 else { return false }
        let base = index(buffer, start)
        return buffer.readLE(at: base) == GlueProtocol.juceMagic
    }

    /// A complete frame is strong evidence for resynchronization when an
    /// earlier candidate has an implausible/incomplete length. Checking the
    /// checksum and exact record consumption avoids treating magic bytes
    /// inside a legitimate payload as a new frame.
    private static func isCompleteValidFrame(_ buffer: Data, at start: Int) -> Bool {
        guard hasMagic(buffer, at: start), buffer.count - start >= 8 else { return false }
        let length: Int = Int(buffer.readLE(at: index(buffer, start + 4)) as UInt32)
        guard GlueProtocol.isValidFrameLength(length), start + 8 + length <= buffer.count else {
            return false
        }
        let body = payload(buffer, start, length)
        return GlueProtocol.decodeExact(body) != nil
    }

    /// Look only at bounded magic candidates, never decoding at every byte
    /// offset. This keeps a corrupt large length from repeatedly scanning and
    /// decoding the entire retained stream.
    private static func nextCompleteFrame(after start: Int, in buffer: Data) -> Int? {
        let scanEnd = min(buffer.count, start + maxResyncBytes)
        guard scanEnd - start >= 8 else { return nil }
        var candidates = 0
        for offset in start..<(scanEnd - 7) {
            guard hasMagic(buffer, at: offset) else { continue }
            candidates += 1
            if candidates > maxResyncCandidates { break }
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
                // Validate the record header that is already available. A
                // valid partial frame has matching JUCE/record lengths and is
                // retained. A corrupt declared length is skipped immediately,
                // rather than being allowed to pin the parser until 64 MB.
                let availableLength = min(length, buffer.count - cursor - 8)
                let availableBody = payload(buffer, cursor, availableLength)
                if availableBody.count >= 3 {
                    if !GlueProtocol.recordHeaderMaskIsValid(availableBody) {
                        cursor += 1
                        continue
                    }
                    if let recordLength = GlueProtocol.recordLength(in: availableBody),
                       recordLength != length {
                        cursor += 1
                        continue
                    }
                }

                // If a complete valid frame is present later in the bounded
                // window, resync to it; otherwise retain this valid partial
                // frame until more bytes arrive.
                if let next = nextCompleteFrame(after: cursor + 1, in: buffer) {
                    cursor = next
                    continue
                }
                break
            }

            let body = payload(buffer, cursor, length)
            guard GlueProtocol.decodeExact(body) != nil else {
                // Do not consume a checksum-bad, truncated, or trailing-byte
                // pseudo-frame: its declared length may be corrupt. Skip one
                // byte and look for the next real magic instead.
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

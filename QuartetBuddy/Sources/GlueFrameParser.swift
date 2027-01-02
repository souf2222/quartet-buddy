import Foundation

/// Pure JUCE frame splitting/resynchronization. GlueClient owns the buffer;
/// this type decides which complete, checksum-valid payloads to emit and
/// which bytes must remain for a later read.
///
/// Each call scans the accumulated buffer coherently. In particular, a
/// valid-looking but incomplete candidate is remembered as the earliest
/// possible frame start, while scanning continues for a complete valid
/// successor. If that successor is split across reads, the candidate and the
/// partial successor remain available until the successor can be decoded;
/// no relative cursor can accidentally resume past it.
final class GlueFrameParser {
    struct Result {
        var frames: [Data]
        var remaining: Data
    }

    /// Kept for the transport's connection/reset lifecycle. The parser no
    /// longer carries cursor state, so there is nothing to reset here.
    func reset() {}

    /// One-shot convenience used by hardware-free tests and callers that have
    /// a complete buffer.
    static func parse(_ buffer: Data) -> Result {
        GlueFrameParser().parseAvailable(buffer)
    }

    private static func index(_ buffer: Data, _ offset: Int) -> Data.Index {
        buffer.index(buffer.startIndex, offsetBy: offset)
    }

    private static func payload(_ buffer: Data, _ start: Int, _ length: Int) -> Data {
        let bodyStart = Self.index(buffer, start + 8)
        let bodyEnd = Self.index(buffer, start + 8 + length)
        return buffer.subdata(in: bodyStart..<bodyEnd)
    }

    private static func hasMagic(_ buffer: Data, at start: Int) -> Bool {
        guard start >= 0, buffer.count - start >= 4 else { return false }
        let base = Self.index(buffer, start)
        return buffer.readLE(at: base) == GlueProtocol.juceMagic
    }

    /// Whether the available suffix is a prefix of the little-endian magic
    /// value. Such a suffix must be retained so a magic header split across
    /// reads can be recognized when its remaining bytes arrive.
    private static func isMagicPrefix(_ buffer: Data, at start: Int) -> Bool {
        let count = buffer.count - start
        guard count > 0, count < 4 else { return false }
        for i in 0..<count {
            let actual = buffer[Self.index(buffer, start + i)]
            let expected = UInt8(truncatingIfNeeded:
                GlueProtocol.juceMagic >> UInt32(i * 8))
            if actual != expected { return false }
        }
        return true
    }

    /// Drain all complete frames currently available. `retainedFrom` is the
    /// earliest plausible incomplete candidate; complete valid successors are
    /// strong resynchronization evidence and supersede it. Proven-invalid
    /// candidates and garbage are skipped byte-by-byte.
    func parseAvailable(_ buffer: Data) -> Result {
        var frames: [Data] = []
        var cursor = 0
        var retainedFrom: Int?

        while cursor < buffer.count {
            let available = buffer.count - cursor

            // A partial magic/header at the end is stream data, not garbage.
            // Keep the earliest such suffix if no earlier candidate exists.
            if available < 4 {
                if retainedFrom == nil, Self.isMagicPrefix(buffer, at: cursor) {
                    retainedFrom = cursor
                }
                break
            }
            guard Self.hasMagic(buffer, at: cursor) else {
                cursor += 1
                continue
            }
            if available < 8 {
                if retainedFrom == nil { retainedFrom = cursor }
                break
            }

            let length = Int(buffer.readLE(at: Self.index(buffer, cursor + 4)) as UInt32)
            guard GlueProtocol.isValidFrameLength(length) else {
                cursor += 1
                continue
            }

            let frameEnd = cursor + 8 + length
            if frameEnd <= buffer.count {
                let body = Self.payload(buffer, cursor, length)
                guard GlueProtocol.decodeExact(body) != nil else {
                    // A checksum-bad, truncated, or trailing-byte pseudo-frame
                    // may have a corrupt declared length. Skip one byte and
                    // look for the next real magic instead of consuming it.
                    cursor += 1
                    continue
                }
                frames.append(body)
                cursor = frameEnd
                // The complete valid frame supersedes any earlier partial
                // candidate, including one whose declared body is still
                // incomplete. This is the resynchronization rule.
                retainedFrom = nil
                continue
            }

            // Validate the record header already available. A valid partial
            // frame is retained; a corrupt declared length is skipped
            // immediately instead of pinning the parser until 64 MB.
            let availableLength = min(length, available - 8)
            let availableBody = Self.payload(buffer, cursor, availableLength)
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

            // Do not advance past this candidate: on the next call the same
            // accumulated buffer is scanned from its absolute start. Continue
            // looking for a complete valid successor in the meantime.
            if retainedFrom == nil { retainedFrom = cursor }
            cursor += 1
        }

        let remainingStart = retainedFrom ?? buffer.count
        let remaining = remainingStart == 0 ? buffer : Data(buffer.dropFirst(remainingStart))
        return Result(frames: frames, remaining: remaining)
    }
}

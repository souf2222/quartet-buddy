import Foundation

/// Pure JUCE frame splitting/resynchronization. GlueClient owns the buffer;
/// this type decides which complete, checksum-valid payloads to emit and
/// which bytes must remain for a later read.
///
/// Resynchronization is incremental: each scan is bounded, but its resume
/// cursor survives across calls. A valid partial frame therefore does not
/// pin the parser forever when a valid successor is farther than one scan
/// window away. `parseAvailable` drains all successors already present in the
/// supplied buffer; `parseIncremental` is the stateful streaming operation.
final class GlueFrameParser {
    struct Result {
        var frames: [Data]
        var remaining: Data
    }

    /// Each individual resynchronization scan is bounded. The resume cursor
    /// below carries progress into the next call instead of restarting at the
    /// same candidate and permanently swallowing a distant successor.
    private static let maxResyncBytes = 64 * 1024
    private static let maxResyncCandidates = 32

    /// The declared length of the partial candidate whose scan was paused,
    /// and the next byte offset to scan in the retained buffer.
    private var pausedCandidateLength: Int?
    private var resumeCursor = 0

    func reset() {
        pausedCandidateLength = nil
        resumeCursor = 0
    }

    /// One-shot convenience used by hardware-free tests and callers that have
    /// a complete buffer. It drains incremental scans until no successor or
    /// further progress remains.
    static func parse(_ buffer: Data) -> Result {
        GlueFrameParser().parseAvailable(buffer)
    }

    /// Drain all complete frames currently available while retaining a valid
    /// partial candidate and its incremental resynchronization position.
    func parseAvailable(_ buffer: Data) -> Result {
        var frames: [Data] = []
        var remaining = buffer
        while true {
            let previousRemainingCount = remaining.count
            let previousResume = resumeCursor
            let result = parseIncremental(remaining)
            frames.append(contentsOf: result.frames)
            remaining = result.remaining
            guard pausedCandidateLength != nil else { break }
            // No new bytes and no cursor/candidate progress means this is the
            // genuine end of the available stream, not a reason to rescan it
            // forever. Comparing counts avoids a large Data equality scan.
            if resumeCursor == previousResume,
               remaining.count == previousRemainingCount,
               result.frames.isEmpty {
                break
            }
        }
        return Result(frames: frames, remaining: remaining)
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

    /// A complete frame is strong evidence for resynchronization when an
    /// earlier candidate has an implausible/incomplete length. Checking the
    /// checksum and exact record consumption avoids treating magic bytes
    /// inside a legitimate payload as a new frame.
    private static func isCompleteValidFrame(_ buffer: Data, at start: Int) -> Bool {
        guard Self.hasMagic(buffer, at: start), buffer.count - start >= 8 else { return false }
        let length: Int = Int(buffer.readLE(at: Self.index(buffer, start + 4)) as UInt32)
        guard GlueProtocol.isValidFrameLength(length), start + 8 + length <= buffer.count else {
            return false
        }
        let body = Self.payload(buffer, start, length)
        return GlueProtocol.decodeExact(body) != nil
    }

    /// Scan one bounded chunk. `resume` is the first header offset not yet
    /// examined; if the candidate cap stops the scan, it points at the magic
    /// candidate that still needs examination on the next call.
    private static func nextCompleteFrame(after start: Int, in buffer: Data) -> (frame: Int?, resume: Int) {
        let boundedStart = min(start, buffer.count)
        let scanEnd = min(buffer.count, boundedStart + maxResyncBytes)
        var offset = boundedStart
        var candidates = 0
        while offset < scanEnd - 7 {
            if Self.hasMagic(buffer, at: offset) {
                candidates += 1
                if candidates > maxResyncCandidates {
                    return (nil, offset)
                }
                if isCompleteValidFrame(buffer, at: offset) {
                    return (offset, offset)
                }
            }
            offset += 1
        }
        // The last examined header starts at scanEnd-8; scanEnd-7 is the next
        // possible header when more bytes arrive. Clamp for short buffers.
        let resume = max(boundedStart, min(buffer.count, scanEnd - 7))
        return (nil, resume)
    }

    /// One incremental pass over the supplied retained buffer.
    private func parseIncremental(_ buffer: Data) -> Result {
        // A paused candidate is meaningful only while the retained buffer
        // still starts with that same header. Otherwise start a fresh scan.
        if let length = pausedCandidateLength {
            let sameCandidate = buffer.count >= 8 && Self.hasMagic(buffer, at: 0) &&
                Int(buffer.readLE(at: Self.index(buffer, 4)) as UInt32) == length
            if !sameCandidate || resumeCursor > buffer.count {
                reset()
            }
        } else {
            resumeCursor = 0
        }

        var frames: [Data] = []
        var cursor = 0

        while buffer.count - cursor >= 8 {
            let base = Self.index(buffer, cursor)
            let magic: UInt32 = buffer.readLE(at: base)
            guard magic == GlueProtocol.juceMagic else {
                cursor += 1 // resynchronize byte-by-byte through garbage
                reset()
                continue
            }

            let length = Int(buffer.readLE(at: Self.index(buffer, cursor + 4)) as UInt32)
            guard GlueProtocol.isValidFrameLength(length) else {
                cursor += 1
                reset()
                continue
            }

            let frameEnd = cursor + 8 + length
            if frameEnd > buffer.count {
                // Validate the record header that is already available. A
                // valid partial frame has matching JUCE/record lengths and is
                // retained. A corrupt declared length is skipped immediately,
                // rather than being allowed to pin the parser until 64 MB.
                let availableLength = min(length, buffer.count - cursor - 8)
                let availableBody = Self.payload(buffer, cursor, availableLength)
                if availableBody.count >= 3 {
                    if !GlueProtocol.recordHeaderMaskIsValid(availableBody) {
                        cursor += 1
                        reset()
                        continue
                    }
                    if let recordLength = GlueProtocol.recordLength(in: availableBody),
                       recordLength != length {
                        cursor += 1
                        reset()
                        continue
                    }
                }

                // Resume the bounded scan where the previous call stopped.
                // If no successor is in this chunk, save progress and retain
                // the candidate; the next call continues beyond this window.
                let scanStart: Int
                if pausedCandidateLength == length, cursor == 0 {
                    scanStart = min(buffer.count, max(cursor + 1, resumeCursor))
                } else {
                    scanStart = min(buffer.count, cursor + 1)
                }
                let scan = Self.nextCompleteFrame(after: scanStart, in: buffer)
                if let next = scan.frame {
                    cursor = next
                    reset()
                    continue
                }
                pausedCandidateLength = length
                resumeCursor = max(0, scan.resume - cursor)
                break
            }

            let body = Self.payload(buffer, cursor, length)
            guard GlueProtocol.decodeExact(body) != nil else {
                // Do not consume a checksum-bad, truncated, or trailing-byte
                // pseudo-frame: its declared length may be corrupt. Skip one
                // byte and look for the next real magic instead.
                cursor += 1
                reset()
                continue
            }
            frames.append(body)
            cursor = frameEnd
            reset()
        }

        let remaining = cursor == 0 ? buffer : Data(buffer.dropFirst(cursor))
        return Result(frames: frames, remaining: remaining)
    }
}

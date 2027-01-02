import Foundation

/// Pure JUCE frame splitting/resynchronization. GlueClient owns the buffer;
/// this type decides which complete, checksum-valid payloads to emit and
/// which bytes must remain for a later read.
///
/// The parser retains plausible frame candidates and their offsets. Each
/// call inspects only the new bytes (plus the three-byte magic overlap), so
/// a large partial frame does not cause a quadratic rescan of its body.
final class GlueFrameParser {
    struct Result {
        var frames: [Data]
        var remaining: Data
    }

    private struct Candidate {
        var offset: Int
        var length: Int?
    }

    private var candidates: [Candidate] = []
    private var lastRemainingCount = 0
    private var lastRemainingPrefix = Data()

    /// Diagnostic scan work, exposed internally for the streaming regression
    /// test. Payload decoding is deliberately not included in this counter.
    private(set) var inspectedBytes = 0

    func reset() {
        candidates.removeAll()
        lastRemainingCount = 0
        lastRemainingPrefix = Data()
        inspectedBytes = 0
    }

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

    private func inspectMagic(_ buffer: Data, at start: Int) -> Bool {
        inspectedBytes += 1
        return Self.hasMagic(buffer, at: start)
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

    /// Validate only the record header already present. In particular, do
    /// not copy the available partial body: a large frame can grow by 64 KiB
    /// per read while this check remains constant-time.
    private static func headerIsCorrupt(_ buffer: Data, candidate: Candidate) -> Bool {
        guard let length = candidate.length,
              buffer.count - candidate.offset >= 8 else { return false }
        let bodyStart = candidate.offset + 8
        guard bodyStart < buffer.count else { return false }
        let sizeLength: Int
        let first = buffer[Self.index(buffer, bodyStart)]
        switch first & 0xC0 {
        case 0x00: sizeLength = 1
        case 0x40: sizeLength = 2
        case 0x80: sizeLength = 4
        default: return true
        }
        let needed = 2 + sizeLength
        let available = min(needed, buffer.count - bodyStart)
        guard available >= 3 else { return false }
        let header = buffer.subdata(in:
            Self.index(buffer, bodyStart)..<Self.index(buffer, bodyStart + available))
        if !GlueProtocol.recordHeaderMaskIsValid(header) { return true }
        if let recordLength = GlueProtocol.recordLength(in: header),
           recordLength != length { return true }
        return false
    }

    /// The caller supplies the previous `remaining` followed by new bytes.
    /// Validate that prefix cheaply; if a different buffer is supplied, start
    /// a fresh scan rather than applying offsets to unrelated data.
    private func reconcile(_ buffer: Data) {
        guard lastRemainingCount > 0 else { return }
        let prefixMatches = buffer.count >= lastRemainingCount &&
            Data(buffer.prefix(lastRemainingPrefix.count)) == lastRemainingPrefix
        guard prefixMatches else {
            candidates.removeAll()
            lastRemainingCount = 0
            lastRemainingPrefix = Data()
            return
        }
    }

    /// Return the earliest suffix (at most three bytes) that can become the
    /// magic when more input arrives. Only bytes after the last emitted frame
    /// are eligible; garbage before a retained candidate is not needed.
    private static func partialMagicStart(_ buffer: Data, after: Int) -> Int {
        let maximum = min(3, buffer.count - after)
        guard maximum > 0 else { return buffer.count }
        for count in stride(from: maximum, through: 1, by: -1) {
            let start = buffer.count - count
            if Self.isMagicPrefix(buffer, at: start) { return start }
        }
        return buffer.count
    }

    /// Drain all complete frames currently available. New magic candidates
    /// are recorded as their bytes arrive; existing candidates are revalidated
    /// without rescanning the retained body. A complete valid successor
    /// supersedes any earlier partial candidate, matching the transport's
    /// resynchronization rule.
    func parseAvailable(_ buffer: Data) -> Result {
        reconcile(buffer)
        var frames: [Data] = []

        // Three bytes of overlap catch a magic value split across reads.
        // Every other inspected position is new since the previous call.
        let scanStart = lastRemainingCount > 0 ? max(0, lastRemainingCount - 3) : 0
        var newCandidates: [Candidate] = []
        var knownOffsets = Set(candidates.map { $0.offset })
        var offset = scanStart
        while offset + 4 <= buffer.count {
            if inspectMagic(buffer, at: offset), knownOffsets.insert(offset).inserted {
                newCandidates.append(Candidate(offset: offset, length: nil))
            }
            offset += 1
        }

        // Merge the already-sorted retained candidates with the new scan
        // results, removing duplicates without another full-buffer scan.
        var merged: [Candidate] = []
        var oldIndex = 0, newIndex = 0
        while oldIndex < candidates.count || newIndex < newCandidates.count {
            if newIndex >= newCandidates.count ||
                (oldIndex < candidates.count &&
                 candidates[oldIndex].offset < newCandidates[newIndex].offset) {
                merged.append(candidates[oldIndex])
                oldIndex += 1
            } else if oldIndex >= candidates.count ||
                        newCandidates[newIndex].offset < candidates[oldIndex].offset {
                merged.append(newCandidates[newIndex])
                newIndex += 1
            } else {
                merged.append(candidates[oldIndex])
                oldIndex += 1
                newIndex += 1
            }
        }
        candidates = merged

        var consumedThrough = 0
        var index = 0
        while index < candidates.count {
            var candidate = candidates[index]
            let start = candidate.offset
            guard start >= consumedThrough, inspectMagic(buffer, at: start) else {
                candidates.remove(at: index)
                continue
            }

            if candidate.length == nil {
                guard buffer.count - start >= 8 else {
                    index += 1
                    continue
                }
                let length = Int(buffer.readLE(at: Self.index(buffer, start + 4)) as UInt32)
                guard GlueProtocol.isValidFrameLength(length) else {
                    candidates.remove(at: index)
                    continue
                }
                candidate.length = length
                candidates[index] = candidate
            }

            if Self.headerIsCorrupt(buffer, candidate: candidate) {
                candidates.remove(at: index)
                continue
            }

            let length = candidate.length!
            let frameEnd = start + 8 + length
            if frameEnd <= buffer.count {
                let body = Self.payload(buffer, start, length)
                if GlueProtocol.decodeExact(body) != nil {
                    frames.append(body)
                    consumedThrough = frameEnd
                    // A valid frame is strong resynchronization evidence:
                    // discard every earlier/overlapping candidate.
                    let firstAfter = candidates.firstIndex { $0.offset >= frameEnd } ?? candidates.count
                    candidates.removeSubrange(0..<firstAfter)
                    index = 0
                    continue
                }
                // A complete but invalid pseudo-frame is not retained. Its
                // interior magic candidates were already recorded and remain
                // available for resynchronization.
                candidates.remove(at: index)
                continue
            }
            index += 1
        }

        let remainingStart: Int
        if let first = candidates.first {
            remainingStart = max(consumedThrough, first.offset)
        } else {
            remainingStart = Self.partialMagicStart(buffer, after: consumedThrough)
        }

        let remaining = remainingStart == 0 ? buffer : Data(buffer.dropFirst(remainingStart))
        if remainingStart > 0 {
            candidates = candidates.compactMap { candidate in
                let shifted = candidate.offset - remainingStart
                guard shifted >= 0 else { return nil }
                return Candidate(offset: shifted, length: candidate.length)
            }
        }
        lastRemainingCount = remaining.count
        lastRemainingPrefix = Data(remaining.prefix(8))
        return Result(frames: frames, remaining: remaining)
    }
}

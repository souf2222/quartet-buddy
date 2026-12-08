import Foundation

enum QBLog {
    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/QuartetBuddy.log")
    }

    /// Formatters are expensive to create — keep one (thread-safe in use).
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .medium
        return f
    }()

    /// Writers come from several threads (main, CoreMIDI, IOKit, glue queue);
    /// a serial queue + one persistent handle keep lines from interleaving.
    private static let queue = DispatchQueue(label: "quartetbuddy.log")
    private static var handle: FileHandle?
    /// The log is a diagnostic trail, not a database — cap it so a long
    /// uptime can't grow it without bound (every line pays a seekToEndOfFile
    /// + write, so a 50 MB log makes the writes steadily costlier). When the
    /// file crosses the cap, the oldest half is dropped, keeping the most
    /// recent lines.
    private static let maxLogBytes: UInt64 = 5_000_000
    private static let keepBytes: UInt64 = 2_000_000

    /// Drop the oldest half of the log (keeping whole lines) and close the
    /// cached handle — it points at the inode that's being replaced, so it
    /// must be re-opened against the freshly written file.
    private static func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64, size > maxLogBytes,
              let data = try? Data(contentsOf: url) else { return }
        let keepFrom = max(0, data.count - Int(keepBytes))
        var start = keepFrom
        while start < data.count, data[start] != 0x0A { start += 1 }
        let tail = data.subdata(in: start..<data.count)
        try? tail.write(to: url)
        if let h = handle {
            try? h.close()
            handle = nil
        }
    }

    static func log(_ s: String) {
        let line = "\(formatter.string(from: Date()))  \(s)\n"
        let data = line.data(using: .utf8) ?? Data()
        queue.async {
            rotateIfNeeded()
            // cached handle still valid? (log file may have been deleted)
            if let h = handle, FileManager.default.fileExists(atPath: url.path) {
                h.seekToEndOfFile()
                h.write(data)
                return
            }
            if let h = handle {
                try? h.close()
                handle = nil
            }
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            guard let h = FileHandle(forWritingAtPath: url.path) else {
                try? data.write(to: url)
                return
            }
            handle = h
            h.seekToEndOfFile()
            h.write(data)
        }
    }
}

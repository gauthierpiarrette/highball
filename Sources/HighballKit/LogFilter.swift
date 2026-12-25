import Foundation

/// Keeps a launch log readable and bounded. A line repeated back to back is written once, then
/// summarised (quoting the line in a shared log), with a running count every
/// `progressEvery` repeats so a log cut short still says what filled it. Past `capBytes` the
/// log stops growing and says so once.
///
/// highball#224: msync printed "node memory pool exhausted" millions of times and a single
/// My Summer Car session left a 1.4 GB log (a second one 2.4 GB), the cause buried in one line.
public struct LogFilter {
    package static let serverArgument = "--filter-wineserver-log"
    public var progressEvery = 10_000
    public var capBytes = 256 * 1024 * 1024
    private var last: String?
    private var repeats = 0
    private var written = 0
    private var capped = false
    private var sharedLog = false

    public init(progressEvery: Int = 10_000, capBytes: Int = 256 * 1024 * 1024) {
        self.progressEvery = progressEvery
        self.capBytes = capBytes
    }

    /// Keep reading to EOF even after the cap, so a full pipe can't stall Wine.
    package mutating func drain(_ reader: FileHandle, to log: FileHandle, shared: Bool = false,
                                onLine: ((String) -> Void)? = nil, onOutput: ((String) -> Void)? = nil) {
        sharedLog = shared
        var buffer = Data()
        while true {
            let chunk = autoreleasepool { reader.availableData }
            if capped && onLine == nil {
                if chunk.isEmpty { break }
                continue
            }
            buffer.append(chunk)
            // A single unterminated line must not grow without bound or be
            // rescanned from the start on every read.
            if !chunk.contains(0x0A) {
                if !chunk.isEmpty && buffer.count < capBytes { continue }
                if !buffer.isEmpty { buffer.append(0x0A) }
            }
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<nl], as: UTF8.self)
                buffer.removeSubrange(...nl)
                onLine?(line)
                lines.append(line)
            }
            let kept = write(lines, atEOF: chunk.isEmpty, to: log)
            for line in kept { onOutput?(line) }
            if chunk.isEmpty { break }
        }
    }

    /// The two pipes have independent repeats but one 256 MB budget. Only lock
    /// around a batch, never while waiting for Wine or calling the live log.
    private mutating func write(_ lines: [String], atEOF: Bool, to log: FileHandle) -> [String] {
        guard !capped, !lines.isEmpty || atEOF else { return [] }
        let locked = sharedLog && flock(log.fileDescriptor, LOCK_EX) == 0
        defer { if locked { flock(log.fileDescriptor, LOCK_UN) } }
        if sharedLog, let size = try? log.seekToEnd() {
            if size > capBytes { capped = true; return [] }
            written = Int(size)
        }
        var kept = lines.flatMap { feed($0) }
        if atEOF { kept += finish() }
        if !kept.isEmpty { try? log.write(contentsOf: Data((kept.joined(separator: "\n") + "\n").utf8)) }
        return kept
    }

    // In a shared log the line above the count can belong to the other pipe.
    private var repeatSummary: String {
        // Keep Wine's single or doubled backslashes so BugReport can redact Windows paths.
        let source = sharedLog ? last?.debugDescription.replacingOccurrences(of: "\\\\", with: "\\") : nil
        return "# \(source ?? "the line above") repeated \(repeats) more times"
    }

    /// The lines to write for one line of output (none while it only repeats the previous one).
    public mutating func feed(_ line: String) -> [String] {
        if line == last {
            repeats += 1
            return repeats % progressEvery == 0 ? admit([repeatSummary + " so far"]) : []
        }
        var out: [String] = []
        if repeats > 0 { out.append(repeatSummary) }
        out.append(line)
        last = line
        repeats = 0
        return admit(out)
    }

    /// Anything still owed at the end of the output.
    public mutating func finish() -> [String] {
        defer { repeats = 0 }
        return repeats > 0 ? admit([repeatSummary]) : []
    }

    private mutating func admit(_ lines: [String]) -> [String] {
        if capped { return [] }
        var out: [String] = []
        for l in lines {
            let remaining = capBytes - written
            if l.utf8.count >= remaining {
                // Use the remaining space before the marker so the other drain
                // can see the cap even when this line crosses it by many bytes.
                if sharedLog && remaining > 1 {
                    out.append(String(decoding: l.utf8.prefix(remaining - 1), as: UTF8.self))
                }
                capped = true
                out.append("# log capped at \(capBytes / (1024 * 1024)) MB, the rest of this session's output was not written")
                break
            }
            written += l.utf8.count + 1
            out.append(l)
        }
        return out
    }
}

import Foundation
import Darwin

/// Records why the previous run died, so the next launch can put it in the diagnostic log (the
/// owner has no Mac, so device crash reports are hard to reach). Uncaught Objective-C exceptions
/// (AVAudioEngine raises these) are written with their reason and call stack; fatal signals
/// (Swift traps, aborts, bad memory access) with the signal number and a raw backtrace. Standard
/// error is kept in a file as well: system frameworks (Metal, Swift's own fatal errors) print
/// the reason for an abort there and nowhere else.
enum CrashCapture {
    fileprivate nonisolated(unsafe) static var fd: Int32 = -1
    fileprivate nonisolated(unsafe) static var backtraceBuffer: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
    private static let maxBacktraceFrames: Int32 = 64
    private static let maxStderrTailBytes = 4096

    private static var fileURL: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("lastcrash.txt")
    }

    private static var stderrURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("laststderr.txt")
    }

    private static func readTail(of url: URL, maxBytes: Int) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd(), size > 0 else { return nil }
        let offset = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: offset)
        guard let data = (try? fh.readToEnd()) ?? nil, !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Install the handlers and return what the previous run left behind, if anything.
    static func install() -> String? {
        let url = fileURL
        var previous = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Put the previous run's standard error tail BEFORE the raw backtrace so Swift fatalError /
        // Metal abort messages always appear at the top of the crash report.
        if let report = previous, !report.isEmpty,
           let tail = readTail(of: stderrURL, maxBytes: maxStderrTailBytes), !tail.isEmpty {
            previous = "Last lines on standard error:\n" + tail + "\n" + report
        }
        // Always truncate laststderr.txt on launch so stale output never grows unboundedly.
        let errFile = open(stderrURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if errFile >= 0 {
            if dup2(errFile, STDERR_FILENO) < 0 {
                // Keep original stderr if dup2 fails.
            }
            close(errFile)
        }
        if fd >= 0 { close(fd) }
        fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if backtraceBuffer == nil {
            backtraceBuffer = .allocate(capacity: Int(maxBacktraceFrames))
        }
        NSSetUncaughtExceptionHandler { exception in
            let text = "Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "(no reason)")\n"
                + exception.callStackSymbols.prefix(40).joined(separator: "\n") + "\n"
            CrashCapture.writeRaw(text)
        }
        var action = sigaction()
        action.__sigaction_u.__sa_handler = crashCaptureSignalHandler
        action.sa_flags = SA_RESETHAND
        sigemptyset(&action.sa_mask)
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            sigaction(sig, &action, nil)
        }
        return (previous?.isEmpty ?? true) ? nil : previous
    }

    fileprivate static func writeRaw(_ text: String) {
        guard fd >= 0 else { return }
        text.withCString { _ = write(fd, $0, strlen($0)) }
    }
}

/// Fatal-signal handler: async-signal-safe (preallocated backtrace buffer, no heap allocations),
/// writes the signal number and backtrace, then re-raises with SA_RESETHAND default disposition.
private func crashCaptureSignalHandler(_ sig: Int32) {
    let fd = CrashCapture.fd
    if fd >= 0 {
        let prefix: StaticString = "Fatal signal "
        _ = write(fd, prefix.utf8Start, prefix.utf8CodeUnitCount)
        var digits: (UInt8, UInt8, UInt8) = (UInt8(ascii: "0") + UInt8(truncatingIfNeeded: (sig / 10) % 10),
                                             UInt8(ascii: "0") + UInt8(truncatingIfNeeded: sig % 10),
                                             UInt8(ascii: "\n"))
        withUnsafeBytes(of: &digits) { _ = write(fd, $0.baseAddress, 3) }
        if let frames = CrashCapture.backtraceBuffer {
            let count = backtrace(frames, 64)
            backtrace_symbols_fd(frames, count, fd)
        }
    }
    raise(sig)
}

//
//  ConsoleEventPrinter.swift
//  M3U8FalconCLI
//
//  Presents library `DownloadEvent`s on the terminal. The library never prints;
//  all user-facing download output of the CLI lives here.
//

import Foundation
import M3U8Falcon

/// Unbuffered console output shared by the CLI, so progress lines, results and
/// errors appear in the order they were produced.
enum Console {
    static func out(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    static func err(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }

    static var stdoutIsTTY: Bool { isatty(STDOUT_FILENO) != 0 }
}

/// Turns `DownloadEvent`s into console output.
///
/// - On a terminal, progress is redrawn in place on one line (cleared first, so a
///   shorter line never leaves stale characters behind).
/// - When standard output is not a terminal (redirected to a file or pipe), carriage
///   returns would only produce garbage, so a progress line is printed every 10 %.
/// - Warnings go to standard error.
final class ConsoleEventPrinter: @unchecked Sendable {
    private let verbose: Bool
    private let isTTY: Bool
    private let out: @Sendable (String) -> Void
    private let err: @Sendable (String) -> Void

    private let lock = NSLock()
    private var progressLineOpen = false
    private var lastReportedTenth = -1

    init(
        verbose: Bool,
        isTTY: Bool = Console.stdoutIsTTY,
        out: @escaping @Sendable (String) -> Void = Console.out,
        err: @escaping @Sendable (String) -> Void = Console.err
    ) {
        self.verbose = verbose
        self.isTTY = isTTY
        self.out = out
        self.err = err
    }

    /// Event handler to pass to `M3U8Falcon.download(onEvent:)`.
    var handler: DownloadEventHandler {
        { [self] event in self.handle(event) }
    }

    func handle(_ event: DownloadEvent) {
        lock.lock()
        defer { lock.unlock() }

        switch event {
        case .variantSelected(let selection):
            guard verbose else { return }
            closeProgressLine()
            out("🎚️  Selected variant \(selection.summary) (\(selection.quality.rawValue) of \(selection.availableVariants))\n")

        case .progress(let progress):
            printProgress(progress)

        case .combining:
            guard verbose else { return }
            closeProgressLine()
            out("⚙️  Combining segments...\n")

        case .warning(let message):
            closeProgressLine()
            err("⚠️  \(message)\n")

        case .completed(let summary):
            closeProgressLine()
            let size = Self.formatBytes(summary.totalBytes)
            if summary.renamedBecauseExisting {
                out("✅ File already exists, saved as \(summary.outputURL.path) | Size: \(size)\n")
            } else {
                out("✅ File saved as \(summary.outputURL.path) | Size: \(size)\n")
            }
            if let timing = Self.timingLine(for: summary) {
                out(timing + "\n")
            }
            if let tempDir = summary.tempDirectoryURL {
                out("📁 Temporary files kept at \(tempDir.path)\n")
            }
        }
    }

    // MARK: - Formatting

    private func printProgress(_ progress: DownloadProgress) {
        let line = Self.progressLine(for: progress)
        let finished = progress.completedSegments >= progress.totalSegments

        if isTTY {
            // \r returns to column 0, ESC[2K clears the whole line before redrawing
            out("\r\u{1B}[2K" + line)
            progressLineOpen = true
            if finished { closeProgressLine() }
        } else {
            let tenth = Int(progress.progress * 10)
            guard tenth > lastReportedTenth || finished else { return }
            lastReportedTenth = finished ? 10 : tenth
            out(line + "\n")
        }
    }

    private func closeProgressLine() {
        if progressLineOpen {
            out("\n")
            progressLineOpen = false
        }
    }

    static func progressLine(for progress: DownloadProgress) -> String {
        let percentage = String(format: "%.1f", progress.progress * 100)
        let speed = formatBytes(Int64(progress.downloadSpeed ?? 0))
        return "📊 Starting download \(progress.completedSegments)/\(progress.totalSegments) segments (\(percentage)%) | Speed: \(speed)/s"
    }

    static func timingLine(for summary: DownloadSummary) -> String? {
        let total = summary.totalDuration
        guard total > 0 else { return nil }
        let downloadPct = Int((summary.downloadDuration / total * 100).rounded())
        let combinePct = Int((summary.combineDuration / total * 100).rounded())
        return "⏱️  Download: \(formatDuration(summary.downloadDuration)) (\(downloadPct)%)"
            + "  |  Combine: \(formatDuration(summary.combineDuration)) (\(combinePct)%)"
            + "  |  Total: \(formatDuration(total))"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        String(format: "%.2fs", seconds)
    }
}

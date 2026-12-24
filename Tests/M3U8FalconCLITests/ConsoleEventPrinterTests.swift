//
//  ConsoleEventPrinterTests.swift
//  M3U8FalconCLITests
//
//  The CLI presents library DownloadEvents; verifies terminal vs. redirected
//  output, stream routing and message formats.
//

import Foundation
@testable import M3U8FalconCLI
import M3U8Falcon
import Testing

private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = ""
    private var _err = ""
    var out: String { lock.lock(); defer { lock.unlock() }; return _out }
    var err: String { lock.lock(); defer { lock.unlock() }; return _err }
    func writeOut(_ text: String) { lock.lock(); _out += text; lock.unlock() }
    func writeErr(_ text: String) { lock.lock(); _err += text; lock.unlock() }

    func printer(verbose: Bool = false, isTTY: Bool) -> ConsoleEventPrinter {
        ConsoleEventPrinter(verbose: verbose, isTTY: isTTY,
                            out: { [self] in writeOut($0) }, err: { [self] in writeErr($0) })
    }
}

private func progress(_ done: Int, of total: Int) -> DownloadEvent {
    .progress(DownloadProgress(
        totalSegments: total, completedSegments: done, totalBytes: Int64(total * 1024),
        downloadedBytes: Int64(done * 1024), state: .downloading, downloadSpeed: 2048))
}

private func summary(renamed: Bool = false) -> DownloadSummary {
    DownloadSummary(outputURL: URL(fileURLWithPath: "/tmp/out/video.mp4"), renamedBecauseExisting: renamed,
                    totalBytes: 3 * 1024 * 1024, segmentCount: 3, downloadDuration: 3, combineDuration: 1)
}

@Suite("Console event printer")
struct ConsoleEventPrinterTests {

    @Test("Terminal: progress redraws one cleared line and ends with a newline")
    func terminalProgress() {
        let capture = Capture()
        let printer = capture.printer(isTTY: true)
        for done in 1...3 { printer.handle(progress(done, of: 3)) }

        let out = capture.out
        #expect(out.components(separatedBy: "\r\u{1B}[2K").count == 4, "each update clears the line first")
        #expect(out.hasSuffix("3/3 segments (100.0%) | Speed: 2 KB/s\n"))
        #expect(!out.dropLast().contains("\n"), "intermediate updates stay on one line")
    }

    @Test("Redirected output: no carriage returns, one line per 10 %")
    func redirectedProgress() {
        let capture = Capture()
        let printer = capture.printer(isTTY: false)
        for done in 1...200 { printer.handle(progress(done, of: 200)) }

        let lines = capture.out.split(separator: "\n")
        #expect(!capture.out.contains("\r"))
        #expect(lines.count == 11, "0 %...100 % in 10 % steps, got \(lines.count)")
        #expect(lines.last?.hasPrefix("📊 Starting download 200/200 segments (100.0%)") == true)
    }

    @Test("Warnings go to stderr and close an open progress line")
    func warningRouting() {
        let capture = Capture()
        let printer = capture.printer(isTTY: true)
        printer.handle(progress(1, of: 4))
        printer.handle(.warning("no audio"))

        #expect(capture.err == "⚠️  no audio\n")
        #expect(capture.out.hasSuffix("\n"), "progress line is terminated before the warning")
    }

    @Test("Completion message and timing line")
    func completion() {
        let capture = Capture()
        let printer = capture.printer(isTTY: false)
        printer.handle(.completed(summary()))
        #expect(capture.out == """
        ✅ File saved as /tmp/out/video.mp4 | Size: 3 MB
        ⏱️  Download: 3.00s (75%)  |  Combine: 1.00s (25%)  |  Total: 4.00s

        """)

        let renamed = Capture()
        renamed.printer(isTTY: false).handle(.completed(summary(renamed: true)))
        #expect(renamed.out.hasPrefix("✅ File already exists, saved as /tmp/out/video.mp4"))

        let kept = Capture()
        kept.printer(isTTY: false).handle(.completed(DownloadSummary(
            outputURL: URL(fileURLWithPath: "/tmp/out/video.mp4"),
            renamedBecauseExisting: false,
            totalBytes: 1024,
            segmentCount: 1,
            downloadDuration: 1,
            combineDuration: 1,
            tempDirectoryURL: URL(fileURLWithPath: "/tmp/work/m3u8_temp")
        )))
        #expect(kept.out.contains("📁 Temporary files kept at /tmp/work/m3u8_temp\n"))
    }

    @Test("Variant selection and combining are shown only in verbose mode")
    func verboseOnly() {
        let selection = DownloadEvent.variantSelected(VariantSelection(
            summary: "1280x720 @ 3.00 Mbps", bandwidth: 3_000_000, resolution: "1280x720",
            quality: .highest, availableVariants: 3))

        let quiet = Capture()
        quiet.printer(verbose: false, isTTY: false).handle(selection)
        quiet.printer(verbose: false, isTTY: false).handle(.combining)
        #expect(quiet.out.isEmpty)

        let loud = Capture()
        let printer = loud.printer(verbose: true, isTTY: false)
        printer.handle(selection)
        printer.handle(.combining)
        #expect(loud.out == "🎚️  Selected variant 1280x720 @ 3.00 Mbps (highest of 3)\n⚙️  Combining segments...\n")
    }
}

@Suite("DownloadCommand argument parsing")
struct DownloadCommandArgumentTests {

    @Test("Defaults to mode .default and keepTemp false")
    func defaults() throws {
        let command = try DownloadCommand.parse(["https://example.com/index.m3u8"])
        #expect(command.mode == .default)
        #expect(command.keepTemp == false)
    }

    @Test("Parses --mode default/1/sequential/2 and --keep-temp")
    func modeAndKeepTempParsing() throws {
        let m1 = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "1"])
        #expect(m1.mode == .default)

        let mDefault = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "default"])
        #expect(mDefault.mode == .default)

        let m2 = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "2", "--keep-temp"])
        #expect(m2.mode == .sequential)
        #expect(m2.keepTemp == true)

        let mSeq = try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", "sequential"])
        #expect(mSeq.mode == .sequential)

        let m3 = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "3"])
        #expect(m3.mode == .smart)

        let mSmart = try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", "smart"])
        #expect(mSmart.mode == .smart)

        let mEnhanced = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "enhanced"])
        #expect(mEnhanced.mode == .smart)

        let mTranscode = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", "transcode"])
        #expect(mTranscode.mode == .transcode)
        #expect(mTranscode.mode.code == "3d")

        // Verify all 12 orthogonal [1-3][a-d] combinations + separator forms (2+c, 3-b, uppercase 3D)
        #expect(DownloadMode.allCombinations.count == 12)
        for combo in DownloadMode.allCombinations {
            let parsed = try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", combo.code])
            #expect(parsed.mode == combo)
            let upper = try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", combo.code.uppercased()])
            #expect(upper.mode == combo)
        }
        #expect(try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", "2+c"]).mode == DownloadMode(download: .sequential, combine: .smart))
        #expect(try DownloadCommand.parse(["https://example.com/a.m3u8", "-m", "3-b"]).mode == DownloadMode(download: .sanitized, combine: .playlist))

        for bad in ["invalid", "4a", "0b", "2e", "aa", "12"] {
            #expect(throws: (any Error).self) {
                _ = try DownloadCommand.parse(["https://example.com/a.m3u8", "--mode", bad])
            }
        }
    }
}

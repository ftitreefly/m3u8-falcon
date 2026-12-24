//
//  FFmpegInvocationTests.swift
//  M3U8FalconTests
//
//  Verifies how DefaultVideoProcessor invokes FFmpeg:
//  - global options come before the first input, the output path comes last
//  - no hardware-acceleration probing for stream-copy operations
//  - deterministic failures are not retried and keep FFmpeg's real stderr
//  - transient (network) failures are retried
//

import Foundation
@testable import M3U8Falcon
import Testing

/// Records every invocation and replays scripted results.
private final class ScriptedCommandExecutor: CommandExecutorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var scripted: [CommandExecutionResult]
    private var _calls: [[String]] = []
    var calls: [[String]] { lock.withLock { _calls } }

    init(results: [CommandExecutionResult] = []) {
        self.scripted = results
    }

    private func next(_ arguments: [String]) -> CommandExecutionResult {
        lock.withLock {
            _calls.append(arguments)
            return scripted.isEmpty
                ? CommandExecutionResult(stdout: "", stderr: "", exitCode: 0)
                : scripted.removeFirst()
        }
    }

    func execute(command: String, arguments: [String], workingDirectory: String?) async throws -> String {
        let result = next(arguments)
        guard result.isSuccess else {
            throw ProcessingError.commandFailed(
                command: command, exitCode: result.exitCode, output: result.stdout, error: result.stderr)
        }
        return result.stdout
    }

    func executeWithResult(command: String, arguments: [String], workingDirectory: String?) async throws -> CommandExecutionResult {
        next(arguments)
    }
}

private func failure(_ stderr: String, code: Int32 = 1) -> CommandExecutionResult {
    CommandExecutionResult(stdout: "", stderr: stderr, exitCode: code)
}

private func makeProcessor(_ executor: ScriptedCommandExecutor, logLevel: LogLevel = .none) -> DefaultVideoProcessor {
    Logger.configure(.production())
    return DefaultVideoProcessor(
        commandExecutor: executor,
        configuration: DIConfiguration(ffmpegPath: "/fake/ffmpeg", logLevel: logLevel),
        fileSystem: DefaultFileSystemService()
    )
}

private func makeWorkDir(withPlaylist: Bool = false, segments: [String] = []) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("FFmpegInvocationTests_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for name in segments {
        try Data([0x47]).write(to: dir.appendingPathComponent(name))
    }
    if withPlaylist {
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="https://example.com/key"
        #EXTINF:4,
        segment_000000.ts
        #EXT-X-ENDLIST
        """
        try playlist.write(
            to: dir.appendingPathComponent(Constants.FileNames.localM3U8), atomically: true, encoding: .utf8)
    }
    return dir
}

/// Checks the structural rules every FFmpeg invocation must follow.
private func expectWellFormed(_ args: [String], output: URL, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(args.last == output.path, "output path must be the last argument", sourceLocation: sourceLocation)
    #expect(!args.contains("-hwaccel"), "stream copy must not request hwaccel", sourceLocation: sourceLocation)
    #expect(!args.contains("-v"), "log level must not be a trailing option", sourceLocation: sourceLocation)
    guard let inputIndex = args.firstIndex(of: "-i"),
          let levelIndex = args.firstIndex(of: "-loglevel") else {
        Issue.record("missing -i or -loglevel in \(args)", sourceLocation: sourceLocation)
        return
    }
    #expect(levelIndex < inputIndex, "global options must precede the first input", sourceLocation: sourceLocation)
    #expect(args.contains("-nostdin"), sourceLocation: sourceLocation)
}

@Suite("FFmpeg invocation")
struct FFmpegInvocationTests {

    @Test("Concat: global and input options precede -i, output is last")
    func concatArguments() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(segments: ["segment_000000.ts", "segment_000001.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.mp4")

        try await makeProcessor(executor).combineSegments(
            in: dir, outputFile: output, segmentOrder: ["segment_000000.ts", "segment_000001.ts"])

        #expect(executor.calls.count == 1, "no extra probe invocations")
        let args = try #require(executor.calls.first)
        expectWellFormed(args, output: output)
        let input = try #require(args.firstIndex(of: "-i"))
        let fflags = try #require(args.firstIndex(of: "-fflags"))
        #expect(fflags < input, "-fflags +genpts is an input option")
    }

    @Test("Verbose log level is passed as a global option")
    func verboseLogLevel() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(segments: ["a.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.mp4")

        try await makeProcessor(executor, logLevel: .verbose)
            .combineSegments(in: dir, outputFile: output, segmentOrder: ["a.ts"])

        let args = try #require(executor.calls.first)
        expectWellFormed(args, output: output)
        let level = try #require(args.firstIndex(of: "-loglevel"))
        #expect(args[level + 1] == "verbose")
    }

    @Test("Decrypt+combine: well-formed arguments, single invocation on success")
    func decryptAndCombineArguments() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(withPlaylist: true, segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.mp4")

        try await makeProcessor(executor).decryptAndCombineSegments(
            in: dir, with: Constants.FileNames.localM3U8, outputFile: output)

        #expect(executor.calls.count == 1, "no -hwaccels probe, no retries on success")
        expectWellFormed(try #require(executor.calls.first), output: output)
    }

    @Test("SAMPLE-AES decrypt+combine honors smart combine flags")
    func sampleAESHonorsCombineMode() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(withPlaylist: true, segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.mp4")

        try await makeProcessor(executor).decryptAndCombineSegments(
            in: dir, with: Constants.FileNames.localM3U8, outputFile: output, mode: .smart)

        let args = try #require(executor.calls.first)
        expectWellFormed(args, output: output)
        #expect(args.contains("+genpts+igndts+discardcorrupt"))
        #expect(args.contains("0:v?"))
        #expect(args.contains("copy"))
    }

    @Test("Decrypt single segment: -i precedes output, no hwaccel")
    func decryptSegmentArguments() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(segments: ["in.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("out.ts")

        try await makeProcessor(executor).decryptSegment(
            at: dir.appendingPathComponent("in.ts"), to: output, keyURL: nil)

        #expect(executor.calls.count == 1)
        expectWellFormed(try #require(executor.calls.first), output: output)
    }

    @Test("Deterministic failure is not retried and keeps FFmpeg's stderr")
    func deterministicFailureKeepsStderr() async throws {
        let realError = "segment_000000.ts: Invalid data found when processing input"
        let executor = ScriptedCommandExecutor(results: [
            failure(realError),                 // method 1 (local playlist)
            failure("fallback failed too"),     // method 2 (original playlist)
        ])
        let dir = try makeWorkDir(withPlaylist: true, segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }

        do {
            try await makeProcessor(executor).decryptAndCombineSegments(
                in: dir, with: Constants.FileNames.localM3U8, outputFile: dir.appendingPathComponent("o.mp4"))
            Issue.record("expected failure")
        } catch let error as ProcessingError {
            #expect(error.code == 4016)
            #expect(error.message.contains(realError), "got: \(error.message)")
            #expect(!error.message.contains("Unknown error"))
        }
        #expect(executor.calls.count == 2, "one attempt per method, no blind retries")
    }

    @Test("Transient network failure is retried")
    func transientFailureIsRetried() async throws {
        let executor = ScriptedCommandExecutor(results: [
            failure("https://example.com/key: Connection timed out"),
            CommandExecutionResult(stdout: "", stderr: "", exitCode: 0),
        ])
        let dir = try makeWorkDir(withPlaylist: true, segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }

        try await makeProcessor(executor).decryptAndCombineSegments(
            in: dir, with: Constants.FileNames.localM3U8, outputFile: dir.appendingPathComponent("o.mp4"))
        #expect(executor.calls.count == 2)
    }

    @Test("Concat failure reports FFmpeg's stderr")
    func concatFailureMessage() async throws {
        let executor = ScriptedCommandExecutor(results: [failure("Impossible to open 'segment_000000.ts'")])
        let dir = try makeWorkDir(segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: ProcessingError.self) {
            try await makeProcessor(executor).combineSegments(
                in: dir, outputFile: dir.appendingPathComponent("o.mp4"), segmentOrder: ["segment_000000.ts"])
        }
        #expect(executor.calls.count == 1, "local concat is never retried")
    }

    @Test("Transient failure classifier")
    func transientClassifier() {
        #expect(DefaultVideoProcessor.isTransientFFmpegFailure(stderr: "tcp: Connection reset by peer"))
        #expect(DefaultVideoProcessor.isTransientFFmpegFailure(stderr: "HTTP error: Server returned 503 Service Unavailable"))
        #expect(!DefaultVideoProcessor.isTransientFFmpegFailure(stderr: "Server returned 404 Not Found"))
        #expect(!DefaultVideoProcessor.isTransientFFmpegFailure(stderr: "Invalid data found when processing input"))
    }

    @Test("Concat list escapes single quotes")
    func concatEscaping() async throws {
        #expect(DefaultVideoProcessor.escapeConcatPath("it's.ts") == #"it'\''s.ts"#)

        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(segments: ["it's.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        try await makeProcessor(executor).combineSegments(
            in: dir, outputFile: dir.appendingPathComponent("o.mp4"), segmentOrder: ["it's.ts"])
        let list = try String(
            contentsOf: dir.appendingPathComponent(Constants.FileNames.fileList), encoding: .utf8)
        #expect(list == "file 'it'\\''s.ts'\n")
    }

    @Test("Command failure message keeps the tail of very long stderr")
    func longStderrIsTruncated() {
        let long = String(repeating: "x", count: 10_000) + "REAL ERROR"
        let error = ProcessingError.commandFailed(command: "ffmpeg", exitCode: 1, output: "", error: long)
        #expect(error.message.hasSuffix("REAL ERROR"))
        #expect(error.message.count < 4_200)
    }

    @Test("Mode 3 (.smart) passes enhanced remux flags and falls back to transcode on stream-copy failure")
    func smartModeEnhancedArgumentsAndTranscodeFallback() async throws {
        let executor = ScriptedCommandExecutor(results: [
            failure("Could not find tag for codec none in stream #0, codec not currently supported in container", code: 234),
            CommandExecutionResult(stdout: "", stderr: "", exitCode: 0)
        ])
        let dir = try makeWorkDir(segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let output = dir.appendingPathComponent("smart.mp4")

        try await makeProcessor(executor).combineSegments(
            in: dir, outputFile: output, segmentOrder: ["segment_000000.ts"], mode: .smart
        )

        #expect(executor.calls.count == 2, "Pass 1 stream-copy + Pass 2 transcode fallback")
        let pass1 = executor.calls[0]
        let pass2 = executor.calls[1]
        expectWellFormed(pass1, output: output)
        expectWellFormed(pass2, output: output)
        #expect(pass1.contains("+genpts+igndts+discardcorrupt"))
        #expect(pass1.contains("-dn"))
        #expect(pass1.contains("-sn"))
        #expect(pass1.contains("0:v?"))
        #expect(pass1.contains("0:a?"))
        #expect(pass1.contains("copy"))
        #expect(pass2.contains("libx264"))
        #expect(pass2.contains("aac"))
    }

    @Test("Combo 2c refuses to transcode a 1x1 disguised BMP stream into a blank video")
    func combo2cRefusesDisguisedImageTranscode() async throws {
        let executor = ScriptedCommandExecutor(results: [
            failure("Stream #0:0: Video: bmp\nCould not find tag for codec bmp in stream #0", code: 234)
        ])
        let dir = try makeWorkDir(segments: ["segment_000000.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: ProcessingError.self) {
            try await makeProcessor(executor).combineSegments(
                in: dir,
                outputFile: dir.appendingPathComponent("2c.mp4"),
                segmentOrder: ["segment_000000.ts"],
                mode: DownloadMode(download: .sequential, combine: .smart)
            )
        }
        #expect(executor.calls.count == 1, "Must NOT run Pass 2 libx264 on unstripped BMP stream")
    }

    @Test("Combine strategy d (.transcode) runs libx264 directly and guards 2d against disguised BMP headers")
    func transcodeStrategyDirectAndDisguisedGuard() async throws {
        let executor = ScriptedCommandExecutor()
        let dir = try makeWorkDir(segments: ["clean.ts"])
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("2d_clean.mp4")

        // 2d on clean segment invokes libx264 directly in a single pass
        try await makeProcessor(executor).combineSegments(
            in: dir,
            outputFile: out,
            segmentOrder: ["clean.ts"],
            mode: DownloadMode(download: .sequential, combine: .transcode)
        )
        #expect(executor.calls.count == 1)
        #expect(executor.calls[0].contains("libx264"))

        // Write a 58-byte BMP header + 3 valid 188-byte TS packets into disguised.ts
        let bmpHeader = Data(hexString:
            "424d3a00000000000000360000002800" +
            "00000100000001000000010018000000" +
            "000004000000130b0000130b00000000" +
            "00000000000000000000"
        )!
        var ts = Data()
        for idx in 0..<4 {
            var pkt = [UInt8](repeating: 0xFF, count: 188)
            pkt[0] = 0x47; pkt[1] = 0x40; pkt[2] = UInt8(idx); pkt[3] = 0x10
            ts.append(contentsOf: pkt)
        }
        try (bmpHeader + ts).write(to: dir.appendingPathComponent("disguised.ts"))

        // 2d (download != .sanitized) rejects disguised BMP before running FFmpeg
        let executor2d = ScriptedCommandExecutor()
        do {
            try await makeProcessor(executor2d).combineSegments(
                in: dir,
                outputFile: dir.appendingPathComponent("2d_bad.mp4"),
                segmentOrder: ["disguised.ts"],
                mode: DownloadMode(download: .sequential, combine: .transcode)
            )
            Issue.record("Expected 2d to reject unstripped disguised header")
        } catch let error as ProcessingError {
            #expect(error.message.contains("3d"))
        }
        #expect(executor2d.calls.isEmpty, "FFmpeg must not run when 2d detects disguised header")

        // 3d (.transcode preset) strips the 58-byte BMP header and invokes libx264
        let executor3d = ScriptedCommandExecutor()
        try await makeProcessor(executor3d).combineSegments(
            in: dir,
            outputFile: dir.appendingPathComponent("3d_ok.mp4"),
            segmentOrder: ["disguised.ts"],
            mode: .transcode
        )
        #expect(executor3d.calls.count == 1)
        #expect(executor3d.calls[0].contains("libx264"))
        #expect(try Data(contentsOf: dir.appendingPathComponent("disguised.ts")) == ts)
    }
}

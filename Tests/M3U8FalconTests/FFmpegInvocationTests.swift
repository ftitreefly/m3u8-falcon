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
}

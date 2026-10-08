//
//  RegressionTests.swift
//  M3U8FalconTests
//
//  Regression tests for issues found in code review:
//  - CRLF / BOM / tags between #EXTINF and the URI
//  - segment file-name collisions and unsafe remote names
//  - per-task working directories under concurrency, cleanup on failure
//  - maxConcurrentTasks lower bound, DI reconfiguration
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing
import enum M3U8Falcon.Method

// MARK: - Test doubles

/// Concatenates the segment files in `segmentOrder` into the output file,
/// so tests can assert on the exact bytes (and order) that would reach FFmpeg.
private final class ConcatenatingVideoProcessor: VideoProcessorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _workDirs: [URL] = []
    var workDirs: [URL] { lock.lock(); defer { lock.unlock() }; return _workDirs }
    /// Optional delay to force overlapping tasks
    let delayNanoseconds: UInt64
    let failCombine: Bool

    init(delayNanoseconds: UInt64 = 0, failCombine: Bool = false) {
        self.delayNanoseconds = delayNanoseconds
        self.failCombine = failCombine
    }

    private func record(_ directory: URL) {
        lock.withLock { _workDirs.append(directory) }
    }

    func combineSegments(in directory: URL, outputFile: URL, segmentOrder: [String]?) async throws {
        record(directory)
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if failCombine { throw ProcessingError.conversionFailed("forced failure") }
        var output = Data()
        for name in segmentOrder ?? [] {
            output.append(try Data(contentsOf: directory.appendingPathComponent(name)))
        }
        try output.write(to: outputFile)
    }

    func decryptSegment(at url: URL, to outputURL: URL, keyURL: URL?) async throws {}

    func decryptAndCombineSegments(in directory: URL, with localM3U8FileName: String, outputFile: URL) async throws {
        record(directory)
        try Data("encrypted".utf8).write(to: outputFile)
    }
}

/// Records every temporary directory created through it.
private final class RecordingFileSystem: FileSystemServiceProtocol, @unchecked Sendable {
    private let base = DefaultFileSystemService()
    private let lock = NSLock()
    private var _created: [URL] = []
    var created: [URL] { lock.lock(); defer { lock.unlock() }; return _created }

    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try base.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }
    func fileExists(at url: URL) -> Bool { base.fileExists(at: url) }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }
    func createTemporaryDirectory(_ saltString: String?) throws -> URL {
        let url = try base.createTemporaryDirectory(saltString)
        lock.lock(); _created.append(url); lock.unlock()
        return url
    }
    func content(at url: URL) throws -> String { try base.content(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try base.contentsOfDirectory(at: url) }
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws {
        try base.copyItem(at: sourceURL, to: destinationURL)
    }
}

// MARK: - Helpers

private func makeTaskManager(
    network: MockNetworkClient,
    processor: VideoProcessorProtocol,
    fileSystem: FileSystemServiceProtocol,
    maxConcurrentTasks: Int = 3
) -> DefaultTaskManager {
    let configuration = DIConfiguration(maxConcurrentDownloads: 4, downloadTimeout: 5, resourceTimeout: 10)
    Logger.configure(.production())
    return DefaultTaskManager(
        downloader: DefaultM3U8Downloader(
            commandExecutor: NoopCommandExecutor(),
            configuration: configuration,
            networkClient: network,
            fileSystem: fileSystem
        ),
        parser: DefaultM3U8ParserService(),
        processor: processor,
        fileSystem: fileSystem,
        configuration: configuration,
        maxConcurrentTasks: maxConcurrentTasks,
        networkClient: network,
        logger: LoggerAdapter()
    )
}

private func makeOutputDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("M3U8FalconRegression_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func mediaSegments(_ result: M3U8ParserResult) -> [EXTINF] {
    if case .media(let playlist) = result { return playlist.tags.mediaSegments }
    return []
}

// MARK: - Parser

@Suite("Regression: playlist parsing")
struct ParsingRegressionTests {
    let parser = DefaultM3U8ParserService()
    let base = URL(string: "https://example.com/hls/")!

    @Test("CRLF line endings keep every segment URI")
    func crlfLineEndings() throws {
        let playlist = "#EXTM3U\r\n#EXT-X-TARGETDURATION:10\r\n#EXTINF:10.0,\r\na.ts\r\n#EXTINF:10.0,\r\nb.ts\r\n#EXT-X-ENDLIST\r\n"
        let segments = mediaSegments(try parser.parseContent(playlist, baseURL: base, type: .media))
        #expect(segments.map(\.uri) == ["a.ts", "b.ts"])
    }

    @Test("Old-Mac CR line endings and UTF-8 BOM are accepted")
    func crAndBOM() throws {
        let playlist = "\u{FEFF}#EXTM3U\r#EXT-X-TARGETDURATION:4\r#EXTINF:4,\rone.ts\r#EXTINF:4,\rtwo.ts\r"
        let segments = mediaSegments(try parser.parseContent(playlist, baseURL: base, type: .media))
        #expect(segments.map(\.uri) == ["one.ts", "two.ts"])
    }

    @Test("Tags between #EXTINF and the URI do not steal the URI")
    func tagsBetweenExtinfAndURI() throws {
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        #EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00Z
        first.ts
        #EXTINF:10.0,

        #EXT-X-DISCONTINUITY
        second.ts
        #EXT-X-ENDLIST
        """
        let segments = mediaSegments(try parser.parseContent(playlist, baseURL: base, type: .media))
        #expect(segments.map(\.uri) == ["first.ts", "second.ts"])
    }

    @Test("Key between #EXTINF and URI is still recognized")
    func keyBetweenExtinfAndURI() throws {
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.0,
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin"
        first.ts
        """
        let result = try parser.parseContent(playlist, baseURL: base, type: .media)
        guard case .media(let media) = result else { Issue.record("expected media"); return }
        #expect(media.tags.mediaSegments.map(\.uri) == ["first.ts"])
        #expect(media.tags.keySegments.count == 1)
    }
}

// MARK: - Segment resolution

@Suite("Regression: segment naming")
struct SegmentNamingRegressionTests {
    let base = URL(string: "https://cdn.example.com/v/")!

    private func playlist(_ uris: [String]) throws -> MediaPlaylist {
        let text = (["#EXTM3U", "#EXT-X-TARGETDURATION:4"] + uris.flatMap { ["#EXTINF:4,", $0] }).joined(separator: "\n")
        guard case .media(let media) = try DefaultM3U8ParserService()
            .parseContent(text, baseURL: base, type: .media) else {
            throw ProcessingError.noValidSegments()
        }
        return media
    }

    @Test("Segments sharing a remote file name get distinct local names")
    func duplicateRemoteNames() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist(["video.ts?part=1", "video.ts?part=2", "1/seg.ts", "2/seg.ts"]))
        #expect(Set(segments.map(\.localName)).count == 4)
        #expect(segments.map(\.localName) == [
            "segment_000000.ts", "segment_000001.ts", "segment_000002.ts", "segment_000003.ts",
        ])
        #expect(segments[0].url.absoluteString == "https://cdn.example.com/v/video.ts?part=1")
        #expect(segments[3].url.absoluteString == "https://cdn.example.com/v/2/seg.ts")
    }

    @Test("Local names keep safe extensions and never contain path separators")
    func unsafeRemoteNames() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist(["init.m4s", "x/..", "a%2F..%2Fb.ts", "weird.ex$t"]))
        #expect(segments[0].localName == "segment_000000.m4s")
        for segment in segments {
            #expect(!segment.localName.contains("/"))
            #expect(!segment.localName.contains(".."))
        }
        #expect(segments[3].localName == "segment_000003.ts")
    }

    @Test("Unescaped spaces are resolved instead of silently dropped")
    func spacesInURI() throws {
        let segments = try DefaultTaskManager.resolveSegments(of: try playlist(["my clip 1.ts"]))
        #expect(segments.count == 1)
        #expect(segments[0].url.absoluteString == "https://cdn.example.com/v/my%20clip%201.ts")
    }

    @Test("Relative key URI is made absolute in the local playlist")
    func absolutizeKeyURI() {
        let line = #"#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.bin",IV=0x01"#
        let rewritten = DefaultTaskManager.absolutizingURIAttribute(in: line, baseURL: base)
        #expect(rewritten == #"#EXT-X-KEY:METHOD=AES-128,URI="https://cdn.example.com/v/keys/k1.bin",IV=0x01"#)
        let absolute = #"#EXT-X-KEY:METHOD=AES-128,URI="https://other.example/k""#
        #expect(DefaultTaskManager.absolutizingURIAttribute(in: absolute, baseURL: base) == absolute)
    }
}

// MARK: - Task manager

@Suite("Regression: task manager")
struct TaskManagerRegressionTests {

    /// Registers a playlist whose segments all share the remote name `video.ts`.
    private func registerCollidingPlaylist(
        on network: MockNetworkClient, host: String, payloads: [String]
    ) -> URL {
        let playlistURL = URL(string: "https://\(host)/hls/index.m3u8")!
        var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:4"]
        for (index, payload) in payloads.enumerated() {
            lines += ["#EXTINF:4,", "video.ts?part=\(index)"]
            network.registerSuccess(
                url: URL(string: "https://\(host)/hls/video.ts?part=\(index)")!,
                data: Data(payload.utf8))
        }
        lines.append("#EXT-X-ENDLIST")
        // CRLF on purpose: real-world servers do this
        network.registerSuccess(url: playlistURL, data: Data(lines.joined(separator: "\r\n").utf8))
        return playlistURL
    }

    private func request(_ url: URL, to dir: URL, name: String) -> TaskRequest {
        TaskRequest(url: url, baseUrl: nil, savedDirectory: dir, fileName: name, method: .web, verbose: false)
    }

    @Test("Segments with the same remote name are all kept, in playlist order")
    func noSegmentCollisions() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "a.test", payloads: ["A", "B", "C"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())
        try await manager.createTask(request(url, to: output, name: "out"))

        let data = try Data(contentsOf: output.appendingPathComponent("out.mp4"))
        #expect(String(decoding: data, as: UTF8.self) == "ABC")
    }

    @Test("Concurrent tasks use separate working directories and do not mix segments")
    func concurrentTasksAreIsolated() async throws {
        let network = MockNetworkClient()
        let url1 = registerCollidingPlaylist(on: network, host: "one.test", payloads: ["1a", "1b", "1c"])
        let url2 = registerCollidingPlaylist(on: network, host: "two.test", payloads: ["2a", "2b"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let fileSystem = RecordingFileSystem()
        let processor = ConcatenatingVideoProcessor(delayNanoseconds: 100_000_000)
        let manager = makeTaskManager(network: network, processor: processor, fileSystem: fileSystem)

        async let first: Void = manager.createTask(request(url1, to: output, name: "first"))
        async let second: Void = manager.createTask(request(url2, to: output, name: "second"))
        _ = try await (first, second)

        let firstData = try Data(contentsOf: output.appendingPathComponent("first.mp4"))
        let secondData = try Data(contentsOf: output.appendingPathComponent("second.mp4"))
        #expect(String(decoding: firstData, as: UTF8.self) == "1a1b1c")
        #expect(String(decoding: secondData, as: UTF8.self) == "2a2b")
        #expect(Set(processor.workDirs).count == 2, "each task must combine in its own directory")
        for dir in fileSystem.created {
            #expect(!FileManager.default.fileExists(atPath: dir.path), "temp dir not cleaned: \(dir.path)")
        }
    }

    @Test("Concurrent downloads of the same URL never share a working directory")
    func sameURLConcurrentTasks() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "same.test", payloads: ["s1", "s2", "s3"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let fileSystem = RecordingFileSystem()
        let processor = ConcatenatingVideoProcessor(delayNanoseconds: 50_000_000)
        let manager = makeTaskManager(network: network, processor: processor, fileSystem: fileSystem)

        async let first: Void = manager.createTask(request(url, to: output, name: "copy1"))
        async let second: Void = manager.createTask(request(url, to: output, name: "copy2"))
        _ = try await (first, second)

        for name in ["copy1.mp4", "copy2.mp4"] {
            let data = try Data(contentsOf: output.appendingPathComponent(name))
            #expect(String(decoding: data, as: UTF8.self) == "s1s2s3", "\(name) is corrupted")
        }
        #expect(Set(fileSystem.created).count == 2, "same URL must still get two directories")
    }

    @Test("Temporary directories are unique even for the same salt")
    func uniqueTemporaryDirectories() throws {
        let fileSystem = DefaultFileSystemService()
        let dirs = try (0..<50).map { _ in try fileSystem.createTemporaryDirectory("https://same.test/index.m3u8") }
        defer { dirs.forEach { try? FileManager.default.removeItem(at: $0) } }
        #expect(Set(dirs).count == 50)
    }

    @Test("Working directory is removed when the task fails")
    func cleanupOnFailure() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "fail.test", payloads: ["x", "y"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let fileSystem = RecordingFileSystem()
        let manager = makeTaskManager(
            network: network,
            processor: ConcatenatingVideoProcessor(failCombine: true),
            fileSystem: fileSystem)

        await #expect(throws: ProcessingError.self) {
            try await manager.createTask(request(url, to: output, name: "never"))
        }
        #expect(fileSystem.created.count == 1)
        for dir in fileSystem.created {
            #expect(!FileManager.default.fileExists(atPath: dir.path), "temp dir leaked: \(dir.path)")
        }
    }

    @Test("Existing output files are never overwritten and failures are not reported as success")
    func uniqueOutputNames() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "dup.test", payloads: ["new"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        try Data("old".utf8).write(to: output.appendingPathComponent("clip.mp4"))
        try Data("old1".utf8).write(to: output.appendingPathComponent("clip_1.mp4"))

        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())
        try await manager.createTask(request(url, to: output, name: "clip"))

        #expect(try String(contentsOf: output.appendingPathComponent("clip.mp4"), encoding: .utf8) == "old")
        #expect(try String(contentsOf: output.appendingPathComponent("clip_1.mp4"), encoding: .utf8) == "old1")
        #expect(try String(contentsOf: output.appendingPathComponent("clip_2.mp4"), encoding: .utf8) == "new")
    }

    @Test("maxConcurrentTasks of 0 still allows one task")
    func zeroMaxConcurrentTasks() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "zero.test", payloads: ["z"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(),
            fileSystem: DefaultFileSystemService(), maxConcurrentTasks: 0)
        try await manager.createTask(request(url, to: output, name: "z"))
        #expect(FileManager.default.fileExists(atPath: output.appendingPathComponent("z.mp4").path))
    }
}

// MARK: - Dependency injection

@Suite("Regression: dependency injection")
struct DependencyInjectionRegressionTests {

    @Test("Reconfiguring the container replaces cached singletons")
    func reconfigureReplacesSingletons() throws {
        let container = DependencyContainer()
        container.configure(with: DIConfiguration(maxConcurrentDownloads: 8, logLevel: .none))
        #expect(try container.resolve(DIConfiguration.self).maxConcurrentDownloads == 8)
        let firstManager = try container.resolve(TaskManagerProtocol.self) as AnyObject  // keep alive

        container.configure(with: DIConfiguration(maxConcurrentDownloads: 2, logLevel: .none))
        #expect(try container.resolve(DIConfiguration.self).maxConcurrentDownloads == 2)
        let secondManager = try container.resolve(TaskManagerProtocol.self) as AnyObject
        #expect(ObjectIdentifier(firstManager) != ObjectIdentifier(secondManager))
    }

    @Test("Singletons are still cached between resolutions")
    func singletonsStillCached() throws {
        let container = DependencyContainer()
        container.configure(with: DIConfiguration(logLevel: .none))
        let a = ObjectIdentifier(try container.resolve(TaskManagerProtocol.self) as AnyObject)
        let b = ObjectIdentifier(try container.resolve(TaskManagerProtocol.self) as AnyObject)
        #expect(a == b)
    }

    @Test("Low download concurrency still allows a task to run")
    func lowConcurrencyStillAllowsTasks() async throws {
        let container = DependencyContainer()
        container.configure(with: DIConfiguration(maxConcurrentDownloads: 1, logLevel: .none))
        let manager = try container.resolve(TaskManagerProtocol.self) as? DefaultTaskManager
        let metrics = await manager?.getPerformanceMetrics()
        #expect(metrics != nil)
        // Before the fix maxConcurrentTasks became 0 and every createTask was rejected.
        // A local file that does not exist must fail for that reason, not for the limit.
        do {
            try await manager?.createTask(TaskRequest(
                url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).m3u8"),
                baseUrl: nil,
                savedDirectory: FileManager.default.temporaryDirectory,
                fileName: nil,
                method: .local,
                verbose: false))
            Issue.record("expected failure for missing file")
        } catch let error as ProcessingError {
            #expect(error.code != 4004, "rejected by concurrency limit: \(error.message)")
        } catch {
            // Any non-limit error is fine
        }
    }
}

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
        let files: [URL]
        if let segmentOrder, !segmentOrder.isEmpty {
            files = segmentOrder.map { directory.appendingPathComponent($0) }
        } else {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { ["ts", "m4s"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            guard !files.isEmpty else { throw ProcessingError.noValidSegments() }
        }
        var output = Data()
        for file in files {
            output.append(try Data(contentsOf: file))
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

    @Test("Dangling or consecutive #EXTINF lines do not swallow following tags as URIs")
    func danglingAndConsecutiveExtinf() throws {
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXTINF:10.000,
        https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7
        #EXTINF:10.000,
        #EXTINF:10.000,
        https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27
        #EXTINF:10.000,
        #EXT-X-ENDLIST
        """
        let result = try parser.parseContent(playlist, baseURL: base, type: .media)
        guard case .media(let media) = result else { Issue.record("expected media"); return }
        #expect(media.tags.mediaSegments.map(\.uri) == [
            "https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7",
            "https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27"
        ])
        #expect(media.tags.endListTag != nil, "#EXT-X-ENDLIST must not be swallowed by a preceding dangling #EXTINF")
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

    @Test("Default mode keeps original remote file names")
    func defaultModeKeepsRemoteNames() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist([
                "fileSequence0.ts",
                "fileSequence1.ts",
                "https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7"
            ]),
            mode: .default
        )
        #expect(segments.map(\.localName) == [
            "fileSequence0.ts",
            "fileSequence1.ts",
            "3476b235b6814f2ca9b155b4b8606fe7"
        ])
    }

    @Test("Sequential mode gives segments sharing a remote file name distinct local names")
    func duplicateRemoteNames() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist(["video.ts?part=1", "video.ts?part=2", "1/seg.ts", "2/seg.ts"]),
            mode: .sequential
        )
        #expect(Set(segments.map(\.localName)).count == 4)
        #expect(segments.map(\.localName) == [
            "segment_000000.ts", "segment_000001.ts", "segment_000002.ts", "segment_000003.ts",
        ])
        #expect(segments[0].url.absoluteString == "https://cdn.example.com/v/video.ts?part=1")
        #expect(segments[3].url.absoluteString == "https://cdn.example.com/v/2/seg.ts")
    }

    @Test("Sequential mode local names keep safe extensions and never contain path separators")
    func unsafeRemoteNames() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist(["init.m4s", "x/..", "a%2F..%2Fb.ts", "weird.ex$t"]),
            mode: .sequential
        )
        #expect(segments[0].localName == "segment_000000.m4s")
        for segment in segments {
            #expect(!segment.localName.contains("/"))
            #expect(!segment.localName.contains(".."))
        }
        #expect(segments[3].localName == "segment_000003.ts")
    }

    @Test("Sequential mode normalizes extensionless UUIDs and disguised non-media extensions to .ts")
    func extensionlessAndDisguisedExtensions() throws {
        let segments = try DefaultTaskManager.resolveSegments(
            of: try playlist([
                "https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7",
                "https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27",
                "https://cdn.example.com/obj/disguised.jpg",
                "https://cdn.example.com/obj/seg_v1.2",
                "https://cdn.example.com/obj/audio.aac"
            ]),
            mode: .sequential
        )
        #expect(segments.map(\.localName) == [
            "segment_000000.ts",
            "segment_000001.ts",
            "segment_000002.ts",
            "segment_000003.ts",
            "segment_000004.aac"
        ])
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

    private func request(
        _ url: URL, to dir: URL, name: String,
        mode: DownloadMode = .sequential, keepTempFiles: Bool = false
    ) -> TaskRequest {
        TaskRequest(
            url: url, baseUrl: nil, savedDirectory: dir, fileName: name,
            method: .web, verbose: false, mode: mode, keepTempFiles: keepTempFiles
        )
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

    @Test("Extensionless non-numbered UUID segments combine in playlist order even with trailing #EXTINF")
    func extensionlessNonNumberedUUIDPlaylist() async throws {
        let network = MockNetworkClient()
        let playlistURL = URL(string: "https://uuid.example.test/playlist.m3u8")!
        // Lexically "00bc7d8a..." < "3476b235..." < "e57225ac...", so filename sort would scramble order.
        let entries: [(String, String)] = [
            ("https://uuid.example.test/media/3476b235b6814f2ca9b155b4b8606fe7", "SEG1-"),
            ("https://uuid.example.test/media/00bc7d8a24154bedbef8bb2bcd321b27", "SEG2-"),
            ("https://uuid.example.test/media/e57225ac21744464ba40d7e62e3606b5", "SEG3")
        ]
        for (uri, payload) in entries {
            network.registerSuccess(url: URL(string: uri)!, data: Data(payload.utf8))
        }
        let playlist = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXT-X-ALLOW-CACHE:YES
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-VERSION:3
        #EXT-X-MEDIA-SEQUENCE:1
        #EXTINF:10.000,
        \(entries[0].0)
        #EXTINF:10.000,
        \(entries[1].0)
        #EXTINF:bad,
        https://uuid.example.test/media/ignored
        #EXTINF:10.000,
        \(entries[2].0)
        #EXTINF:10.000,
        #EXT-X-ENDLIST
        """
        network.registerSuccess(url: playlistURL, data: Data(playlist.utf8))

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let manager = makeTaskManager(
            network: network,
            processor: ConcatenatingVideoProcessor(),
            fileSystem: DefaultFileSystemService()
        )
        // Scheme 1a (.default) saves extensionless files without .ts and throws 4008 when scanning .ts files
        do {
            try await manager.createTask(request(playlistURL, to: output, name: "uuid-default", mode: .default))
            Issue.record("Expected default mode to reject extensionless segments with 4008")
        } catch let error as ProcessingError {
            #expect(error.code == 4008)
            #expect(error.recoverySuggestion?.contains("--mode 2b") == true)
            #expect(error.recoverySuggestion?.contains("--mode 1b") == true)
        }

        // Combo 1b (original remote filenames + playlist order combine) keeps original UUID names and succeeds!
        let fs1b = RecordingFileSystem()
        let manager1b = makeTaskManager(
            network: network,
            processor: ConcatenatingVideoProcessor(),
            fileSystem: fs1b
        )
        try await manager1b.createTask(request(
            playlistURL, to: output, name: "uuid-1b",
            mode: DownloadMode(download: .original, combine: .playlist),
            keepTempFiles: true
        ))
        defer { fs1b.created.forEach { try? FileManager.default.removeItem(at: $0) } }
        let combined1b = try Data(contentsOf: output.appendingPathComponent("uuid-1b.mp4"))
        #expect(String(decoding: combined1b, as: UTF8.self) == "SEG1-SEG2-SEG3")
        let workDir1b = try #require(fs1b.created.first)
        #expect(FileManager.default.fileExists(atPath: workDir1b.appendingPathComponent("3476b235b6814f2ca9b155b4b8606fe7").path))
        #expect(FileManager.default.fileExists(atPath: workDir1b.appendingPathComponent("00bc7d8a24154bedbef8bb2bcd321b27").path))

        // Combo 1b rejects colliding basenames (video.ts?part=0, video.ts?part=1) upfront
        let collidingURL = registerCollidingPlaylist(on: network, host: "collide1b.test", payloads: ["X", "Y"])
        await #expect(throws: ProcessingError.self) {
            try await manager.createTask(request(
                collidingURL, to: output, name: "collide-1b",
                mode: DownloadMode(download: .original, combine: .playlist)
            ))
        }

        // Scheme 2b (.sequential) renames to segment_NNNNNN.ts and combines strictly in M3U8 playlist order
        try await manager.createTask(request(playlistURL, to: output, name: "uuid-vod", mode: .sequential))

        let combined = try Data(contentsOf: output.appendingPathComponent("uuid-vod.mp4"))
        #expect(String(decoding: combined, as: UTF8.self) == "SEG1-SEG2-SEG3")
    }

    @Test("Default mode saves original segment filenames and keepTempFiles retains the temporary directory")
    func defaultModeAndKeepTempFiles() async throws {
        let network = MockNetworkClient()
        let playlistURL = URL(string: "https://classic.test/hls/index.m3u8")!
        network.registerSuccess(url: playlistURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4,
        seg_2.ts
        #EXTINF:4,
        seg_10.ts
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://classic.test/hls/seg_2.ts")!, data: Data("TWO-".utf8))
        network.registerSuccess(url: URL(string: "https://classic.test/hls/seg_10.ts")!, data: Data("TEN".utf8))

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let fileSystem = RecordingFileSystem()
        let manager = makeTaskManager(
            network: network,
            processor: ConcatenatingVideoProcessor(),
            fileSystem: fileSystem
        )
        try await manager.createTask(
            request(playlistURL, to: output, name: "classic", mode: .default, keepTempFiles: true)
        )
        defer { fileSystem.created.forEach { try? FileManager.default.removeItem(at: $0) } }

        let combined = try Data(contentsOf: output.appendingPathComponent("classic.mp4"))
        #expect(String(decoding: combined, as: UTF8.self) == "TWO-TEN")
        let workDir = try #require(fileSystem.created.first)
        #expect(FileManager.default.fileExists(atPath: workDir.path), "keepTempFiles must retain workDir")
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("seg_2.ts").path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("seg_10.ts").path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.localM3U8).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.fileList).path))
    }

    @Test("keepTempFiles retains master_file.m3u8, local_file.m3u8, local_file_reformatted.m3u8, decryption_key.key, and file_list.txt")
    func keepTempRetainsAllIntermediateFiles() async throws {
        let network = MockNetworkClient()
        let masterURL = URL(string: "https://keepall.test/hls/master.m3u8")!
        let mediaURL = URL(string: "https://keepall.test/hls/sub/index.m3u8")!
        let keyURL = URL(string: "https://keepall.test/hls/keys/secret.key")!
        let segURL = URL(string: "https://keepall.test/hls/sub/9f8e7d6c5b4a3210")!

        let keyBytes = Data(repeating: 0x11, count: 16)
        // AES-128-CBC ciphertext for "first segment" with key = 0x11*16, IV = sequence 0
        let cipherBytes = Data(hexString: "ac2aae75c9153df5a2237d7f004419b6")!

        network.registerSuccess(url: masterURL, data: Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720
        sub/index.m3u8
        """.utf8))
        network.registerSuccess(url: mediaURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="../keys/secret.key"
        #EXTINF:4.0,
        9f8e7d6c5b4a3210
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: keyURL, data: keyBytes)
        network.registerSuccess(url: segURL, data: cipherBytes)

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }

        let fileSystem = RecordingFileSystem()
        let manager = makeTaskManager(
            network: network,
            processor: ConcatenatingVideoProcessor(),
            fileSystem: fileSystem
        )
        let handle = await manager.startTask(
            request(masterURL, to: output, name: "enc-keep", mode: .sequential, keepTempFiles: true)
        )
        let summary = try await handle.result()
        defer { fileSystem.created.forEach { try? FileManager.default.removeItem(at: $0) } }

        let workDir = try #require(fileSystem.created.first)
        #expect(summary.tempDirectoryURL == workDir)
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.masterM3U8).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.localM3U8).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.decryptionKey).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent(Constants.FileNames.fileList).path))
        #expect(FileManager.default.fileExists(atPath: workDir.appendingPathComponent("segment_000000.ts").path))

        // Verify contents of retained files
        let originalM3U8 = try String(contentsOf: workDir.appendingPathComponent(Constants.FileNames.localM3U8), encoding: .utf8)
        #expect(originalM3U8.contains("9f8e7d6c5b4a3210"))
        #expect(originalM3U8.contains("../keys/secret.key"))

        let reformattedM3U8 = try String(contentsOf: workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted), encoding: .utf8)
        #expect(reformattedM3U8.contains("segment_000000.ts"))
        #expect(reformattedM3U8.contains("URI=\"\(Constants.FileNames.decryptionKey)\""))

        let savedKey = try Data(contentsOf: workDir.appendingPathComponent(Constants.FileNames.decryptionKey))
        #expect(savedKey == keyBytes)

        let fileList = try String(contentsOf: workDir.appendingPathComponent(Constants.FileNames.fileList), encoding: .utf8)
        #expect(fileList.contains("file 'segment_000000.ts'"))
    }

    @Test("Default mode fails when original segment filenames collide")
    func defaultModeRejectsFilenameCollisions() async throws {
        let network = MockNetworkClient()
        let url = registerCollidingPlaylist(on: network, host: "collide.test", payloads: ["A", "B"])
        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())

        do {
            try await manager.createTask(request(url, to: output, name: "collide", mode: .default))
            Issue.record("expected a filename collision error")
        } catch let error as ProcessingError {
            #expect(error.code == 4002)
            #expect(error.message.contains("collide"))
        }
    }

    @Test("Local playlists copy local segment files instead of issuing HTTP requests")
    func localPlaylistCopiesLocalSegments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LocalSeg_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("ONE".utf8).write(to: dir.appendingPathComponent("a.ts"))
        try Data("TWO".utf8).write(to: dir.appendingPathComponent("b.ts"))
        let playlist = dir.appendingPathComponent("index.m3u8")
        try """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4,
        a.ts
        #EXTINF:4,
        b.ts
        #EXT-X-ENDLIST
        """.write(to: playlist, atomically: true, encoding: .utf8)

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeTaskManager(
            network: MockNetworkClient(), processor: ConcatenatingVideoProcessor(),
            fileSystem: DefaultFileSystemService())
        try await manager.createTask(TaskRequest(
            url: playlist, savedDirectory: output, fileName: "local", method: .local, mode: .sequential))
        let data = try Data(contentsOf: output.appendingPathComponent("local.mp4"))
        #expect(String(decoding: data, as: UTF8.self) == "ONETWO")
    }

    @Test("EXT-X-MAP initialization sections are downloaded and prepended")
    func mapInitializationIsPrepended() async throws {
        let network = MockNetworkClient()
        let playlistURL = URL(string: "https://map.test/hls/index.m3u8")!
        network.registerSuccess(url: playlistURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4,
        a.ts
        #EXTINF:4,
        b.ts
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://map.test/hls/init.mp4")!, data: Data("INIT".utf8))
        network.registerSuccess(url: URL(string: "https://map.test/hls/a.ts")!, data: Data("A".utf8))
        network.registerSuccess(url: URL(string: "https://map.test/hls/b.ts")!, data: Data("B".utf8))

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())
        try await manager.createTask(request(playlistURL, to: output, name: "mapped"))
        let data = try Data(contentsOf: output.appendingPathComponent("mapped.mp4"))
        #expect(String(decoding: data, as: UTF8.self) == "INITAINITB")
    }

    @Test("EXT-X-BYTERANGE segments are sliced from a shared resource")
    func byteRangeSegmentsAreSliced() async throws {
        let network = MockNetworkClient()
        let playlistURL = URL(string: "https://range.test/hls/index.m3u8")!
        network.registerSuccess(url: playlistURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXTINF:4,
        #EXT-X-BYTERANGE:4@0
        media.bin
        #EXTINF:4,
        #EXT-X-BYTERANGE:4
        media.bin
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://range.test/hls/media.bin")!, data: Data("AAAABBBB".utf8))

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())
        try await manager.createTask(request(playlistURL, to: output, name: "ranged"))
        let data = try Data(contentsOf: output.appendingPathComponent("ranged.mp4"))
        #expect(String(decoding: data, as: UTF8.self) == "AAAABBBB")
        let mediaRequests = network.requests.filter { $0.url?.lastPathComponent == "media.bin" }
        #expect(mediaRequests.count == 1, "shared BYTERANGE resource must be fetched once")
    }

    @Test("Custom key rewrite leaves METHOD=NONE lines unchanged")
    func customKeyRewriteKeepsMethodNone() async throws {
        let network = MockNetworkClient()
        let playlistURL = URL(string: "https://none.test/hls/index.m3u8")!
        let keyBytes = Data(repeating: 0x11, count: 16)
        let cipher = Data(hexString: "ac2aae75c9153df5a2237d7f004419b6")!
        network.registerSuccess(url: playlistURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="k"
        #EXTINF:4,
        a.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4,
        b.ts
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://none.test/hls/a.ts")!, data: cipher)
        network.registerSuccess(url: URL(string: "https://none.test/hls/b.ts")!, data: Data("clear".utf8))
        network.registerSuccess(url: URL(string: "https://none.test/hls/k")!, data: keyBytes)

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let fileSystem = RecordingFileSystem()
        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: fileSystem)
        try await manager.createTask(TaskRequest(
            url: playlistURL, savedDirectory: output, fileName: "none", method: .web,
            decryptionStrategy: .customAES128(key: String(repeating: "11", count: 16), iv: nil),
            mode: .sequential, keepTempFiles: true))
        defer { fileSystem.created.forEach { try? FileManager.default.removeItem(at: $0) } }

        let data = try Data(contentsOf: output.appendingPathComponent("none.mp4"))
        #expect(String(decoding: data, as: UTF8.self) == "first segmentclear")
        let workDir = try #require(fileSystem.created.first)
        let reformatted = try String(
            contentsOf: workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted), encoding: .utf8)
        #expect(reformatted.contains("#EXT-X-KEY:METHOD=NONE"))
        #expect(reformatted.contains("URI=\"\(Constants.FileNames.decryptionKey)\""))
    }

    @Test("Single-file implicit BYTERANGE with EXT-X-MAP and unencrypted MAP before EXT-X-KEY")
    func singleFileMapByteRangeAndUnencryptedMapBeforeKey() async throws {
        let network = MockNetworkClient()
        // 1. Implicit BYTERANGE on EXT-X-MAP followed by implicit BYTERANGE segments on the same resource
        let singleFileURL = URL(string: "https://singlemap.test/hls/index.m3u8")!
        network.registerSuccess(url: singleFileURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MAP:URI="main.mp4",BYTERANGE="4"
        #EXTINF:4,
        #EXT-X-BYTERANGE:4
        main.mp4
        #EXTINF:4,
        #EXT-X-BYTERANGE:4
        main.mp4
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://singlemap.test/hls/main.mp4")!, data: Data("INITAAAABBBB".utf8))

        // 2. Unencrypted EXT-X-MAP preceding EXT-X-KEY + AES-128 encrypted .m4s segment in default (1a) mode
        let encMapURL = URL(string: "https://encmap.test/hls/index.m3u8")!
        let keyBytes = Data(repeating: 0x11, count: 16)
        let cipherSeg = Data(hexString: "ac2aae75c9153df5a2237d7f004419b6")! // "first segment"
        network.registerSuccess(url: encMapURL, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="k.key"
        #EXTINF:4,
        seg0.m4s
        #EXT-X-ENDLIST
        """.utf8))
        network.registerSuccess(url: URL(string: "https://encmap.test/hls/init.mp4")!, data: Data("MOOV-".utf8))
        network.registerSuccess(url: URL(string: "https://encmap.test/hls/k.key")!, data: keyBytes)
        network.registerSuccess(url: URL(string: "https://encmap.test/hls/seg0.m4s")!, data: cipherSeg)

        let output = try makeOutputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeTaskManager(
            network: network, processor: ConcatenatingVideoProcessor(), fileSystem: DefaultFileSystemService())

        try await manager.createTask(request(singleFileURL, to: output, name: "single-fmp4", mode: .sequential))
        let singleData = try Data(contentsOf: output.appendingPathComponent("single-fmp4.mp4"))
        #expect(String(decoding: singleData, as: UTF8.self) == "INITAAAAINITBBBB")

        try await manager.createTask(request(encMapURL, to: output, name: "enc-fmp4", mode: .default))
        let encData = try Data(contentsOf: output.appendingPathComponent("enc-fmp4.mp4"))
        #expect(String(decoding: encData, as: UTF8.self) == "MOOV-first segment")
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
        let firstResolved = ObjectIdentifier(try container.resolve(TaskManagerProtocol.self) as AnyObject)
        let secondResolved = ObjectIdentifier(try container.resolve(TaskManagerProtocol.self) as AnyObject)
        #expect(firstResolved == secondResolved)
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

// MARK: - Segment Sanitizer (Mode 3)

@Suite("Segment sanitizer (Mode 3 disguised headers)")
struct SegmentSanitizerTests {

    /// Builds `count` valid 188-byte MPEG-TS packets starting with PAT PID 0x0000.
    private func makeTSStream(packets count: Int = 5) -> Data {
        var data = Data()
        data.reserveCapacity(count * 188)
        for index in 0..<count {
            var packet = [UInt8](repeating: 0xFF, count: 188)
            packet[0] = 0x47
            packet[1] = 0x40 // payload_unit_start_indicator = 1, TEI = 0, PID high = 0
            packet[2] = UInt8(index & 0xFF)
            packet[3] = 0x10 // adaptation_field_control = 0b01 (payload only)
            data.append(contentsOf: packet)
        }
        return data
    }

    @Test("Detects and strips 58-byte 1x1 BMP header, PNG header, and GIF89a header (byte 0 == 0x47)")
    func stripsDisguisedImageHeaders() throws {
        let ts = makeTSStream(packets: 5)

        // 1. Exact 58-byte 1x1 BMP header from ibyteimg.com
        let bmpHeader = Data(hexString:
            "424d3a00000000000000360000002800" +
            "00000100000001000000010018000000" +
            "000004000000130b0000130b00000000" +
            "00000000000000000000"
        )!
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: bmpHeader + ts) == 58)

        // 2. PNG signature + dummy chunk bytes
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: UInt8(0x00), count: 60))
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: pngHeader + ts) == 68)

        // 3. GIF89a starts with ASCII 'G' (0x47) — must not be mistaken for a TS packet at offset 0
        let gifHeader = Data("GIF89a".utf8) + Data(repeating: 0x00, count: 37)
        #expect(gifHeader[0] == 0x47)
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: gifHeader + ts) == 43)

        // Verify in-place file sanitization
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("sanitizer_\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        try (bmpHeader + ts).write(to: tempFile)

        let stripped = try SegmentSanitizer.sanitizeSegmentFileIfNeeded(at: tempFile)
        #expect(stripped == 58)
        #expect(try Data(contentsOf: tempFile) == ts)
        // Second call on already-clean file is a no-op
        #expect(try SegmentSanitizer.sanitizeSegmentFileIfNeeded(at: tempFile) == 0)
    }

    @Test("Leaves clean MPEG-TS, fMP4 boxes, and ADTS/ID3 audio untouched")
    func preservesCleanMediaContainers() {
        let ts = makeTSStream(packets: 5)
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: ts) == nil)

        // fMP4 'styp' box
        var fmp4 = Data([0x00, 0x00, 0x00, 0x18]) + Data("stypmsdh".utf8) + Data(repeating: 0, count: 400)
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: fmp4) == nil)

        // Raw ADTS AAC
        fmp4 = Data([0xFF, 0xF1, 0x50, 0x80]) + Data(repeating: 0xAA, count: 400)
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: fmp4) == nil)

        // ID3v2 + ADTS AAC
        let id3 = Data("ID3".utf8) + Data([0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xF1])
            + Data(repeating: 0x55, count: 400)
        #expect(SegmentSanitizer.mpegTSPayloadOffset(in: id3) == nil)
    }
}

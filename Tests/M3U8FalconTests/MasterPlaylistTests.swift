//
//  MasterPlaylistTests.swift
//  M3U8FalconTests
//
//  Master playlist support: type detection, attribute parsing,
//  variant selection and end-to-end download through a master URL.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing
import enum M3U8Falcon.Method

// MARK: - Helpers

/// Concatenates segments in playlist order so tests can assert on the bytes.
private struct ConcatProcessor: VideoProcessorProtocol {
    func combineSegments(in directory: URL, outputFile: URL, segmentOrder: [String]?) async throws {
        let files: [URL]
        if let segmentOrder, !segmentOrder.isEmpty {
            files = segmentOrder.map { directory.appendingPathComponent($0) }
        } else {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "ts" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        var data = Data()
        for file in files {
            data.append(try Data(contentsOf: file))
        }
        try data.write(to: outputFile)
    }
    func decryptSegment(at url: URL, to outputURL: URL, keyURL: URL?) async throws {}
    func decryptAndCombineSegments(in directory: URL, with localM3U8FileName: String, outputFile: URL) async throws {}
}

private func makeManager(network: MockNetworkClient) -> DefaultTaskManager {
    let configuration = DIConfiguration(maxConcurrentDownloads: 4, downloadTimeout: 5, resourceTimeout: 10)
    let fileSystem = DefaultFileSystemService()
    Logger.configure(.production())
    return DefaultTaskManager(
        downloader: DefaultM3U8Downloader(
            commandExecutor: NoopCommandExecutor(), configuration: configuration,
            networkClient: network, fileSystem: fileSystem),
        parser: DefaultM3U8ParserService(),
        processor: ConcatProcessor(),
        fileSystem: fileSystem,
        configuration: configuration,
        maxConcurrentTasks: 3,
        networkClient: network,
        logger: LoggerAdapter()
    )
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MasterPlaylistTests_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private let masterText = """
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-STREAM-INF:BANDWIDTH=800000,CODECS="avc1.4d401e,mp4a.40.2",RESOLUTION=640x360
360p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=5000000,CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1920x1080,FRAME-RATE=30.000
1080p/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2500000,CODECS="avc1.4d401f,mp4a.40.2",RESOLUTION=1280x720
720p/index.m3u8
"""

private func mediaText(segments: Int) -> String {
    var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:4"]
    for index in 0..<segments { lines += ["#EXTINF:4,", "seg\(index).ts"] }
    lines.append("#EXT-X-ENDLIST")
    return lines.joined(separator: "\n")
}

private func parseMaster(_ text: String, base: URL = URL(string: "https://cdn.test/show/master.m3u8")!) throws -> MasterPlaylist {
    let result = try DefaultM3U8ParserService()
        .parseContent(text, baseURL: base.deletingLastPathComponent(), type: .master)
    guard case .master(let master) = result else {
        throw ProcessingError.noUsableVariant()
    }
    return master
}

// MARK: - Parsing & selection

@Suite("Master playlist: parsing and selection")
struct MasterPlaylistParsingTests {

    @Test("Playlist type detection")
    func detection() {
        #expect(M3U8Parser.detectPlaylistType(masterText) == .master)
        #expect(M3U8Parser.detectPlaylistType(masterText.replacingOccurrences(of: "\n", with: "\r\n")) == .master)
        #expect(M3U8Parser.detectPlaylistType(mediaText(segments: 2)) == .media)
        #expect(M3U8Parser.detectPlaylistType("") == .media)
    }

    @Test("Quoted attribute values may contain commas")
    func quotedCommas() throws {
        let master = try parseMaster(masterText)
        #expect(master.tags.streamTags.count == 3)
        let first = try #require(master.tags.streamTags.first)
        #expect(first.attributes["CODECS"] == "avc1.4d401e,mp4a.40.2")
        #expect(first.resolution == "640x360")
        #expect(first.uri == "360p/index.m3u8")
        #expect(master.tags.streamTags[1].attributes["FRAME-RATE"] == "30.000")
    }

    @Test("Key URI containing a comma is kept intact")
    func keyURIWithComma() throws {
        let text = """
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="https://k.test/key?ids=1,2",IV=0x00000000000000000000000000000001
        #EXTINF:4,
        a.ts
        """
        let result = try DefaultM3U8ParserService()
            .parseContent(text, baseURL: URL(string: "https://k.test/")!, type: .media)
        guard case .media(let media) = result else { Issue.record("expected media"); return }
        let key = try #require(media.tags.keySegments.first)
        #expect(key.uri == "https://k.test/key?ids=1,2")
        #expect(key.method == "AES-128")
    }

    @Test("RESOLUTION is optional (audio-only variants are kept)")
    func resolutionOptional() throws {
        let master = try parseMaster("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=64000,CODECS="mp4a.40.2"
        audio/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360
        360p/index.m3u8
        """)
        #expect(master.tags.streamTags.count == 2)
        #expect(master.preferredVariant(for: .lowest)?.uri == "audio/index.m3u8")
    }

    @Test("Variant selection by quality")
    func selection() throws {
        let master = try parseMaster(masterText)
        #expect(master.preferredVariant(for: .highest)?.uri == "1080p/index.m3u8")
        #expect(master.preferredVariant(for: .auto)?.uri == "1080p/index.m3u8")
        #expect(master.preferredVariant(for: .lowest)?.uri == "360p/index.m3u8")
    }

    @Test("Equal bandwidth is broken by resolution")
    func tieBreak() throws {
        let master = try parseMaster("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720
        hd.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360
        sd.m3u8
        """)
        #expect(master.preferredVariant(for: .highest)?.uri == "hd.m3u8")
        #expect(master.preferredVariant(for: .lowest)?.uri == "sd.m3u8")
    }

    @Test("Variant URLs resolve against the master playlist location")
    func variantURL() throws {
        let master = try parseMaster(masterText)
        let variant = try #require(master.preferredVariant(for: .highest))
        #expect(master.url(for: variant)?.absoluteString == "https://cdn.test/show/1080p/index.m3u8")
        #expect(variant.summary == "1920x1080 @ 5.00 Mbps")
    }

    @Test("Separate audio renditions are detected")
    func separateAudio() throws {
        let master = try parseMaster("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,AUDIO="aac"
        video/720p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=640x360
        video/360p.m3u8
        """)
        let withAudio = try #require(master.preferredVariant(for: .highest))
        let muxed = try #require(master.preferredVariant(for: .lowest))
        #expect(master.separateAudioRenditions(for: withAudio).map(\.uri) == ["audio/en.m3u8"])
        #expect(master.separateAudioRenditions(for: muxed).isEmpty)
    }
}

// MARK: - End to end

@Suite("Master playlist: download")
struct MasterPlaylistDownloadTests {

    /// Registers the master playlist and three variants whose segments contain the variant name.
    private func registerShow(on network: MockNetworkClient) -> URL {
        let master = URL(string: "https://cdn.test/show/master.m3u8")!
        network.registerSuccess(url: master, data: Data(masterText.utf8))
        for variant in ["360p", "720p", "1080p"] {
            let base = "https://cdn.test/show/\(variant)/"
            network.registerSuccess(url: URL(string: base + "index.m3u8")!, data: Data(mediaText(segments: 2).utf8))
            for index in 0..<2 {
                network.registerSuccess(url: URL(string: base + "seg\(index).ts")!, data: Data("\(variant)-\(index);".utf8))
            }
        }
        return master
    }

    private func download(_ url: URL, quality: DownloadQuality, method: Method = .web,
                          network: MockNetworkClient) async throws -> String {
        let output = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        try await makeManager(network: network).createTask(TaskRequest(
            url: url, savedDirectory: output, fileName: "show", method: method, quality: quality))
        return try String(contentsOf: output.appendingPathComponent("show.mp4"), encoding: .utf8)
    }

    @Test("Highest quality variant is downloaded by default")
    func highestByDefault() async throws {
        let network = MockNetworkClient()
        let url = registerShow(on: network)
        let output = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        try await makeManager(network: network).createTask(TaskRequest(
            url: url, savedDirectory: output, fileName: "show", method: .web))
        let data = try String(contentsOf: output.appendingPathComponent("show.mp4"), encoding: .utf8)
        #expect(data == "1080p-0;1080p-1;")
    }

    @Test("Lowest quality variant can be requested")
    func lowestOnRequest() async throws {
        let network = MockNetworkClient()
        let url = registerShow(on: network)
        #expect(try await download(url, quality: .lowest, network: network) == "360p-0;360p-1;")
    }

    @Test("Local master playlist with local variants")
    func localMaster() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try masterText.write(to: dir.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
        let network = MockNetworkClient()
        for variant in ["360p", "720p", "1080p"] {
            let variantDir = dir.appendingPathComponent(variant)
            try FileManager.default.createDirectory(at: variantDir, withIntermediateDirectories: true)
            // Segments are remote: the local variant playlist uses absolute segment URLs
            let text = """
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXTINF:4,
            https://seg.test/\(variant)/a.ts
            """
            try text.write(to: variantDir.appendingPathComponent("index.m3u8"), atomically: true, encoding: .utf8)
            network.registerSuccess(url: URL(string: "https://seg.test/\(variant)/a.ts")!, data: Data(variant.utf8))
        }
        let result = try await download(
            dir.appendingPathComponent("master.m3u8"), quality: .highest, method: .local, network: network)
        #expect(result == "1080p")
    }

    @Test("A variant that is itself a master playlist is rejected")
    func nestedMaster() async throws {
        let network = MockNetworkClient()
        let url = URL(string: "https://cdn.test/nested/master.m3u8")!
        network.registerSuccess(url: url, data: Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=100
        inner.m3u8
        """.utf8))
        network.registerSuccess(url: URL(string: "https://cdn.test/nested/inner.m3u8")!, data: Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=100
        deeper.m3u8
        """.utf8))
        do {
            _ = try await download(url, quality: .highest, network: network)
            Issue.record("expected failure")
        } catch let error as ProcessingError {
            #expect(error.code == 4005)
        }
    }
}

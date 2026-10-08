//
//  RegistryAndEncodingTests.swift
//  M3U8FalconTests
//
//  - DefaultM3U8ExtractorRegistry: thread safety, label-boundary domain
//    matching, no duplicate default extraction
//  - Text decoding of downloaded playlists and pages
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing

/// Extractor stub that counts calls and returns one fixed link.
private final class CountingExtractor: M3U8LinkExtractorProtocol, @unchecked Sendable {
    let name: String
    let domains: [String]
    private let lock = NSLock()
    private var _calls = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    let result: [M3U8Link]

    init(name: String, domains: [String], returns links: [String] = []) {
        self.name = name
        self.domains = domains
        self.result = links.map {
            M3U8Link(url: URL(string: $0)!, extractionMethod: .directLinks, confidence: 0.5)
        }
    }

    private func increment() {
        lock.lock(); _calls += 1; lock.unlock()
    }

    func extractM3U8Links(from url: URL, options: LinkExtractionOptions) async throws -> [M3U8Link] {
        increment()
        return result
    }
    func getSupportedDomains() -> [String] { domains }
    func getExtractorInfo() -> ExtractorInfo {
        ExtractorInfo(name: name, version: "1", supportedDomains: domains, capabilities: [.directLinks])
    }
    func canHandle(url: URL) -> Bool { true }
}

@Suite("Extractor registry")
struct ExtractorRegistryTests {

    @Test("Concurrent register / lookup / extract does not race")
    func concurrentAccess() async throws {
        let registry = DefaultM3U8ExtractorRegistry(
            defaultExtractor: CountingExtractor(name: "default", domains: [], returns: ["https://d.test/x.m3u8"]))
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for round in 0..<200 {
                        let domain = "site\(worker)-\(round % 10).test"
                        registry.registerExtractor(
                            CountingExtractor(name: "e\(worker)", domains: [domain], returns: ["https://\(domain)/a.m3u8"]),
                            priority: round)
                        _ = registry.hasExtractor(for: domain)
                        _ = registry.getExtractor(for: domain)
                        _ = registry.getRegisteredExtractors()
                        if round % 7 == 0 { registry.unregisterExtractor(for: domain) }
                        _ = try? await registry.extractM3U8Links(
                            from: URL(string: "https://www.\(domain)/page")!, options: .default)
                    }
                }
            }
        }
        #expect(registry.getRegisteredExtractors().count > 0)
    }

    @Test("Domains match on label boundaries only")
    func labelBoundaryMatching() async throws {
        let specific = CountingExtractor(name: "yt", domains: ["youtube.com"], returns: ["https://yt.test/a.m3u8"])
        let fallback = CountingExtractor(name: "default", domains: [], returns: [])
        let registry = DefaultM3U8ExtractorRegistry(defaultExtractor: fallback)
        registry.registerExtractor(specific)

        _ = try? await registry.extractM3U8Links(from: URL(string: "https://www.youtube.com/watch")!, options: .default)
        #expect(specific.calls == 1, "subdomain must match")

        _ = try? await registry.extractM3U8Links(from: URL(string: "https://evilyoutube.com/watch")!, options: .default)
        #expect(specific.calls == 1, "evilyoutube.com must not match youtube.com")

        _ = try? await registry.extractM3U8Links(from: URL(string: "https://YouTube.COM/watch")!, options: .default)
        #expect(specific.calls == 2, "host matching is case-insensitive")
        #expect(registry.hasExtractor(for: "YOUTUBE.com"))
    }

    @Test("Default extractor runs once when nothing is found")
    func noDuplicateDefaultRun() async throws {
        let fallback = CountingExtractor(name: "default", domains: [], returns: [])
        let registry = DefaultM3U8ExtractorRegistry(defaultExtractor: fallback)
        await #expect(throws: ProcessingError.self) {
            _ = try await registry.extractM3U8Links(from: URL(string: "https://none.test/")!, options: .default)
        }
        #expect(fallback.calls == 1, "the page must not be fetched twice")
    }
}

@Suite("Text decoding")
struct TextDecodingTests {

    @Test("Valid UTF-8 (with and without BOM) decodes strictly")
    func utf8() {
        let plain = Data("#EXTM3U\n#EXTINF:4,标题\na.ts\n".utf8)
        #expect(plain.decodedText() == ("#EXTM3U\n#EXTINF:4,标题\na.ts\n", false))
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("#EXTM3U".utf8)
        #expect(bom.decodedText() == ("#EXTM3U", false))
    }

    @Test("UTF-16 with BOM is decoded")
    func utf16() throws {
        let data = try #require("#EXTM3U\na.ts".data(using: .utf16))
        #expect(data.decodedText().text == "#EXTM3U\na.ts")
    }

    @Test("Legacy encodings keep ASCII tags and URIs intact")
    func lossy() {
        // "#EXTINF:4,<GBK bytes for 中文>\nseg.ts"
        var data = Data("#EXTM3U\n#EXTINF:4,".utf8)
        data.append(contentsOf: [0xD6, 0xD0, 0xCE, 0xC4])
        data.append(Data("\nhttps://cdn.test/seg.ts\n".utf8))
        let (text, isLossy) = data.decodedText()
        #expect(isLossy)
        #expect(text.hasPrefix("#EXTM3U\n#EXTINF:4,"))
        #expect(text.hasSuffix("\nhttps://cdn.test/seg.ts\n"))
    }

    @Test("Non-UTF-8 playlist is still parsed end to end")
    func nonUTF8PlaylistParses() async throws {
        var data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,".utf8)
        data.append(contentsOf: [0xD6, 0xD0, 0xCE, 0xC4])
        data.append(Data("\nseg0.ts\n#EXTINF:4,\nseg1.ts\n".utf8))
        let url = URL(string: "https://gbk.test/index.m3u8")!
        let network = MockNetworkClient()
        network.registerSuccess(url: url, data: data)
        let downloader = DefaultM3U8Downloader(
            commandExecutor: NoopCommandExecutor(), configuration: DIConfiguration(logLevel: .none),
            networkClient: network, fileSystem: DefaultFileSystemService())

        let content = try await downloader.downloadContent(from: url)
        #expect(!content.isEmpty, "must not silently become empty")
        let result = try DefaultM3U8ParserService()
            .parseContent(content, baseURL: url.deletingLastPathComponent(), type: .media)
        guard case .media(let media) = result else { Issue.record("expected media"); return }
        #expect(media.tags.mediaSegments.map(\.uri) == ["seg0.ts", "seg1.ts"])
    }
}

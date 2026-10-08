//
//  NetworkPolicyTests.swift
//  M3U8FalconTests
//
//  HTTP caching and retry policy of DefaultNetworkClient:
//  - responses are never served from a cache (live playlists change)
//  - 408 / 429 are retried, other 4xx are not
//  - Retry-After is honored (capped)
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing

/// URLProtocol that replays a per-URL sequence of responses and counts hits.
/// Each test uses its own host, so tests can run in parallel.
private final class SequenceURLProtocol: URLProtocol, @unchecked Sendable {
    struct Reply {
        var status: Int
        var headers: [String: String] = [:]
        var body: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [URL: [Reply]] = [:]
    nonisolated(unsafe) private static var hits: [URL: Int] = [:]

    static func register(_ url: URL, _ sequence: [Reply]) {
        lock.lock(); defer { lock.unlock() }
        replies[url] = sequence
        hits[url] = 0
    }

    static func hitCount(_ url: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return hits[url] ?? 0
    }

    private static func next(for url: URL) -> Reply? {
        lock.lock(); defer { lock.unlock() }
        hits[url, default: 0] += 1
        guard var sequence = replies[url], !sequence.isEmpty else { return nil }
        let reply = sequence.count > 1 ? sequence.removeFirst() : sequence[0]
        replies[url] = sequence
        return reply
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.next(for: url),
              let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        // Allow caching so the test would catch a client that caches
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeClient(retries: Int = 2) -> DefaultNetworkClient {
    let base = URLSessionConfiguration.ephemeral
    base.protocolClasses = [SequenceURLProtocol.self]
    Logger.configure(.production())
    return DefaultNetworkClient(
        configuration: DIConfiguration(downloadTimeout: 5, logLevel: .none),
        retryStrategy: ExponentialBackoffRetryStrategy(baseDelay: 0.01, maxAttempts: retries, jitterFactor: 0),
        fileSystem: DefaultFileSystemService(),
        baseSessionConfiguration: base
    )
}

private func uniqueURL(_ path: String) -> URL {
    URL(string: "https://\(UUID().uuidString.lowercased()).test/\(path)")!
}

@Suite("Network policy")
struct NetworkPolicyTests {

    @Test("Playlists are re-fetched, never served from cache")
    func noCaching() async throws {
        let url = uniqueURL("live.m3u8")
        SequenceURLProtocol.register(url, [
            .init(status: 200, headers: ["Cache-Control": "max-age=3600"], body: "v1"),
            .init(status: 200, headers: ["Cache-Control": "max-age=3600"], body: "v2"),
        ])
        let client = makeClient()
        let (first, _) = try await client.data(for: URLRequest(url: url))
        let (second, _) = try await client.data(for: URLRequest(url: url))
        #expect(String(decoding: first, as: UTF8.self) == "v1")
        #expect(String(decoding: second, as: UTF8.self) == "v2", "second request must hit the network")
        #expect(SequenceURLProtocol.hitCount(url) == 2)
    }

    @Test("429 Too Many Requests is retried")
    func retries429() async throws {
        let url = uniqueURL("seg.ts")
        SequenceURLProtocol.register(url, [
            .init(status: 429, headers: ["Retry-After": "0"], body: ""),
            .init(status: 200, body: "ok"),
        ])
        let (data, _) = try await makeClient().data(for: URLRequest(url: url))
        #expect(String(decoding: data, as: UTF8.self) == "ok")
        #expect(SequenceURLProtocol.hitCount(url) == 2)
    }

    @Test("408 Request Timeout is retried")
    func retries408() async throws {
        let url = uniqueURL("seg.ts")
        SequenceURLProtocol.register(url, [.init(status: 408, body: ""), .init(status: 200, body: "ok")])
        _ = try await makeClient().data(for: URLRequest(url: url))
        #expect(SequenceURLProtocol.hitCount(url) == 2)
    }

    @Test("Other 4xx responses are not retried")
    func noRetryFor404() async throws {
        let url = uniqueURL("missing.ts")
        SequenceURLProtocol.register(url, [.init(status: 404, body: "")])
        do {
            _ = try await makeClient().data(for: URLRequest(url: url))
            Issue.record("expected failure")
        } catch let error as NetworkError {
            #expect(error.code == 1005)
            #expect(error.statusCode == 404)
        }
        #expect(SequenceURLProtocol.hitCount(url) == 1)
    }

    // swift-corelibs FoundationNetworking traps in async `URLSession.download` when the
    // response comes from a custom URLProtocol (no temporary file is produced), so this
    // end-to-end check only runs on Darwin. The retry logic itself is shared with `data(for:)`.
    #if canImport(Darwin)
    @Test("Download path follows the same retry policy")
    func downloadRetries429() async throws {
        let url = uniqueURL("seg.ts")
        SequenceURLProtocol.register(url, [.init(status: 429, body: ""), .init(status: 200, body: "segment")])
        let (location, _) = try await makeClient().download(for: URLRequest(url: url))
        defer { try? FileManager.default.removeItem(at: location) }
        #expect(try String(contentsOf: location, encoding: .utf8) == "segment")
        #expect(SequenceURLProtocol.hitCount(url) == 2)
    }
    #endif

    @Test("Retry-After header is parsed (seconds and HTTP-date)")
    func parseRetryAfter() {
        #expect(NetworkError.parseRetryAfter("120") == 120)
        #expect(NetworkError.parseRetryAfter(" 5 ") == 5)
        #expect(NetworkError.parseRetryAfter("-3") == 0)
        #expect(NetworkError.parseRetryAfter(nil) == nil)
        #expect(NetworkError.parseRetryAfter("soon") == nil)
        let now = Date(timeIntervalSince1970: 1_700_000_000) // Tue, 14 Nov 2023 22:13:20 GMT
        let delay = NetworkError.parseRetryAfter("Tue, 14 Nov 2023 22:13:50 GMT", now: now)
        #expect(delay == 30)
        #expect(NetworkError.parseIMFFixdate("Sun, 06 Nov 1994 08:49:37 GMT")?.timeIntervalSince1970 == 784_111_777)
        #expect(NetworkError.parseIMFFixdate("Thu, 29 Feb 2024 00:00:00 GMT")?.timeIntervalSince1970 == 1_709_164_800)
        #expect(NetworkError.parseIMFFixdate("Sun, 06 Nov 1994 08:49:37 PST") == nil)
        #expect(NetworkError.parseRetryAfter("Mon, 01 Jan 2001 00:00:00 GMT", now: now) == 0, "past dates mean no wait")
    }

    @Test("Retry-After lengthens the backoff but is capped")
    func retryDelayHonorsServer() {
        let strategy = ExponentialBackoffRetryStrategy(baseDelay: 1, maxAttempts: 3, jitterFactor: 0)
        let url = URL(string: "https://x.test/a")!
        let plain = NetworkError.serverError(url, statusCode: 503)
        let polite = NetworkError.clientError(url, statusCode: 429, retryAfter: 10)
        let greedy = NetworkError.clientError(url, statusCode: 429, retryAfter: 86_400)
        #expect(DefaultNetworkClient.retryDelay(for: plain, attempt: 0, strategy: strategy) == 1)
        #expect(DefaultNetworkClient.retryDelay(for: polite, attempt: 0, strategy: strategy) == 10)
        #expect(DefaultNetworkClient.retryDelay(for: greedy, attempt: 0, strategy: strategy) == DefaultNetworkClient.maxRetryAfter)
    }

    @Test("HTTP validation keeps status code and Retry-After")
    func validationCarriesDetails() throws {
        let url = URL(string: "https://x.test/a")!
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: ["Retry-After": "7"]))
        do {
            try NetworkError.validateHTTPResponse(response, url: url)
            Issue.record("expected error")
        } catch let error as NetworkError {
            #expect(error.statusCode == 429)
            #expect(error.retryAfter == 7)
            #expect(error.isRetryableClientError)
            #expect(ExponentialBackoffRetryStrategy.isRetryableError(error))
        }
    }
}

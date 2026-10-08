//
//  MockNetworkClient.swift
//  M3U8FalconTests
//
//  Deterministic NetworkClientProtocol implementation for unit tests.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon

final class MockNetworkClient: NetworkClientProtocol, @unchecked Sendable {
    private struct Payload {
        let data: Data
        let response: URLResponse
    }
    
    private var responses: [URL: Result<Payload, Error>] = [:]
    private var recordedRequests: [URLRequest] = []
    private let lock = NSLock()
    
    /// All requests received (data and download), in order
    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }
    
    /// Requests received for a given URL
    func requests(for url: URL) -> [URLRequest] {
        requests.filter { $0.url == url }
    }
    
    func registerSuccess(
        url: URL,
        data: Data,
        statusCode: Int = 200,
        headers: [String: String] = [:]
    ) {
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            return
        }
        store(result: .success(Payload(data: data, response: response)), for: url)
    }
    
    func registerFailure(url: URL, error: Error) {
        store(result: .failure(error), for: url)
    }
    
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else {
            throw URLError(.badURL)
        }
        record(request)
        let result = fetchResult(for: url)
        switch result {
        case .success(let payload):
            return (payload.data, payload.response)
        case .failure(let error):
            throw error
        case .none:
            throw URLError(.unsupportedURL)
        }
    }
    
    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        guard let url = request.url else {
            throw URLError(.badURL)
        }
        record(request)
        let result = fetchResult(for: url)
        switch result {
        case .success(let payload):
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try payload.data.write(to: tempURL)
            return (tempURL, payload.response)
        case .failure(let error):
            throw error
        case .none:
            throw URLError(.unsupportedURL)
        }
    }
    
    private func store(result: Result<Payload, Error>, for url: URL) {
        lock.lock()
        responses[url] = result
        lock.unlock()
    }
    
    private func fetchResult(for url: URL) -> Result<Payload, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return responses[url]
    }
    
    private func record(_ request: URLRequest) {
        lock.lock()
        recordedRequests.append(request)
        lock.unlock()
    }
}



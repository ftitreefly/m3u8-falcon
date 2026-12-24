//
//  EncryptionTests.swift
//  M3U8FalconTests
//
//  In-process AES-128 decryption of HLS segments:
//  - per-segment key/IV mapping (rotation, METHOD=NONE, KEYFORMAT, media sequence IVs)
//  - keys fetched once, with the configured headers
//  - user-supplied key/IV, wrong keys, SAMPLE-AES fallback to FFmpeg
//
//  Ciphertexts were produced with `openssl enc -aes-128-cbc -K <key> -iv <iv>`.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing
import enum M3U8Falcon.Method

private func hex(_ string: String) -> Data { Data(hexString: string)! }

private let key1 = Data(repeating: 0x11, count: 16)
private let key2 = Data(repeating: 0x22, count: 16)

// key1, IV = media sequence 5 / 6
private let cipherA0 = hex("f20ae1c5007911cbbca9b3a1f07c3caf414e97c8c55bca3aeb61e15ed867dd5c") // "segment zero: hello"
private let cipherA1 = hex("fdc8ee8f74b6e38f18186a9a5e1472d43d83a0f6c645b94eedbacef1789c34bc") // "segment one: world!!"
// key1, IV = sequence 0
private let cipherB0 = hex("ac2aae75c9153df5a2237d7f004419b6") // "first segment"
// key2, IV = 0x0f0f...
private let cipherB1 = hex("23c17fcc62474588ec35295b637e89e5") // "rotated segment"

/// Concatenates segments so the test can read the decrypted bytes.
private final class RecordingProcessor: VideoProcessorProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _ffmpegDecryptCalled = false
    var ffmpegDecryptCalled: Bool { lock.lock(); defer { lock.unlock() }; return _ffmpegDecryptCalled }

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
        for file in files { data.append(try Data(contentsOf: file)) }
        try data.write(to: outputFile)
    }
    private func markCalled() { lock.lock(); _ffmpegDecryptCalled = true; lock.unlock() }
    func decryptSegment(at url: URL, to outputURL: URL, keyURL: URL?) async throws {}
    func decryptAndCombineSegments(in directory: URL, with localM3U8FileName: String, outputFile: URL) async throws {
        markCalled()
        try Data("ffmpeg".utf8).write(to: outputFile)
    }
}

private func makeManager(_ network: MockNetworkClient, processor: VideoProcessorProtocol) -> DefaultTaskManager {
    let configuration = DIConfiguration(
        defaultHeaders: ["Referer": "https://site.test/watch", "User-Agent": "FalconTest"],
        maxConcurrentDownloads: 4, downloadTimeout: 5, logLevel: .none)
    let fileSystem = DefaultFileSystemService()
    return DefaultTaskManager(
        downloader: DefaultM3U8Downloader(commandExecutor: NoopCommandExecutor(), configuration: configuration,
                                          networkClient: network, fileSystem: fileSystem),
        parser: DefaultM3U8ParserService(), processor: processor, fileSystem: fileSystem,
        configuration: configuration, maxConcurrentTasks: 3, networkClient: network, logger: LoggerAdapter())
}

private func download(
    _ playlist: String, segments: [String: Data], keys: [String: Data] = [:],
    strategy: DecryptionStrategy = .normal, processor: RecordingProcessor = RecordingProcessor()
) async throws -> (output: Data, network: MockNetworkClient) {
    let base = "https://enc-\(UUID().uuidString.lowercased()).test/hls/"
    let network = MockNetworkClient()
    network.registerSuccess(url: URL(string: base + "index.m3u8")!, data: Data(playlist.utf8))
    for (name, data) in segments { network.registerSuccess(url: URL(string: base + name)!, data: data) }
    for (path, data) in keys { network.registerSuccess(url: URL(string: base + path)!.standardized, data: data) }

    let outputDir = FileManager.default.temporaryDirectory.appendingPathComponent("Enc_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: outputDir) }

    try await makeManager(network, processor: processor).createTask(TaskRequest(
        url: URL(string: base + "index.m3u8")!, savedDirectory: outputDir, fileName: "out",
        method: .web, decryptionStrategy: strategy))
    return (try Data(contentsOf: outputDir.appendingPathComponent("out.mp4")), network)
}

// MARK: - Plan

@Suite("Encryption plan")
struct EncryptionPlanTests {
    let base = URL(string: "https://cdn.test/hls/")!

    private func plan(_ text: String, strategy: DecryptionStrategy = .normal) throws -> EncryptionPlan {
        try EncryptionPlan.make(content: "#EXTM3U\n#EXT-X-TARGETDURATION:4\n" + text, baseURL: base, strategy: strategy)
    }

    @Test("IV defaults to the media sequence number")
    func sequenceIVs() throws {
        let parsedPlan = try plan("""
        #EXT-X-MEDIA-SEQUENCE:41
        #EXT-X-KEY:METHOD=AES-128,URI="k.bin"
        #EXTINF:4,
        a.ts
        #EXTINF:4,
        b.ts
        """)
        #expect(parsedPlan.segments.map { $0?.iv } == [EncryptionPlan.sequenceIV(41), EncryptionPlan.sequenceIV(42)])
        #expect(parsedPlan.segments.first??.key == .remote(URL(string: "https://cdn.test/hls/k.bin")!))
        #expect(EncryptionPlan.sequenceIV(258) == hex("00000000000000000000000000000102"))
    }

    @Test("Explicit IV, key rotation and METHOD=NONE")
    func rotationAndNone() throws {
        let parsedPlan = try plan("""
        #EXT-X-KEY:METHOD=AES-128,URI="k1",IV=0x0F0F0F0F0F0F0F0F0F0F0F0F0F0F0F0F
        #EXTINF:4,
        a.ts
        #EXT-X-KEY:METHOD=AES-128,URI="https://keys.test/k2"
        #EXTINF:4,
        b.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4,
        c.ts
        """)
        #expect(parsedPlan.segments[0]?.iv == Data(repeating: 0x0f, count: 16))
        #expect(parsedPlan.segments[0]?.key == .remote(URL(string: "https://cdn.test/hls/k1")!))
        #expect(parsedPlan.segments[1]?.key == .remote(URL(string: "https://keys.test/k2")!))
        #expect(parsedPlan.segments[1]?.iv == EncryptionPlan.sequenceIV(1))
        #expect(parsedPlan.segments[2] == nil)
        #expect(!parsedPlan.requiresFFmpegDecryption)
    }

    @Test("A key between #EXTINF and its URI applies to that segment")
    func keyBetweenExtinfAndURI() throws {
        let parsedPlan = try plan("""
        #EXTINF:4,
        clear.ts
        #EXTINF:4,
        #EXT-X-KEY:METHOD=AES-128,URI="k"
        secret.ts
        """)
        #expect(parsedPlan.segments[0] == nil)
        #expect(parsedPlan.segments[1] != nil)
    }

    @Test("Identity key format is chosen among DRM alternatives; DRM-only is rejected")
    func keyFormats() throws {
        let mixed = try plan("""
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://drm",KEYFORMAT="com.apple.streamingkeydelivery",KEYFORMATVERSIONS="1"
        #EXT-X-KEY:METHOD=AES-128,URI="k",KEYFORMAT="identity"
        #EXTINF:4,
        a.ts
        """)
        #expect(mixed.segments[0]?.key == .remote(URL(string: "https://cdn.test/hls/k")!))

        do {
            _ = try plan("""
            #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://drm",KEYFORMAT="com.apple.streamingkeydelivery"
            #EXTINF:4,
            a.ts
            """)
            Issue.record("DRM-only stream must be rejected instead of producing garbage")
        } catch let error as ProcessingError {
            #expect(error.code == 4020)
        }
    }

    @Test("SAMPLE-AES is left to FFmpeg")
    func sampleAES() throws {
        let parsedPlan = try plan("""
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="k"
        #EXTINF:4,
        a.ts
        """)
        #expect(parsedPlan.requiresFFmpegDecryption)
        #expect(parsedPlan.segments == [nil])
        #expect(parsedPlan.ffmpegKeys.count == 1)
        #expect(parsedPlan.ffmpegKeys[0].key == .remote(URL(string: "https://cdn.test/hls/k")!))
    }

    @Test("User-supplied key and IV override the playlist")
    func customKey() throws {
        let parsedPlan = try plan("""
        #EXT-X-KEY:METHOD=AES-128,URI="k",IV=0x01
        #EXTINF:4,
        a.ts
        """, strategy: .customAES128(key: String(repeating: "ab", count: 16), iv: "0x" + String(repeating: "cd", count: 16)))
        #expect(parsedPlan.segments[0]?.key == .provided(Data(repeating: 0xab, count: 16)))
        #expect(parsedPlan.segments[0]?.iv == Data(repeating: 0xcd, count: 16))
        let shortIV = try EncryptionPlan.parseIV("0x01")
        #expect(EncryptionPlan.sequenceIV(1) == shortIV, "short IVs are left-padded")
    }

    @Test("Missing key URI is reported")
    func missingURI() {
        #expect(throws: ProcessingError.self) {
            _ = try plan("#EXT-X-KEY:METHOD=AES-128\n#EXTINF:4,\na.ts")
        }
    }
}

// MARK: - End to end

@Suite("AES-128 download")
struct EncryptedDownloadTests {

    @Test("Segments are decrypted with sequence-number IVs; the key is fetched once with configured headers")
    func decryptsWithSequenceIV() async throws {
        let (output, network) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-MEDIA-SEQUENCE:5
        #EXT-X-KEY:METHOD=AES-128,URI="../keys/k1.bin"
        #EXTINF:4,
        a.ts
        #EXTINF:4,
        b.ts
        #EXT-X-ENDLIST
        """, segments: ["a.ts": cipherA0, "b.ts": cipherA1], keys: ["../keys/k1.bin": key1])
        #expect(String(decoding: output, as: UTF8.self) == "segment zero: hellosegment one: world!!")

        let keyRequests = network.requests.filter { $0.url?.path.hasSuffix("/keys/k1.bin") == true }
        #expect(keyRequests.count == 1, "key must be fetched once, not per segment")
        #expect(keyRequests.first?.value(forHTTPHeaderField: "Referer") == "https://site.test/watch")
        #expect(keyRequests.first?.value(forHTTPHeaderField: "User-Agent") == "FalconTest")
    }

    @Test("Key rotation with explicit IV")
    func keyRotation() async throws {
        let (output, _) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="k1"
        #EXTINF:4,
        a.ts
        #EXT-X-KEY:METHOD=AES-128,URI="k2",IV=0x0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f
        #EXTINF:4,
        b.ts
        """, segments: ["a.ts": cipherB0, "b.ts": cipherB1], keys: ["k1": key1, "k2": key2])
        #expect(String(decoding: output, as: UTF8.self) == "first segmentrotated segment")
    }

    @Test("Keys served as 32 hex characters are accepted")
    func hexKey() async throws {
        let (output, _) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="k1"
        #EXTINF:4,
        a.ts
        """, segments: ["a.ts": cipherB0], keys: ["k1": Data((String(repeating: "11", count: 16) + "\n").utf8)])
        #expect(String(decoding: output, as: UTF8.self) == "first segment")
    }

    @Test("A user-supplied key is used without fetching the playlist key")
    func customKeyNoFetch() async throws {
        let (output, network) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="https://unreachable.test/key"
        #EXTINF:4,
        a.ts
        """, segments: ["a.ts": cipherB0], strategy: .customAES128(key: String(repeating: "11", count: 16), iv: nil))
        #expect(String(decoding: output, as: UTF8.self) == "first segment")
        #expect(network.requests.allSatisfy { $0.url?.host != "unreachable.test" })
    }

    @Test("A wrong key fails clearly instead of producing garbage")
    func wrongKey() async throws {
        do {
            _ = try await download("""
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXT-X-KEY:METHOD=AES-128,URI="k"
            #EXTINF:4,
            a.ts
            #EXTINF:4,
            b.ts
            """, segments: ["a.ts": cipherA0, "b.ts": cipherA1], keys: ["k": key2])
            Issue.record("expected a decryption error")
        } catch let error as ProcessingError {
            #expect([4022].contains(error.code), "got \(error)")
        }
    }

    @Test("A key of the wrong size is rejected")
    func badKeySize() async throws {
        do {
            _ = try await download("""
            #EXTM3U
            #EXT-X-TARGETDURATION:4
            #EXT-X-KEY:METHOD=AES-128,URI="k"
            #EXTINF:4,
            a.ts
            """, segments: ["a.ts": cipherB0], keys: ["k": Data("<html>login required</html>".utf8)])
            Issue.record("expected an invalid key error")
        } catch let error as ProcessingError {
            #expect(error.code == 4021)
        }
    }

    @Test("A refused key request explains that headers are probably required")
    func keyForbidden() async throws {
        let base = "https://forbidden-\(UUID().uuidString.lowercased()).test/"
        let network = MockNetworkClient()
        network.registerSuccess(url: URL(string: base + "index.m3u8")!, data: Data("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="k"
        #EXTINF:4,
        a.ts
        """.utf8))
        network.registerSuccess(url: URL(string: base + "a.ts")!, data: cipherB0)
        network.registerSuccess(url: URL(string: base + "k")!, data: Data(), statusCode: 403)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("Enc_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: output) }
        do {
            try await makeManager(network, processor: RecordingProcessor()).createTask(TaskRequest(
                url: URL(string: base + "index.m3u8")!, savedDirectory: output, method: .web))
            Issue.record("expected failure")
        } catch let error as ProcessingError {
            #expect(error.code == 4021)
            #expect(error.message.contains("HTTP 403"))
            #expect(error.message.contains("Referer"))
        }
    }

    @Test("SAMPLE-AES streams are decrypted by FFmpeg while combining")
    func sampleAESUsesFFmpeg() async throws {
        let processor = RecordingProcessor()
        let (output, _) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="k"
        #EXTINF:4,
        a.ts
        """, segments: ["a.ts": Data("raw".utf8)], keys: ["k": key1], processor: processor)
        #expect(processor.ffmpegDecryptCalled)
        #expect(String(decoding: output, as: UTF8.self) == "ffmpeg")
    }

    @Test("SAMPLE-AES keys are fetched once with the configured headers")
    func sampleAESPrefetchesKey() async throws {
        let processor = RecordingProcessor()
        let (_, network) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="k"
        #EXTINF:4,
        a.ts
        #EXTINF:4,
        b.ts
        """, segments: ["a.ts": Data("raw".utf8), "b.ts": Data("raw".utf8)], keys: ["k": key1], processor: processor)
        let keyRequests = network.requests.filter { $0.url?.lastPathComponent == "k" }
        #expect(keyRequests.count == 1)
        #expect(keyRequests.first?.value(forHTTPHeaderField: "Referer") == "https://site.test/watch")
        #expect(processor.ffmpegDecryptCalled)
    }

    @Test("Unencrypted parts (METHOD=NONE) are passed through unchanged")
    func methodNone() async throws {
        let (output, _) = try await download("""
        #EXTM3U
        #EXT-X-TARGETDURATION:4
        #EXT-X-KEY:METHOD=AES-128,URI="k1"
        #EXTINF:4,
        a.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4,
        b.ts
        """, segments: ["a.ts": cipherB0, "b.ts": Data("clear".utf8)], keys: ["k1": key1])
        #expect(String(decoding: output, as: UTF8.self) == "first segmentclear")
    }
}

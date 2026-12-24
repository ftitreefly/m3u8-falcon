//
//  EventsAndLoggingTests.swift
//  M3U8FalconTests
//
//  - Download progress/results are reported through DownloadEvent (the library never prints)
//  - Logger writes synchronously, supports an output handler, shows warnings at `.error`
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing
import enum M3U8Falcon.Method

/// Collects events in order.
private final class EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [DownloadEvent] = []
    var events: [DownloadEvent] { lock.withLock { _events } }
    var handler: DownloadEventHandler { { [self] event in lock.withLock { _events.append(event) } } }
}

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
        for file in files { data.append(try Data(contentsOf: file)) }
        try data.write(to: outputFile)
    }
    func decryptSegment(at url: URL, to outputURL: URL, keyURL: URL?) async throws {}
    func decryptAndCombineSegments(in directory: URL, with localM3U8FileName: String, outputFile: URL) async throws {}
}

private func makeManager(_ network: MockNetworkClient) -> DefaultTaskManager {
    let configuration = DIConfiguration(maxConcurrentDownloads: 2, downloadTimeout: 5, logLevel: .none)
    let fileSystem = DefaultFileSystemService()
    return DefaultTaskManager(
        downloader: DefaultM3U8Downloader(commandExecutor: NoopCommandExecutor(), configuration: configuration,
                                          networkClient: network, fileSystem: fileSystem),
        parser: DefaultM3U8ParserService(), processor: ConcatProcessor(), fileSystem: fileSystem,
        configuration: configuration, maxConcurrentTasks: 2, networkClient: network, logger: LoggerAdapter())
}

private func registerMedia(_ network: MockNetworkClient, base: String, segments: Int) {
    var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:4"]
    for idx in 0..<segments {
        lines += ["#EXTINF:4,", "s\(idx).ts"]
        network.registerSuccess(url: URL(string: base + "s\(idx).ts")!, data: Data(repeating: UInt8(idx), count: 100))
    }
    network.registerSuccess(url: URL(string: base + "index.m3u8")!, data: Data(lines.joined(separator: "\n").utf8))
}

private func outputDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Events_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Download events")
struct DownloadEventTests {

    @Test("Progress, combining and completion are reported in order")
    func eventSequence() async throws {
        let network = MockNetworkClient()
        registerMedia(network, base: "https://ev.test/a/", segments: 5)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let recorder = EventRecorder()

        try await makeManager(network).createTask(TaskRequest(
            url: URL(string: "https://ev.test/a/index.m3u8")!, savedDirectory: output,
            fileName: "clip", method: .web, eventHandler: recorder.handler))

        let events = recorder.events
        let progress = events.compactMap { event -> DownloadProgress? in
            if case .progress(let prog) = event { return prog } else { return nil }
        }
        #expect(progress.map(\.completedSegments) == [1, 2, 3, 4, 5])
        #expect(progress.allSatisfy { $0.totalSegments == 5 })
        #expect(progress.last?.downloadedBytes == 500)
        #expect(progress.last?.totalBytes == 500, "estimate is exact once all segments are done")
        #expect(progress.last?.estimatedTimeRemaining == 0)

        guard case .combining = events[events.count - 2], case .completed(let summary) = events.last else {
            Issue.record("expected …, combining, completed; got \(events)")
            return
        }
        #expect(summary.outputURL == output.appendingPathComponent("clip.mp4"))
        #expect(FileManager.default.fileExists(atPath: summary.outputURL.path))
        #expect(summary.segmentCount == 5)
        #expect(summary.totalBytes == 500)
        #expect(!summary.renamedBecauseExisting)
        #expect(summary.totalDuration >= summary.combineDuration)
    }

    @Test("Renamed output is reported")
    func renamedOutput() async throws {
        let network = MockNetworkClient()
        registerMedia(network, base: "https://ev.test/b/", segments: 1)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        try Data().write(to: output.appendingPathComponent("clip.mp4"))
        let recorder = EventRecorder()

        try await makeManager(network).createTask(TaskRequest(
            url: URL(string: "https://ev.test/b/index.m3u8")!, savedDirectory: output,
            fileName: "clip", method: .web, eventHandler: recorder.handler))

        guard case .completed(let summary) = recorder.events.last else { Issue.record("no completion"); return }
        #expect(summary.renamedBecauseExisting)
        #expect(summary.outputURL.lastPathComponent == "clip_1.mp4")
    }

    @Test("Variant selection is reported and separate audio is muxed into the output")
    func masterEvents() async throws {
        let network = MockNetworkClient()
        network.registerSuccess(url: URL(string: "https://ev.test/m/master.m3u8")!, data: Data("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="en",URI="audio/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,AUDIO="aud"
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,AUDIO="aud"
        high/index.m3u8
        """.utf8))
        registerMedia(network, base: "https://ev.test/m/high/", segments: 2)
        registerMedia(network, base: "https://ev.test/m/audio/", segments: 1)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let recorder = EventRecorder()

        try await makeManager(network).createTask(TaskRequest(
            url: URL(string: "https://ev.test/m/master.m3u8")!, savedDirectory: output,
            method: .web, eventHandler: recorder.handler))

        let events = recorder.events
        guard case .variantSelected(let selection) = events.first else {
            Issue.record("first event must be the variant selection: \(events)")
            return
        }
        #expect(selection == VariantSelection(
            summary: "1280x720 @ 3.00 Mbps", bandwidth: 3_000_000, resolution: "1280x720",
            quality: .highest, availableVariants: 2))
        let warnings = events.compactMap { event -> String? in
            if case .warning(let message) = event { return message } else { return nil }
        }
        #expect(warnings.isEmpty)
        let combined = try Data(contentsOf: output.appendingPathComponent("master.mp4"))
        #expect(combined.starts(with: Data(repeating: 0, count: 100) + Data(repeating: 1, count: 100)))
        #expect(combined.suffix(100) == Data(repeating: 0, count: 100), "separate audio bytes must be muxed after video")
    }

    @Test("Without a handler nothing is reported and the download still works")
    func noHandler() async throws {
        let network = MockNetworkClient()
        registerMedia(network, base: "https://ev.test/c/", segments: 2)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        try await makeManager(network).createTask(TaskRequest(
            url: URL(string: "https://ev.test/c/index.m3u8")!, savedDirectory: output, fileName: "x", method: .web))
        #expect(FileManager.default.fileExists(atPath: output.appendingPathComponent("x.mp4").path))
    }
}

/// Captures logger output lines.
private final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.withLock { _lines } }
    func append(_ line: String) { lock.withLock { _lines.append(line) } }
}

// Logger configuration and output are process-wide; other suites reconfigure the
// level concurrently, so assertions use explicit configurations where possible
// and filter captured lines by a unique marker.
@Suite("Logger", .serialized)
struct LoggerTests {

    @Test("Lines are delivered synchronously to the output handler")
    func synchronousHandler() {
        let sink = LineSink()
        Logger.setOutputHandler { sink.append($0) }
        defer { Logger.setOutputHandler(nil) }
        let marker = "sync-\(UUID().uuidString)"

        Logger.log(.error, marker, category: .general, with: .production())

        // No sleep: the line must already be there (async logging lost lines on exit)
        #expect(sink.lines.contains { $0.contains(marker) })
    }

    @Test("Level filtering with an explicit configuration")
    func levelFiltering() {
        let sink = LineSink()
        Logger.setOutputHandler { sink.append($0) }
        defer { Logger.setOutputHandler(nil) }
        let marker = "filter-\(UUID().uuidString)"

        Logger.log(.info, "\(marker)-info", category: .general, with: .production())
        Logger.log(.error, "\(marker)-error", category: .general, with: .production())

        let mine = sink.lines.filter { $0.contains(marker) }
        #expect(mine.count == 1)
        #expect(mine.first?.contains("\(marker)-error") == true)
        #expect(mine.first?.contains("[ERROR]") == true)
    }

    @Test("Warnings are shown at the default .error level and labelled WARN")
    func warningsVisibleAtErrorLevel() {
        let sink = LineSink()
        Logger.setOutputHandler { sink.append($0) }
        defer { Logger.setOutputHandler(nil) }
        let marker = "warn-\(UUID().uuidString)"

        // Other suites may reconfigure the global level concurrently; retry a few times.
        for _ in 0..<20 where !sink.lines.contains(where: { $0.contains(marker) }) {
            Logger.configure(.production()) // minimumLevel = .error
            Logger.warning(marker, category: .network)
        }
        let line = sink.lines.first { $0.contains(marker) }
        #expect(line != nil, "warning must not be filtered out at .error level")
        #expect(line?.contains("[WARN]") == true)
    }

    @Test("Concurrent logging produces whole lines")
    func concurrentLines() async {
        let sink = LineSink()
        Logger.setOutputHandler { sink.append($0) }
        defer { Logger.setOutputHandler(nil) }
        let marker = "conc-\(UUID().uuidString)"
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for idx in 0..<100 {
                        Logger.log(.error, "\(marker) w\(worker) i\(idx) end", category: .general, with: .production())
                    }
                }
            }
        }
        let mine = sink.lines.filter { $0.contains(marker) }
        #expect(mine.count == 800)
        #expect(mine.allSatisfy { $0.hasSuffix(" end") && $0.components(separatedBy: marker).count == 2 })
    }

    @Test("A handler may log without deadlocking")
    func reentrantHandler() {
        let sink = LineSink()
        let marker = "reent-\(UUID().uuidString)"
        Logger.setOutputHandler { line in
            sink.append(line)
            if line.contains("\(marker)-outer") {
                Logger.log(.error, "\(marker)-inner", category: .general, with: .production())
            }
        }
        defer { Logger.setOutputHandler(nil) }
        Logger.log(.error, "\(marker)-outer", category: .general, with: .production())
        #expect(sink.lines.filter { $0.contains(marker) }.count == 2)
    }
}

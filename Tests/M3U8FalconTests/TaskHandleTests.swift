//
//  TaskHandleTests.swift
//  M3U8FalconTests
//
//  Task lifecycle API: startTask / DownloadTaskHandle, real cancellation,
//  live status, concurrency accounting, unique IDs, record retention.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import M3U8Falcon
import Testing
import enum M3U8Falcon.Method

/// Combines by concatenation, optionally waiting first (cancellable) to keep a task busy.
private struct SlowProcessor: VideoProcessorProtocol {
    var delayNanoseconds: UInt64 = 0
    func combineSegments(in directory: URL, outputFile: URL, segmentOrder: [String]?) async throws {
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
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

/// File system that records created temporary directories.
private final class TrackingFileSystem: FileSystemServiceProtocol, @unchecked Sendable {
    private let base = DefaultFileSystemService()
    private let lock = NSLock()
    private var _temp: [URL] = []
    var tempDirectories: [URL] { lock.lock(); defer { lock.unlock() }; return _temp }
    func createDirectory(at url: URL, withIntermediateDirectories: Bool) throws {
        try base.createDirectory(at: url, withIntermediateDirectories: withIntermediateDirectories)
    }
    func fileExists(at url: URL) -> Bool { base.fileExists(at: url) }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }
    func createTemporaryDirectory(_ saltString: String?) throws -> URL {
        let url = try base.createTemporaryDirectory(saltString)
        lock.lock(); _temp.append(url); lock.unlock()
        return url
    }
    func content(at url: URL) throws -> String { try base.content(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try base.contentsOfDirectory(at: url) }
    func copyItem(at sourceURL: URL, to destinationURL: URL) throws { try base.copyItem(at: sourceURL, to: destinationURL) }
}

private func makeManager(
    network: MockNetworkClient,
    processor: VideoProcessorProtocol = SlowProcessor(),
    fileSystem: FileSystemServiceProtocol = DefaultFileSystemService(),
    maxConcurrentTasks: Int = 3
) -> DefaultTaskManager {
    let configuration = DIConfiguration(maxConcurrentDownloads: 2, downloadTimeout: 5, logLevel: .none)
    return DefaultTaskManager(
        downloader: DefaultM3U8Downloader(commandExecutor: NoopCommandExecutor(), configuration: configuration,
                                          networkClient: network, fileSystem: fileSystem),
        parser: DefaultM3U8ParserService(), processor: processor, fileSystem: fileSystem,
        configuration: configuration, maxConcurrentTasks: maxConcurrentTasks,
        networkClient: network, logger: LoggerAdapter())
}

/// Registers a 2-segment media playlist and returns its URL.
private func registerPlaylist(_ network: MockNetworkClient, host: String = UUID().uuidString.lowercased()) -> URL {
    let base = "https://\(host).test/"
    network.registerSuccess(url: URL(string: base + "index.m3u8")!, data: Data("""
    #EXTM3U
    #EXT-X-TARGETDURATION:4
    #EXTINF:4,
    a.ts
    #EXTINF:4,
    b.ts
    #EXT-X-ENDLIST
    """.utf8))
    network.registerSuccess(url: URL(string: base + "a.ts")!, data: Data("A".utf8))
    network.registerSuccess(url: URL(string: base + "b.ts")!, data: Data("B".utf8))
    return URL(string: base + "index.m3u8")!
}

private func outputDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Handles_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func request(_ url: URL, _ output: URL, name: String = "out") -> TaskRequest {
    TaskRequest(url: url, savedDirectory: output, fileName: name, method: .web)
}

/// Polls an actor-isolated condition (status changes happen asynchronously).
private func waitUntil(timeout: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

private func isProcessing(_ status: TaskStatus?) -> Bool {
    if case .processing = status { return true }
    return false
}

@Suite("Task handles")
struct TaskHandleTests {

    @Test("startTask returns immediately; events and result arrive through the handle")
    func handleLifecycle() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(network: network)

        let handle = await manager.startTask(request(url, output))
        #expect(UUID(uuidString: handle.id) != nil, "task IDs are UUIDs")

        var progressCount = 0
        var completed: DownloadSummary?
        for await event in handle.events {
            switch event {
            case .progress: progressCount += 1
            case .completed(let summary): completed = summary
            default: break
            }
        }
        let summary = try await handle.result()
        #expect(progressCount == 2)
        #expect(completed == summary)
        #expect(try String(contentsOf: summary.outputURL, encoding: .utf8) == "AB")
        #expect(await manager.getTaskStatus(for: handle.id).map { if case .completed = $0 { true } else { false } } == true)
    }

    @Test("Cancelling a handle stops the task, frees its slot and cleans up")
    func cancelHandle() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let fileSystem = TrackingFileSystem()
        let manager = makeManager(
            network: network, processor: SlowProcessor(delayNanoseconds: 30_000_000_000), fileSystem: fileSystem)

        let handle = await manager.startTask(request(url, output))
        #expect(await waitUntil { isProcessing(await manager.getTaskStatus(for: handle.id)) },
                "live status must report .processing while combining")

        let start = Date()
        handle.cancel()
        await #expect(throws: CancellationError.self) { _ = try await handle.result() }
        #expect(Date().timeIntervalSince(start) < 2, "cancellation must not wait for the 30 s combine")

        guard case .cancelled = await manager.getTaskStatus(for: handle.id) else {
            Issue.record("status must be .cancelled"); return
        }
        #expect(await manager.getPerformanceMetrics().activeTasks == 0)
        #expect(fileSystem.tempDirectories.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("out.mp4").path))
    }

    @Test("cancelTask(taskId:) really cancels the running task")
    func cancelById() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(network: network, processor: SlowProcessor(delayNanoseconds: 30_000_000_000))

        let handle = await manager.startTask(request(url, output))
        #expect(await waitUntil { isProcessing(await manager.getTaskStatus(for: handle.id)) })
        try await manager.cancelTask(taskId: handle.id)
        await #expect(throws: CancellationError.self) { _ = try await handle.result() }
        #expect(await manager.getPerformanceMetrics().activeTasks == 0, "slot released exactly once")

        // Cancelling again (task already finished) is a no-op, unknown IDs still throw
        try await manager.cancelTask(taskId: handle.id)
        await #expect(throws: ProcessingError.self) { try await manager.cancelTask(taskId: "nope") }
    }

    @Test("Cancelling the caller of createTask cancels the download")
    func createTaskForwardsCancellation() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(network: network, processor: SlowProcessor(delayNanoseconds: 30_000_000_000))

        let caller = Task { try await manager.createTask(request(url, output)) }
        #expect(await waitUntil { await manager.getPerformanceMetrics().activeTasks == 1 })
        try await Task.sleep(nanoseconds: 100_000_000)
        caller.cancel()
        let result = await caller.result
        guard case .failure(let error) = result else { Issue.record("expected cancellation"); return }
        #expect(error is CancellationError, "got \(error)")
        #expect(await waitUntil { await manager.getPerformanceMetrics().activeTasks == 0 })
    }

    @Test("Concurrency limit is enforced and slots are reusable")
    func concurrencyLimit() async throws {
        let network = MockNetworkClient()
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(
            network: network, processor: SlowProcessor(delayNanoseconds: 300_000_000), maxConcurrentTasks: 1)

        let first = await manager.startTask(request(registerPlaylist(network), output, name: "first"))
        let second = await manager.startTask(request(registerPlaylist(network), output, name: "second"))
        do {
            _ = try await second.result()
            Issue.record("second task must be rejected while the first runs")
        } catch let error as ProcessingError {
            #expect(error.code == 4004)
        }
        _ = try await first.result()

        let third = await manager.startTask(request(registerPlaylist(network), output, name: "third"))
        _ = try await third.result()
        #expect(await manager.getPerformanceMetrics().activeTasks == 0)
        #expect(await manager.getPerformanceMetrics().completedTasks == 2)
    }

    @Test("Concurrent tasks for the same URL get distinct IDs")
    func distinctIds() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(network: network)

        let firstHandle = await manager.startTask(request(url, output, name: "a"))
        let secondHandle = await manager.startTask(request(url, output, name: "b"))
        #expect(firstHandle.id != secondHandle.id)
        _ = try await (firstHandle.result(), secondHandle.result())
        #expect(await manager.getTaskStatus(for: firstHandle.id) != nil)
        #expect(await manager.getTaskStatus(for: secondHandle.id) != nil)
    }

    @Test("Only the most recent finished task records are kept")
    func retention() async throws {
        let network = MockNetworkClient()
        let url = registerPlaylist(network)
        let output = try outputDirectory()
        defer { try? FileManager.default.removeItem(at: output) }
        let manager = makeManager(network: network)

        var ids: [String] = []
        for idx in 0..<(DefaultTaskManager.maxRetainedFinishedTasks + 5) {
            let handle = await manager.startTask(request(url, output, name: "r\(idx)"))
            _ = try await handle.result()
            ids.append(handle.id)
        }
        #expect(await manager.getTaskStatus(for: ids[0]) == nil, "oldest record dropped")
        #expect(await manager.getTaskStatus(for: ids[4]) == nil)
        #expect(await manager.getTaskStatus(for: ids[5]) != nil)
        #expect(await manager.getTaskStatus(for: ids.last!) != nil)
    }
}

// MARK: - Default implementation

/// A custom task manager implementing only the original three requirements.
private actor MinimalTaskManager: TaskManagerProtocol {
    func createTask(_ request: TaskRequest) async throws {
        request.eventHandler?(.combining)
        request.eventHandler?(.completed(DownloadSummary(
            outputURL: URL(fileURLWithPath: "/tmp/minimal.mp4"), renamedBecauseExisting: false,
            totalBytes: 1, segmentCount: 1, downloadDuration: 0, combineDuration: 0)))
    }
    func getTaskStatus(for taskId: String) async -> TaskStatus? { nil }
    func cancelTask(taskId: String) async throws {}
}

@Suite("Task handles: default implementation")
struct DefaultStartTaskTests {
    @Test("Custom task managers get a working startTask")
    func defaultStartTask() async throws {
        let seen = EventCounter()
        let handle = await MinimalTaskManager().startTask(TaskRequest(
            url: URL(string: "https://x.test/a.m3u8")!, savedDirectory: FileManager.default.temporaryDirectory,
            method: .web, eventHandler: { _ in seen.increment() }))
        var streamed = 0
        for await _ in handle.events { streamed += 1 }
        let summary = try await handle.result()
        #expect(summary.outputURL.lastPathComponent == "minimal.mp4")
        #expect(streamed == 2)
        #expect(seen.count == 2, "the request's own handler still receives events")
    }

    @Test("replacingEventHandler keeps mode and keepTempFiles")
    func replacingEventHandlerPreservesPipelineOptions() {
        let request = TaskRequest(
            url: URL(string: "https://x.test/a.m3u8")!,
            savedDirectory: FileManager.default.temporaryDirectory,
            method: .web,
            mode: .smart,
            keepTempFiles: true
        )
        let copy = request.replacingEventHandler { _ in }
        #expect(copy.mode == .smart)
        #expect(copy.keepTempFiles)
        #expect(copy.eventHandler != nil)
    }
}

private final class EventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

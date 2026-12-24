//
//  DownloadTaskHandle.swift
//  M3U8Falcon
//
//  A handle to a download running in the background: identify it, observe its
//  events, await its result, or cancel it.
//

import Foundation

/// A download that has been started and runs independently of the caller.
///
/// ```swift
/// let handle = await taskManager.startTask(request)
/// for await event in handle.events {
///     if case .progress(let p) = event { print(p.progress) }
/// }
/// let summary = try await handle.result()
/// ```
///
/// Cancelling (via `cancel()` or `TaskManagerProtocol.cancelTask(taskId:)`) stops
/// segment downloads and terminates a running FFmpeg process; `result()` then
/// throws `CancellationError`.
public struct DownloadTaskHandle: Sendable {
    /// Unique task identifier (usable with `getTaskStatus(for:)` and `cancelTask(taskId:)`)
    public let id: String

    /// Events of this task. The stream finishes when the task ends (successfully or not).
    /// It buffers all events, so it can be consumed late or not at all.
    public let events: AsyncStream<DownloadEvent>

    private let task: Task<DownloadSummary, Error>

    init(id: String, events: AsyncStream<DownloadEvent>, task: Task<DownloadSummary, Error>) {
        self.id = id
        self.events = events
        self.task = task
    }

    /// Waits for the task to finish.
    ///
    /// Cancelling the *waiting* caller does not cancel the download; call `cancel()`
    /// for that (or use `TaskManagerProtocol.createTask(_:)`, which forwards cancellation).
    ///
    /// - Returns: The summary of the completed download
    /// - Throws: The task's error, or `CancellationError` if it was cancelled
    public func result() async throws -> DownloadSummary {
        try await task.value
    }

    /// Requests cancellation of the download.
    public func cancel() {
        task.cancel()
    }

    /// Whether cancellation has been requested.
    public var isCancelled: Bool {
        task.isCancelled
    }
}

// MARK: - Default implementation for custom task managers

/// Thread-safe holder for the summary captured from a `.completed` event.
private final class SummaryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var summary: DownloadSummary?
    func set(_ value: DownloadSummary) { lock.lock(); summary = value; lock.unlock() }
    func get() -> DownloadSummary? { lock.lock(); defer { lock.unlock() }; return summary }
}

public extension TaskManagerProtocol {
    /// Generic `startTask` for task managers that only implement `createTask(_:)`.
    ///
    /// The returned id is not known to the task manager, so use the handle's
    /// `cancel()` rather than `cancelTask(taskId:)`. `DefaultTaskManager` provides a
    /// full implementation.
    func startTask(_ request: TaskRequest) async -> DownloadTaskHandle {
        let (events, continuation) = AsyncStream.makeStream(of: DownloadEvent.self)
        let box = SummaryBox()
        let userHandler = request.eventHandler
        let forwarding = request.replacingEventHandler { event in
            if case .completed(let summary) = event { box.set(summary) }
            continuation.yield(event)
            userHandler?(event)
        }
        let task = Task {
            defer { continuation.finish() }
            try await self.createTask(forwarding)
            guard let summary = box.get() else {
                throw ProcessingError(
                    code: 4999, underlyingError: nil,
                    message: "Task finished without reporting a result", operation: "task execution")
            }
            return summary
        }
        return DownloadTaskHandle(id: UUID().uuidString, events: events, task: task)
    }
}

extension TaskRequest {
    /// Copy of the request with a different event handler.
    func replacingEventHandler(_ handler: DownloadEventHandler?) -> TaskRequest {
        TaskRequest(
            url: url,
            baseUrl: baseUrl,
            savedDirectory: savedDirectory,
            fileName: fileName,
            method: method,
            verbose: verbose,
            decryptionStrategy: decryptionStrategy,
            quality: quality,
            mode: mode,
            keepTempFiles: keepTempFiles,
            eventHandler: handler
        )
    }
}

//
//  DefaultTaskManager.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/11.
//

import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Default Task Manager

/// Information about a download task including status and metrics
/// 
/// This struct contains all the information needed to track and manage
/// a single M3U8 download task, including its current status, progress,
/// and performance metrics.
public struct TaskInfo: Sendable {
    /// Unique identifier for the task
    let id: String
    
    /// The URL of the M3U8 file to download
    let url: URL
    
    /// Base URL for resolving relative segment URLs
    let baseUrl: URL?
    
    /// Directory where the final video file will be saved
    let savedDirectory: URL
    
    /// Optional custom filename for the output video
    let fileName: String?
    
    /// The download method (web or local)
    let method: Method
    
    /// Decryption strategy for encrypted segments
    let decryptionStrategy: DecryptionStrategy
    
    /// Variant to pick when the URL is a master playlist
    let quality: DownloadQuality
    
    /// Receives events for this task (progress, warnings, result)
    let eventHandler: DownloadEventHandler?
    
    /// Current status of the task
    var status: TaskStatus
    
    /// When the task was started
    var startTime: Date
    
    /// Performance metrics for the task
    var metrics: TaskMetrics
}

/// Performance metrics for a download task
/// 
/// Tracks various performance indicators during task execution,
/// including timing information and resource usage.
public struct TaskMetrics: Sendable {
    /// Time spent downloading the playlist and all segments
    var downloadDuration: TimeInterval = 0
    
    /// Time spent in the full processing phase (segment download + combine)
    var processingDuration: TimeInterval = 0
    
    /// Time spent in the combine/remux step only (subset of processingDuration)
    var combineDuration: TimeInterval = 0
    
    /// Number of video segments in the playlist
    var segmentCount: Int = 0
    
    /// Total bytes downloaded across all segments
    var totalBytes: Int64 = 0
}

/// Represents the status of a download task
/// 
/// Tracks the current state of a task from initialization through completion,
/// including progress information for active downloads.
public enum TaskStatus: Sendable {
    /// Task is queued but not yet started
    case pending
    
    /// Task is currently downloading with progress percentage
    case downloading(progress: Double)
    
    /// Task is processing downloaded segments
    case processing
    
    /// Task completed successfully
    case completed
    
    /// Task failed with an error
    case failed(Error)
    
    /// Task was cancelled by user or system
    case cancelled
}

/// Default task manager using Swift 6 actor features for M3U8 download management
/// 
/// This actor provides a thread-safe, high-performance task management system for
/// downloading and processing M3U8 video files. It uses Swift 6 concurrency features
/// for optimal performance and memory efficiency.
/// 
/// ## Features
/// - Thread-safe task management using Swift actors
/// - Concurrent task execution with configurable limits
/// - Comprehensive progress tracking and callbacks
/// - Performance metrics collection
/// - Automatic error handling and retry logic
/// - Memory-efficient processing of large video files
/// 
/// ## Usage Example
/// ```swift
/// let taskManager = DefaultTaskManager(
///     downloader: downloader,
///     parser: parser,
///     processor: processor,
///     fileSystem: fileSystem,
///     configuration: configuration,
///     maxConcurrentTasks: 3
/// )
/// 
/// // Create and execute a download task
/// try await taskManager.createTask(
///     TaskRequest(
///         url: m3u8URL,
///         baseUrl: nil,
///         savedDirectory: URL(fileURLWithPath: "/path/to/save"),
///         fileName: "my-video",
///         method: .web,
///         verbose: true
///     )
/// )
/// 
/// // Check task status
/// let status = await taskManager.getTaskStatus(for: taskId)
/// 
/// // Get performance metrics
/// let metrics = await taskManager.getPerformanceMetrics()
/// ```
public actor DefaultTaskManager: TaskManagerProtocol {
    /// The downloader service for fetching M3U8 content
    private let downloader: M3U8DownloaderProtocol
    
    /// The parser service for processing M3U8 playlists
    private let parser: M3U8ParserServiceProtocol
    
    /// The video processor for combining segments
    private let processor: VideoProcessorProtocol
    
    /// The file system service for file operations
    private let fileSystem: FileSystemServiceProtocol
    
    /// Configuration settings for task execution
    private let configuration: DIConfiguration
    
    /// Network client for HTTP operations
    private let networkClient: NetworkClientProtocol
    
    /// Logger instance injected via DI
    private let logger: LoggerProtocol
    
    /// Task records (running and recently finished) indexed by task ID
    private var tasks: [String: TaskInfo] = [:]
    
    /// Swift tasks of running downloads, for cancellation
    private var running: [String: Task<DownloadSummary, Error>] = [:]
    
    /// Finished task IDs in completion order (oldest first)
    private var finishedTaskIds: [String] = []
    
    /// Number of finished task records kept for `getTaskStatus(for:)`
    public static let maxRetainedFinishedTasks = 100
    
    /// Number of currently active tasks
    private var activeTasksCount = 0
    
    /// Maximum number of concurrent tasks allowed
    private let maxConcurrentTasks: Int
    
    // Performance metrics
    /// Total time spent downloading across all completed tasks
    private var totalDownloadTime: TimeInterval = 0
    
    /// Total time spent processing across all completed tasks
    private var totalProcessingTime: TimeInterval = 0
    
    /// Number of tasks that have completed successfully
    private var completedTasks: Int = 0
    
    /// Initializes a new default task manager
    /// 
    /// - Parameters:
    ///   - downloader: Service for downloading M3U8 content
    ///   - parser: Service for parsing M3U8 playlists
    ///   - processor: Service for video processing operations
    ///   - fileSystem: Service for file system operations
    ///   - configuration: Configuration settings (defaults to performance-optimized)
    ///   - maxConcurrentTasks: Maximum number of concurrent tasks (defaults to 3)
    ///   - networkClient: Network client for HTTP operations
    ///   - logger: Logger instance for logging operations
    public init(
        downloader: M3U8DownloaderProtocol,
        parser: M3U8ParserServiceProtocol,
        processor: VideoProcessorProtocol,
        fileSystem: FileSystemServiceProtocol,
        configuration: DIConfiguration = .performanceOptimized(),
        maxConcurrentTasks: Int = 3,
        networkClient: NetworkClientProtocol,
        logger: LoggerProtocol
    ) {
        self.downloader = downloader
        self.parser = parser
        self.processor = processor
        self.fileSystem = fileSystem
        self.configuration = configuration
        self.maxConcurrentTasks = max(1, maxConcurrentTasks)
        self.networkClient = networkClient
        self.logger = logger
    }
    
    /// Creates and executes a new download task, returning when it has finished
    /// 
    /// This method creates a new task for downloading and processing an M3U8 video file.
    /// The task will download the playlist, parse it, download all segments, and combine
    /// them into a single video file. Cancelling the calling task cancels the download.
    /// 
    /// - Parameter request: The task request containing all necessary parameters
    /// 
    /// - Throws: 
    ///   - `ProcessingError.operationCancelled` if maximum concurrent tasks reached
    ///   - `CancellationError` if the download was cancelled
    ///   - `ProcessingError` with various codes for different failure scenarios
    ///   - `NetworkError` if network requests fail
    ///   - `FileSystemError` if file operations fail
    public func createTask(_ request: TaskRequest) async throws {
        let handle = await startTask(request)
        _ = try await withTaskCancellationHandler {
            try await handle.result()
        } onCancel: {
            handle.cancel()
        }
    }
    
    /// Starts a download task in the background and returns immediately
    /// 
    /// - Parameter request: The task request containing all necessary parameters
    /// - Returns: A handle to observe, await or cancel the task. If the concurrency
    ///   limit is reached, the handle's `result()` throws `ProcessingError.operationCancelled`.
    public func startTask(_ request: TaskRequest) async -> DownloadTaskHandle {
        let taskId = UUID().uuidString
        let (events, continuation) = AsyncStream.makeStream(of: DownloadEvent.self)
        
        guard activeTasksCount < maxConcurrentTasks else {
            continuation.finish()
            let rejected = Task<DownloadSummary, Error> {
                throw ProcessingError.operationCancelled("Maximum concurrent tasks reached")
            }
            return DownloadTaskHandle(id: taskId, events: events, task: rejected)
        }
        
        // Reserve the slot now (synchronously on the actor) so concurrent starts
        // cannot exceed the limit; it is released exactly once when the task ends.
        activeTasksCount += 1
        logger.debug(
            "Current active tasks: \(activeTasksCount)/\(maxConcurrentTasks)",
            category: .taskManager)
        
        let userHandler = request.eventHandler
        let eventHandler: DownloadEventHandler = { event in
            continuation.yield(event)
            userHandler?(event)
        }
        tasks[taskId] = makeTaskInfo(id: taskId, request: request, eventHandler: eventHandler)
        
        let task = Task<DownloadSummary, Error> {
            defer { continuation.finish() }
            return try await self.runTask(taskId: taskId, verbose: request.verbose)
        }
        running[taskId] = task
        return DownloadTaskHandle(id: taskId, events: events, task: task)
    }
    
    /// Executes a started task and records its outcome
    private func runTask(taskId: String, verbose: Bool) async throws -> DownloadSummary {
        defer {
            activeTasksCount -= 1
            running[taskId] = nil
            recordFinished(taskId)
            logger.debug(
                "Task finished, current active tasks: \(activeTasksCount)/\(maxConcurrentTasks)",
                category: .taskManager)
        }
        guard var taskInfo = tasks[taskId] else {
            throw ProcessingError.taskNotFound(taskId)
        }
        
        do {
            try Task.checkCancellation()
            let summary = try await executeTaskWithMetrics(taskInfo: &taskInfo, verbose: verbose)
            taskInfo.status = TaskStatus.completed
            tasks[taskId] = taskInfo
            
            completedTasks += 1
            totalDownloadTime += taskInfo.metrics.downloadDuration
            totalProcessingTime += taskInfo.metrics.processingDuration
            return summary
        } catch where error is CancellationError || Task.isCancelled {
            // URLSession reports cancellation as URLError(.cancelled); normalize it
            taskInfo.status = TaskStatus.cancelled
            tasks[taskId] = taskInfo
            throw CancellationError()
        } catch {
            taskInfo.status = TaskStatus.failed(error)
            tasks[taskId] = taskInfo
            
            // Preserve original error types if they're already M3U8FalconError
            if let falconError = error as? (any M3U8FalconError) {
                throw falconError
            } else {
                // Convert unknown errors to ProcessingError with context
                throw ProcessingError(
                    code: 4999,
                    underlyingError: error,
                    message: "Default task execution failed: \(error.localizedDescription)",
                    operation: "task execution"
                )
            }
        }
    }
    
    private func makeTaskInfo(id: String, request: TaskRequest, eventHandler: @escaping DownloadEventHandler) -> TaskInfo {
        TaskInfo(
            id: id,
            url: request.url,
            baseUrl: request.baseUrl,
            savedDirectory: request.savedDirectory,
            fileName: request.fileName,
            method: request.method,
            decryptionStrategy: request.decryptionStrategy,
            quality: request.quality,
            eventHandler: eventHandler,
            status: TaskStatus.pending,
            startTime: Date(),
            metrics: TaskMetrics()
        )
    }
    
    /// Keeps the records of the most recent finished tasks; older ones are dropped
    private func recordFinished(_ taskId: String) {
        finishedTaskIds.append(taskId)
        while finishedTaskIds.count > Self.maxRetainedFinishedTasks {
            tasks.removeValue(forKey: finishedTaskIds.removeFirst())
        }
    }
    
    /// Updates the live status of a running task
    private func updateStatus(_ taskId: String, _ status: TaskStatus) {
        tasks[taskId]?.status = status
    }
    
    /// Gets the current status of a task
    /// 
    /// While segments download, the status is `.downloading(progress:)` with a value
    /// between 0 and 1; while combining it is `.processing`. Records of the most recent
    /// `maxRetainedFinishedTasks` finished tasks are kept.
    /// 
    /// - Parameter taskId: The unique identifier of the task
    /// 
    /// - Returns: The current status of the task, or `nil` if the task doesn't exist
    public func getTaskStatus(for taskId: String) async -> TaskStatus? {
        return tasks[taskId]?.status
    }
    
    /// Cancels a running task
    /// 
    /// Stops segment downloads and terminates a running FFmpeg process. The status
    /// becomes `.cancelled` once the task has wound down. Cancelling a finished task
    /// has no effect.
    /// 
    /// - Parameter taskId: The unique identifier of the task to cancel
    /// 
    /// - Throws: `ProcessingError.taskNotFound` (code 4010) if the task is unknown
    public func cancelTask(taskId: String) async throws {
        guard tasks[taskId] != nil || running[taskId] != nil else {
            throw ProcessingError.taskNotFound(taskId)
        }
        running[taskId]?.cancel()
    }
    
    /// Gets performance metrics for monitoring and optimization
    /// 
    /// Returns aggregated performance metrics across all completed tasks,
    /// useful for monitoring system performance and identifying bottlenecks.
    /// 
    /// - Returns: Performance metrics including average times and task counts
    public func getPerformanceMetrics() async -> PerformanceMetrics {
        let avgDownloadTime = completedTasks > 0 ? totalDownloadTime / Double(completedTasks) : 0
        let avgProcessingTime =
            completedTasks > 0 ? totalProcessingTime / Double(completedTasks) : 0
        
        return PerformanceMetrics(
            completedTasks: completedTasks,
            activeTasks: activeTasksCount,
            averageDownloadTime: avgDownloadTime,
            averageProcessingTime: avgProcessingTime,
            cumulativeTaskTime: totalDownloadTime + totalProcessingTime
        )
    }
    
    // MARK: - Helper Methods
    
    /// Helper to get output file name
    private func getOutputFileName(from url: URL, customName: String?) -> String {
        guard let trimmedCustom = customName?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmedCustom.isEmpty
        else {
            return url.deletingPathExtension().lastPathComponent + ".mp4"
        }
        return URL(fileURLWithPath: trimmedCustom).pathExtension.isEmpty
            ? trimmedCustom + ".mp4" : trimmedCustom
    }
    
    /// Delivers an event to the task's handler (if any)
    private func emit(_ event: DownloadEvent, to handler: DownloadEventHandler?) {
        handler?(event)
    }
    
    // MARK: - Private Methods
    
    /// Execute a task with metrics tracking
    /// 
    /// Each task owns its own working directory. It is created here, passed explicitly
    /// to every step, and always removed when this method exits (success or failure).
    /// Nothing task-specific is stored on the actor, so concurrent tasks cannot
    /// interfere with each other across suspension points.
    /// 
    /// - Parameters:
    ///   - taskInfo: The task information to execute
    ///   - verbose: Whether to output detailed information
    @discardableResult
    private func executeTaskWithMetrics(taskInfo: inout TaskInfo, verbose: Bool = false)
        async throws -> DownloadSummary
    {
        let workDir = try fileSystem.createTemporaryDirectory(taskInfo.url.absoluteString)
        logger.debug("Creating temporary directory: \(workDir.path)", category: .fileSystem)
        defer {
            do {
                try fileSystem.removeItem(at: workDir)
                logger.debug("Cleaned up temporary directory: \(workDir.path)", category: .fileSystem)
            } catch {
                logger.warning(
                    "Failed to clean up temporary directory \(workDir.path): \(error.localizedDescription)",
                    category: .fileSystem)
            }
        }
        
        // Step 1: Download (or read) M3U8 content
        let downloadStartTime = Date()
        var (content, effectiveBaseUrl) = try await downloadAndParseContent(
            taskInfo: taskInfo, verbose: verbose)
        guard !content.isEmpty else {
            throw ProcessingError.emptyContent()
        }
        
        // Step 1b: Master playlist → pick a variant and continue with its media playlist
        if M3U8Parser.detectPlaylistType(content) == .master {
            (content, effectiveBaseUrl) = try await resolveMasterPlaylist(
                content, baseURL: effectiveBaseUrl, quality: taskInfo.quality,
                eventHandler: taskInfo.eventHandler)
        }
        
        // Step 2: Parse playlist
        let parseResult = try parser.parseContent(content, baseURL: effectiveBaseUrl, type: .media)
        
        taskInfo.metrics.downloadDuration = Date().timeIntervalSince(downloadStartTime)
        
        // Step 3: Process segments
        let processingStartTime = Date()
        
        switch parseResult {
        case .media(let mediaPlaylist):
            var segments = try Self.resolveSegments(of: mediaPlaylist)
            let plan = try EncryptionPlan.make(
                content: content, baseURL: mediaPlaylist.baseUrl, strategy: taskInfo.decryptionStrategy)
            guard plan.segments.count == segments.count else {
                throw ProcessingError.noValidSegments()
            }
            if plan.requiresFFmpegDecryption {
                // SAMPLE-AES: FFmpeg decrypts while combining, from a local playlist
                logger.debug("Playlist uses SAMPLE-AES; FFmpeg will decrypt", category: .processing)
                try writeLocalPlaylist(
                    content, segments: segments, baseURL: mediaPlaylist.baseUrl, in: workDir)
                try processUpdateCustomKeyAndIV(mediaPlaylist, taskInfo: taskInfo, in: workDir)
            } else {
                // AES-128: segments are decrypted in-process right after download
                for index in segments.indices {
                    segments[index].encryption = plan.segments[index]
                }
            }
            try await processMediaPlaylistOptimized(
                mediaPlaylist, segments: segments, taskInfo: &taskInfo, in: workDir,
                ffmpegDecrypts: plan.requiresFFmpegDecryption, verbose: verbose)
        case .master:
            throw ProcessingError.masterPlaylistsNotSupported()
        case .cancelled:
            throw ProcessingError.operationCancelled("parsing")
        }
        
        taskInfo.metrics.processingDuration = Date().timeIntervalSince(processingStartTime)
        
        // Step 4: Copy file to destination
        let (outputURL, renamed) = try processCopyFile(taskInfo, from: workDir)
        logger.info(
            "File saved as \(outputURL.path) | Size: \(formatBytes(taskInfo.metrics.totalBytes))",
            category: .fileSystem)
        
        // Step 5: Report the result
        let metrics = taskInfo.metrics
        let segmentDownload = max(0, metrics.processingDuration - metrics.combineDuration)
        let summary = DownloadSummary(
            outputURL: outputURL,
            renamedBecauseExisting: renamed,
            totalBytes: metrics.totalBytes,
            segmentCount: metrics.segmentCount,
            downloadDuration: metrics.downloadDuration + segmentDownload,
            combineDuration: metrics.combineDuration
        )
        emit(.completed(summary), to: taskInfo.eventHandler)
        return summary
    }
    
    /// Download (or read) the playlist content of the task
    /// 
    /// - Parameters:
    ///   - taskInfo: The task information
    ///   - verbose: Whether to output detailed information
    /// - Returns: The playlist text and the base URL for resolving relative URIs
    private func downloadAndParseContent(taskInfo: TaskInfo, verbose: Bool = false) async throws
        -> (String, URL)
    {
        let baseUrl = taskInfo.baseUrl ?? taskInfo.url.deletingLastPathComponent()
        if case .local = taskInfo.method {
            logger.debug("Reading from local file: \(taskInfo.url.path)", category: .fileSystem)
            return (try fileSystem.content(at: taskInfo.url), baseUrl)
        } else {
            logger.debug(
                "Downloading from network: \(taskInfo.url.absoluteString)", category: .network)
            return (try await downloader.downloadContent(from: taskInfo.url), baseUrl)
        }
    }
    
    /// Selects a variant from a master playlist and loads its media playlist.
    /// 
    /// - Parameters:
    ///   - content: Master playlist text
    ///   - baseURL: Base URL of the master playlist
    ///   - quality: Which variant to pick
    ///   - eventHandler: Receives the variant selection and warnings
    /// - Returns: The variant's media playlist text and the base URL for its segments
    /// - Throws: `ProcessingError.noUsableVariant` if no variant can be resolved,
    ///   `ProcessingError.masterPlaylistsNotSupported` if the variant is itself a master playlist
    private func resolveMasterPlaylist(
        _ content: String, baseURL: URL, quality: DownloadQuality, eventHandler: DownloadEventHandler?
    ) async throws -> (String, URL) {
        guard case .master(let master) = try parser.parseContent(content, baseURL: baseURL, type: .master),
              let variant = master.preferredVariant(for: quality),
              let variantURL = master.url(for: variant) else {
            throw ProcessingError.noUsableVariant()
        }
        
        logger.info(
            "Master playlist with \(master.tags.streamTags.count) variant(s); selected \(variant.summary)",
            category: .parsing)
        emit(.variantSelected(VariantSelection(
            summary: variant.summary,
            bandwidth: variant.bandwidth,
            resolution: variant.resolution.isEmpty ? nil : variant.resolution,
            quality: quality,
            availableVariants: master.tags.streamTags.count
        )), to: eventHandler)
        if !master.separateAudioRenditions(for: variant).isEmpty {
            let message = "The selected variant uses a separate audio rendition (AUDIO=\"\(variant.audio ?? "")\"); "
                + "separate audio tracks are not downloaded yet, so the output may have no sound."
            logger.warning(message, category: .parsing)
            emit(.warning(message), to: eventHandler)
        }
        
        let variantContent: String
        if variantURL.isFileURL {
            variantContent = try fileSystem.content(at: variantURL)
        } else {
            variantContent = try await downloader.downloadContent(from: variantURL)
        }
        guard !variantContent.isEmpty else {
            throw ProcessingError.emptyContent()
        }
        guard M3U8Parser.detectPlaylistType(variantContent) == .media else {
            throw ProcessingError.masterPlaylistsNotSupported()
        }
        return (variantContent, variantURL.deletingLastPathComponent())
    }
    
    // MARK: - Segment Resolution & Local Playlist
    
    /// A media segment resolved to its remote URL and its local file name.
    struct ResolvedSegment: Sendable, Equatable {
        /// Absolute remote URL of the segment
        let url: URL
        /// File name used inside the task's working directory (index-based, collision-free)
        let localName: String
        /// AES-128 encryption of this segment, decrypted in-process after download
        var encryption: SegmentEncryption? = nil
    }
    
    /// Resolves every media segment to an absolute URL and a unique local file name.
    /// 
    /// Local names are derived from the segment's position (`segment_000000.ts`, ...),
    /// never from the remote path, so segments that share a file name
    /// (e.g. `video.ts?part=1`, `video.ts?part=2`) cannot overwrite each other, and
    /// remote names such as `..` cannot escape the working directory.
    /// 
    /// - Throws: `ProcessingError.noValidSegments` if the playlist has no segments,
    ///   `ProcessingError.invalidURL` if any segment URI cannot be resolved
    ///   (instead of silently dropping it and producing an incomplete video).
    static func resolveSegments(of playlist: MediaPlaylist) throws -> [ResolvedSegment] {
        let mediaSegments = playlist.tags.mediaSegments
        guard !mediaSegments.isEmpty else {
            throw ProcessingError.noValidSegments()
        }
        return try mediaSegments.enumerated().map { index, segment in
            guard let url = resolveURI(segment.uri, relativeTo: playlist.baseUrl) else {
                throw ProcessingError.invalidURL(segment.uri)
            }
            return ResolvedSegment(url: url, localName: localSegmentName(index: index, for: url))
        }
    }
    
    /// Resolves a (possibly relative, possibly unescaped) URI against a base URL.
    static func resolveURI(_ uri: String, relativeTo baseURL: URL?) -> URL? {
        let trimmed = uri.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let candidate = URL(string: trimmed, relativeTo: baseURL)
            ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                .flatMap { URL(string: $0, relativeTo: baseURL) }
        guard let resolved = candidate?.absoluteURL, resolved.scheme != nil else {
            return nil
        }
        return resolved
    }
    
    /// Builds an index-based local file name, keeping a sane extension from the remote URL.
    static func localSegmentName(index: Int, for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        let isSafeExtension = !ext.isEmpty && ext.count <= 5 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        return String(format: "segment_%06d.%@", index, isSafeExtension ? ext : "ts")
    }
    
    /// Writes the playlist used by FFmpeg for decrypt+combine into the working directory.
    /// 
    /// Segment URIs are replaced by their local file names, and relative `URI="..."`
    /// attributes (keys, init sections) are made absolute so they still resolve after
    /// the playlist has been moved out of its original location.
    private func writeLocalPlaylist(
        _ content: String, segments: [ResolvedSegment], baseURL: URL?, in workDir: URL
    ) throws {
        let lines = M3U8Parser.normalizedLines(content)
        var output: [String] = []
        output.reserveCapacity(lines.count)
        var segmentIndex = 0
        var expectURI = false
        
        for line in lines {
            if line.hasPrefix(EXTINF.tag) {
                expectURI = true
                output.append(line)
            } else if expectURI && !line.hasPrefix("#") {
                expectURI = false
                guard segmentIndex < segments.count else {
                    throw ProcessingError.noValidSegments()
                }
                output.append(segments[segmentIndex].localName)
                segmentIndex += 1
            } else if line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-MAP:") {
                output.append(Self.absolutizingURIAttribute(in: line, baseURL: baseURL))
            } else {
                output.append(line)
            }
        }
        
        guard segmentIndex == segments.count else {
            throw ProcessingError.noValidSegments()
        }
        
        let localM3U8File = workDir.appendingPathComponent(Constants.FileNames.localM3U8)
        try output.joined(separator: "\n").appending("\n")
            .write(to: localM3U8File, atomically: true, encoding: .utf8)
        logger.debug("M3U8 content saved to \(localM3U8File.path)", category: .fileSystem)
    }
    
    /// Rewrites a relative `URI="..."` attribute in a tag line to an absolute URL.
    static func absolutizingURIAttribute(in line: String, baseURL: URL?) -> String {
        guard let baseURL,
              let start = line.range(of: "URI=\""),
              let end = line[start.upperBound...].firstIndex(of: "\"") else {
            return line
        }
        let uri = String(line[start.upperBound..<end])
        guard URL(string: uri)?.scheme == nil,
              let absolute = resolveURI(uri, relativeTo: baseURL) else {
            return line
        }
        return line.replacingCharacters(in: start.upperBound..<end, with: absolute.absoluteString)
    }

    /// Process update custom key and iv
    /// 
    /// This method updates the custom key and iv in the local m3u8 file.
    /// 
    /// - Parameters:
    ///   - playlist: The media playlist to process
    ///   - taskInfo: The task information
    ///   - workDir: The task's working directory
    /// - Throws: `ProcessingError` if the m3u8 file cannot be updated
    private func processUpdateCustomKeyAndIV(
        _ playlist: MediaPlaylist, taskInfo: TaskInfo, in workDir: URL
    ) throws {
        guard taskInfo.decryptionStrategy != .normal else {
            return
        }
        
        var key: String?
        var iv: String?

        if case .customAES128(let decryptionKey, let decryptionIV) = taskInfo.decryptionStrategy {
            let normalizedKey = decryptionKey.normalizedHexDigits
            key = normalizedKey.isEmpty ? nil : normalizedKey
            if let decryptionIV {
                let normalizedIV = decryptionIV.normalizedHexDigits
                iv = normalizedIV.isEmpty ? nil : normalizedIV
            }
        }

        guard key != nil || iv != nil else {
            return
        }

        logger.debug("Custom key/iv are provided, will update local m3u8 file...", category: .processing)
        let m3u8Path = workDir.appendingPathComponent(Constants.FileNames.localM3U8)
        let m3u8Content = try String(contentsOf: m3u8Path, encoding: .utf8)

        if let keySegment = playlist.tags.keySegments.first {
            var newKeyLine = "#EXT-X-KEY:"
            if keySegment.method.uppercased() != "NONE" {
                newKeyLine += "METHOD=\(keySegment.method.uppercased())"
            }

            if key != nil {
                newKeyLine += ",URI=\"\(Constants.FileNames.decryptionKey)\""
            } else {
                let keyURI = URL(string: keySegment.uri)?.scheme != nil
                    ? keySegment.uri
                    : (Self.resolveURI(keySegment.uri, relativeTo: playlist.baseUrl)?.absoluteString ?? keySegment.uri)
                newKeyLine += ",URI=\"\(keyURI)\""
            }

            if let iv, let ivAttribute = iv.m3u8IVAttributeFragment {
                newKeyLine += ivAttribute
            } else if let ivAttribute = keySegment.iv.m3u8IVAttributeFragment {
                newKeyLine += ivAttribute
            }

            var newContent = m3u8Content
            let keyRegex = try NSRegularExpression(
                pattern: #"^#EXT-X-KEY:.*$"#, options: [.anchorsMatchLines])
            let fullRange = NSRange(location: 0, length: newContent.utf16.count)
            if keyRegex.firstMatch(in: newContent, options: [], range: fullRange) != nil {
                newContent = keyRegex.stringByReplacingMatches(
                    in: newContent,
                    options: [],
                    range: fullRange,
                    withTemplate: NSRegularExpression.escapedTemplate(for: newKeyLine)
                )
            }
            try newContent.write(to: m3u8Path, atomically: true, encoding: .utf8)
        }

        // create key file
        if let key = key {
            let keyFileURL = workDir.appendingPathComponent(Constants.FileNames.decryptionKey)
            guard let keyData = Data(hexString: key) else {
                throw ProcessingError.invalidHexString(key)
            }
            try keyData.write(to: keyFileURL, options: .atomic)
            logger.debug("Custom key file created at \(keyFileURL.path)", category: .fileSystem)
        }
    }
    
    /// Process a media playlist
    /// 
    /// Downloads all segments (with progress tracking) into the working directory
    /// using their index-based local names, then combines them in playlist order.
    /// 
    /// - Parameters:
    ///   - playlist: The media playlist to process
    ///   - segments: Resolved segments (remote URL + local name), in playlist order
    ///   - taskInfo: The task information to update
    ///   - workDir: The task's working directory
    ///   - verbose: Whether to output detailed information
    private func processMediaPlaylistOptimized(
        _ playlist: MediaPlaylist,
        segments: [ResolvedSegment],
        taskInfo: inout TaskInfo,
        in workDir: URL,
        ffmpegDecrypts: Bool,
        verbose: Bool = false
    ) async throws {
        taskInfo.metrics.segmentCount = segments.count
        
        // Download segments with progress tracking
        updateStatus(taskInfo.id, .downloading(progress: 0))
        taskInfo.metrics.totalBytes = try await downloadSegmentsWithProgress(
            segments, to: workDir, taskId: taskInfo.id, eventHandler: taskInfo.eventHandler)
        logger.debug(
            "Total processed: \(formatBytes(taskInfo.metrics.totalBytes)) data", category: .download
        )
        
        // Combine segments
        let outputPath = workDir.appendingPathComponent(
            getOutputFileName(from: taskInfo.url, customName: nil))
        let combineStartTime = Date()
        updateStatus(taskInfo.id, .processing)
        emit(.combining, to: taskInfo.eventHandler)
        if ffmpegDecrypts {
            logger.debug("Decrypting video segments with FFmpeg, and combining...", category: .processing)
            try await processor.decryptAndCombineSegments(
                in: workDir,
                with: Constants.FileNames.localM3U8,
                outputFile: outputPath
            )
        } else {
            logger.debug("Combining video segments...", category: .processing)
            try await processor.combineSegments(
                in: workDir,
                outputFile: outputPath,
                segmentOrder: segments.map(\.localName)
            )
        }
        taskInfo.metrics.combineDuration = Date().timeIntervalSince(combineStartTime)
        
        logger.debug("Video processing completed successfully", category: .processing)
    }
    
    /// Process the final copy of the file
    /// 
    /// Copies the processed file to the output directory. If the target name is taken,
    /// `name_1.ext`, `name_2.ext`, ... are tried until a free name is found.
    /// Failures are propagated instead of being reported as success.
    /// 
    /// - Parameters:
    ///   - taskInfo: The task information
    ///   - workDir: The task's working directory containing the combined file
    /// - Returns: The final output URL and whether a suffix had to be added
    private func processCopyFile(_ taskInfo: TaskInfo, from workDir: URL) throws -> (URL, Bool) {
        let outputFileName = getOutputFileName(from: taskInfo.url, customName: taskInfo.fileName)
        let source = workDir.appendingPathComponent(getOutputFileName(from: taskInfo.url, customName: nil))
        
        let ext = (outputFileName as NSString).pathExtension
        let base = (outputFileName as NSString).deletingPathExtension
        var outputPath = taskInfo.savedDirectory.appendingPathComponent(outputFileName)
        var suffix = 0
        while fileSystem.fileExists(at: outputPath) {
            suffix += 1
            let candidate = ext.isEmpty ? "\(base)_\(suffix)" : "\(base)_\(suffix).\(ext)"
            outputPath = taskInfo.savedDirectory.appendingPathComponent(candidate)
        }
        
        try fileSystem.copyItem(at: source, to: outputPath)
        return (outputPath, suffix > 0)
    }
    
    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }
    
    /// Download segments with progress tracking and live throughput metrics.
    /// 
    /// Downloads with bounded concurrency and saves each segment under its
    /// index-based local name.
    /// 
    /// - Parameters:
    ///   - segments: Resolved segments, in playlist order
    ///   - directory: Destination directory
    ///   - eventHandler: Receives a `.progress` event after each segment
    /// - Returns: Total number of bytes downloaded
    private func downloadSegmentsWithProgress(
        _ segments: [ResolvedSegment], to directory: URL, taskId: String, eventHandler: DownloadEventHandler?
    ) async throws -> Int64 {
        let (totalSegments, downloadStartTime) = (segments.count, Date())
        var (completedSegments, totalDownloadedBytes) = (0, Int64(0))
        
        let maxConcurrency = max(1, min(configuration.maxConcurrentDownloads, totalSegments))
        let configuration = self.configuration
        // Keys are fetched once each, with the same headers and retries as playlists
        let downloader = self.downloader
        let keyStore = KeyStore { url in try await downloader.downloadRawData(from: url) }
        
        try await withThrowingTaskGroup(of: Int64.self) { group in
            var nextIndex = 0
            
            func addNext() {
                let segment = segments[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await self.downloadSingleSegmentWithProgress(
                        url: segment.url,
                        to: directory.appendingPathComponent(segment.localName),
                        config: configuration,
                        encryption: segment.encryption,
                        keyStore: keyStore)
                }
            }
            
            // Start initial batch of downloads
            while nextIndex < min(maxConcurrency, totalSegments) {
                addNext()
            }
            
            // Process completed downloads and start new ones
            while let downloadedBytes = try await group.next() {
                completedSegments += 1
                totalDownloadedBytes += downloadedBytes
                let elapsedTime = Date().timeIntervalSince(downloadStartTime)
                let downloadSpeed = elapsedTime > 0 ? Double(totalDownloadedBytes) / elapsedTime : 0
                updateStatus(taskId, .downloading(progress: Double(completedSegments) / Double(totalSegments)))
                if eventHandler != nil {
                    // Sizes are unknown up front: extrapolate from completed segments
                    let averageSegmentBytes = Double(totalDownloadedBytes) / Double(completedSegments)
                    let secondsPerSegment = elapsedTime / Double(completedSegments)
                    emit(.progress(DownloadProgress(
                        totalSegments: totalSegments,
                        completedSegments: completedSegments,
                        totalBytes: Int64(averageSegmentBytes * Double(totalSegments)),
                        downloadedBytes: totalDownloadedBytes,
                        state: completedSegments == totalSegments ? .processing : .downloading,
                        estimatedTimeRemaining: secondsPerSegment * Double(totalSegments - completedSegments),
                        downloadSpeed: downloadSpeed
                    )), to: eventHandler)
                }
                
                if nextIndex < totalSegments {
                    addNext()
                }
            }
        }
        return totalDownloadedBytes
    }
    
    /// Download a single segment to an explicit destination file
    /// 
    /// - Parameters:
    ///   - url: The URL of the segment to download
    ///   - destinationURL: The local file to write the segment to
    ///   - config: The configuration to use for the download
    /// - Returns: The number of bytes downloaded
    private nonisolated func downloadSingleSegmentWithProgress(
        url: URL, to destinationURL: URL, config: DIConfiguration,
        encryption: SegmentEncryption?, keyStore: KeyStore
    ) async throws -> Int64 {
        var request = URLRequest(url: url, timeoutInterval: config.downloadTimeout)
        
        // Add default headers
        for (key, value) in config.defaultHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        
        let (location, response) = try await networkClient.download(for: request)
        do {
            try NetworkError.validateHTTPResponse(response, url: url)
        } catch {
            try? fileSystem.removeItem(at: location)
            throw error
        }
        
        if fileSystem.fileExists(at: destinationURL) {
            try fileSystem.removeItem(at: destinationURL)
        }
        try fileSystem.copyItem(at: location, to: destinationURL)
        try? fileSystem.removeItem(at: location) // Clean up temp file
        
        let fileSize = (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        
        if let encryption {
            let key = try await keyStore.key(for: encryption.key)
            let ciphertext = try Data(contentsOf: destinationURL)
            let plaintext: Data
            do {
                plaintext = try AES128CBC.decrypt(ciphertext, key: key, iv: encryption.iv)
            } catch let error as ProcessingError where error.code == 4022 {
                throw ProcessingError.decryptionFailed("\(url.lastPathComponent): \(error.message)")
            }
            try plaintext.write(to: destinationURL, options: .atomic)
        }
        return Int64(fileSize)
    }
}
 
// MARK: - Performance Metrics

/// Aggregated performance metrics across all completed tasks
/// 
/// This struct provides performance statistics for monitoring and optimization.
/// All time values represent cumulative totals across all completed tasks.
public struct PerformanceMetrics: Sendable {
    /// Number of tasks that have completed successfully
    public let completedTasks: Int
    
    /// Number of currently active tasks
    public let activeTasks: Int
    
    /// Average time spent downloading across all completed tasks (in seconds)
    public let averageDownloadTime: TimeInterval
    
    /// Average time spent processing across all completed tasks (in seconds)
    public let averageProcessingTime: TimeInterval
    
    /// Cumulative total time across all completed tasks (in seconds)
    /// 
    /// This is the sum of all download and processing times from completed tasks.
    /// Note: For concurrent tasks, this may exceed the actual wall-clock time.
    public let cumulativeTaskTime: TimeInterval
}

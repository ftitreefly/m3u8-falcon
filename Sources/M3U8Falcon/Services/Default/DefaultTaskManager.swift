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
    
    /// Segment download naming and combination mode
    let mode: DownloadMode
    
    /// Whether to keep the temporary segment directory on disk
    let keepTempFiles: Bool
    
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
            mode: request.mode,
            keepTempFiles: request.keepTempFiles,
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
        let keepTempFiles = taskInfo.keepTempFiles
        let eventHandler = taskInfo.eventHandler
        var taskSucceeded = false
        logger.debug("Creating temporary directory: \(workDir.path)", category: .fileSystem)
        defer {
            if keepTempFiles {
                logger.info("Temporary directory retained: \(workDir.path)", category: .fileSystem)
                if !taskSucceeded {
                    emit(.warning("Temporary files kept at \(workDir.path)"), to: eventHandler)
                }
            } else {
                do {
                    try fileSystem.removeItem(at: workDir)
                    logger.debug("Cleaned up temporary directory: \(workDir.path)", category: .fileSystem)
                } catch {
                    logger.warning(
                        "Failed to clean up temporary directory \(workDir.path): \(error.localizedDescription)",
                        category: .fileSystem)
                }
            }
        }
        
        // Step 1: Download (or read) M3U8 content
        let downloadStartTime = Date()
        var (content, effectiveBaseUrl) = try await downloadAndParseContent(
            taskInfo: taskInfo, verbose: verbose)
        guard !content.isEmpty else {
            throw ProcessingError.emptyContent()
        }
        
        // Step 1b: Master playlist → save master_file.m3u8, pick a variant and continue with its media playlist
        var separateAudioURL: URL?
        if M3U8Parser.detectPlaylistType(content) == .master {
            let masterM3U8File = workDir.appendingPathComponent(Constants.FileNames.masterM3U8)
            try content.write(to: masterM3U8File, atomically: true, encoding: .utf8)
            logger.debug("Master M3U8 content saved to \(masterM3U8File.path)", category: .fileSystem)
            let resolved = try await resolveMasterPlaylist(
                content, baseURL: effectiveBaseUrl, quality: taskInfo.quality,
                eventHandler: taskInfo.eventHandler)
            content = resolved.content
            effectiveBaseUrl = resolved.baseURL
            separateAudioURL = resolved.audioURL
        }
        
        // Always persist original media playlist as local_file.m3u8 in the working directory
        let originalM3U8File = workDir.appendingPathComponent(Constants.FileNames.localM3U8)
        try content.write(to: originalM3U8File, atomically: true, encoding: .utf8)
        logger.debug("Original M3U8 content saved to \(originalM3U8File.path)", category: .fileSystem)
        
        // Step 2: Parse playlist
        let parseResult = try parser.parseContent(content, baseURL: effectiveBaseUrl, type: .media)
        
        taskInfo.metrics.downloadDuration = Date().timeIntervalSince(downloadStartTime)
        
        // Step 3: Process segments
        let processingStartTime = Date()
        
        switch parseResult {
        case .media(let mediaPlaylist):
            var segments = try Self.resolveSegments(
                of: mediaPlaylist, content: content, mode: taskInfo.mode)
            if taskInfo.mode.download == .original {
                let uniqueNames = Set(segments.map(\.localName))
                if uniqueNames.count < segments.count {
                    throw ProcessingError.pipelineModeMismatch(
                        "Playlist contains \(segments.count) segments that collide into \(uniqueNames.count) local filename(s) under download strategy 1; use download strategy 2 or 3 (e.g. --mode 2\(taskInfo.mode.combine.rawValue) or --mode 3\(taskInfo.mode.combine.rawValue))."
                    )
                }
            }
            let plan = try EncryptionPlan.make(
                content: content, baseURL: mediaPlaylist.baseUrl, strategy: taskInfo.decryptionStrategy)
            guard plan.segments.count == segments.count else {
                throw ProcessingError.noValidSegments()
            }
            // Always write local_file_reformatted.m3u8 (with local segment names) and any custom decryption_key.key
            try writeReformattedLocalPlaylist(
                content, segments: segments, baseURL: mediaPlaylist.baseUrl, in: workDir)
            try processUpdateCustomKeyAndIV(mediaPlaylist, taskInfo: taskInfo, in: workDir)
            if plan.requiresFFmpegDecryption {
                // SAMPLE-AES: FFmpeg decrypts while combining, from the reformatted local playlist
                logger.debug("Playlist uses SAMPLE-AES; FFmpeg will decrypt", category: .processing)
            } else {
                // AES-128: segments are decrypted in-process right after download
                for index in segments.indices {
                    segments[index].encryption = plan.segments[index]
                    segments[index].initializationEncryption = plan.initializations[index]
                }
            }
            try await processMediaPlaylistOptimized(
                mediaPlaylist, segments: segments, taskInfo: &taskInfo, in: workDir,
                ffmpegDecrypts: plan.requiresFFmpegDecryption,
                ffmpegKeys: plan.ffmpegKeys,
                outputFileName: getOutputFileName(from: taskInfo.url, customName: nil),
                verbose: verbose)
        case .master:
            throw ProcessingError.masterPlaylistsNotSupported()
        case .cancelled:
            throw ProcessingError.operationCancelled("parsing")
        }

        if let separateAudioURL {
            let videoSegmentCount = taskInfo.metrics.segmentCount
            let videoBytes = taskInfo.metrics.totalBytes
            let videoCombineDuration = taskInfo.metrics.combineDuration
            try await downloadAndMuxSeparateAudio(
                audioPlaylistURL: separateAudioURL,
                videoOutput: workDir.appendingPathComponent(
                    getOutputFileName(from: taskInfo.url, customName: nil)),
                taskInfo: &taskInfo,
                workDir: workDir
            )
            taskInfo.metrics.segmentCount += videoSegmentCount
            taskInfo.metrics.totalBytes += videoBytes
            taskInfo.metrics.combineDuration += videoCombineDuration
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
            combineDuration: metrics.combineDuration,
            tempDirectoryURL: keepTempFiles ? workDir : nil
        )
        taskSucceeded = true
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
    ) async throws -> (content: String, baseURL: URL, audioURL: URL?) {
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
        var audioURL: URL?
        if let rendition = master.preferredAudioRendition(for: variant) {
            audioURL = Self.resolveURI(rendition.uri, relativeTo: master.baseUrl ?? baseURL)
            if audioURL == nil {
                let message = "The selected variant uses a separate audio rendition (AUDIO=\"\(variant.audio ?? "")\") "
                    + "whose URI could not be resolved; the output may have no sound."
                logger.warning(message, category: .parsing)
                emit(.warning(message), to: eventHandler)
            }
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
        return (variantContent, variantURL.deletingLastPathComponent(), audioURL)
    }
    
    // MARK: - Segment Resolution & Local Playlist
    
    /// A media segment resolved to its remote URL and its local file name.
    struct ResolvedSegment: Sendable, Equatable {
        /// Absolute remote URL of the segment
        let url: URL
        /// File name used inside the task's working directory (index-based, collision-free)
        let localName: String
        /// AES-128 encryption of this segment, decrypted in-process after download
        var encryption: SegmentEncryption?
        /// AES-128 encryption active at this segment's `#EXT-X-MAP` tag, if any
        var initializationEncryption: SegmentEncryption?
        /// Optional `#EXT-X-BYTERANGE` of this segment
        var byteRange: MediaByteRange?
        /// Local file name of the `#EXT-X-MAP` initialization section, if any
        var initializationLocalName: String?
        /// Remote URL of the initialization section
        var initializationURL: URL?
        /// Optional byte range of the initialization section
        var initializationByteRange: MediaByteRange?
    }
    
    /// Resolves every media segment to an absolute URL and a local file name according to `mode`.
    /// 
    /// - In `.default` mode (Scheme 1), segments keep their remote filename (`url.lastPathComponent`).
    /// - In `.sequential` mode (Scheme 2), local names are derived from the segment's playlist
    ///   position (`segment_000000.ts`, ...), normalizing missing or non-media extensions to `.ts`.
    /// 
    /// - Throws: `ProcessingError.noValidSegments` if the playlist has no segments,
    ///   `ProcessingError.invalidURL` if any segment URI cannot be resolved
    ///   (instead of silently dropping it and producing an incomplete video).
    static func resolveSegments(
        of playlist: MediaPlaylist, content: String? = nil, mode: DownloadMode = .default
    ) throws -> [ResolvedSegment] {
        let mediaSegments = playlist.tags.mediaSegments
        guard !mediaSegments.isEmpty else {
            throw ProcessingError.noValidSegments()
        }
        let layout = content.map(MediaSegmentLayout.parse) ?? []
        var mapNames: [String: String] = [:]
        var nextMapIndex = 0
        return try mediaSegments.enumerated().map { index, segment in
            guard let url = resolveURI(segment.uri, relativeTo: playlist.baseUrl) else {
                throw ProcessingError.invalidURL(segment.uri)
            }
            let localName: String
            switch mode.download {
            case .original:
                localName = originalSegmentName(index: index, for: url)
            case .sequential, .sanitized:
                localName = localSegmentName(index: index, for: url)
            }
            var resolved = ResolvedSegment(url: url, localName: localName)
            if index < layout.count {
                resolved.byteRange = layout[index].byteRange
                if let initialization = layout[index].initialization {
                    guard let mapURL = resolveURI(initialization.uri, relativeTo: playlist.baseUrl) else {
                        throw ProcessingError.invalidURL(initialization.uri)
                    }
                    let mapKey = mapURL.absoluteString + "|" + (initialization.byteRange.map { "\($0.offset ?? -1):\($0.length)" } ?? "")
                    let mapName: String
                    if let existing = mapNames[mapKey] {
                        mapName = existing
                    } else {
                        let ext = mapURL.pathExtension.isEmpty ? "mp4" : mapURL.pathExtension
                        mapName = String(format: "init_%06d.%@", nextMapIndex, ext)
                        nextMapIndex += 1
                        mapNames[mapKey] = mapName
                    }
                    resolved.initializationLocalName = mapName
                    resolved.initializationURL = mapURL
                    resolved.initializationByteRange = initialization.byteRange
                }
            }
            return resolved
        }
    }
    
    /// Resolves a (possibly relative, possibly unescaped) URI against a base URL.
    static func resolveURI(_ uri: String, relativeTo baseURL: URL?) -> URL? {
        let trimmed = uri.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }
        let candidate = URL(string: trimmed, relativeTo: baseURL)
            ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                .flatMap { URL(string: $0, relativeTo: baseURL) }
        guard let resolved = candidate?.absoluteURL, resolved.scheme != nil else {
            return nil
        }
        return resolved
    }
    
    /// Preserves the original remote filename (`url.lastPathComponent`) for `.default` mode,
    /// falling back to an index-based `.ts` name only if the URL has no safe basename.
    static func originalSegmentName(index: Int, for url: URL) -> String {
        let name = url.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != "..",
              !name.contains("/"), !name.contains("\\") else {
            return String(format: "segment_%06d.ts", index)
        }
        return name
    }
    
    /// Builds an index-based local file name for `.sequential` mode, preserving known HLS media extensions and defaulting others to `.ts`.
    static func localSegmentName(index: Int, for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        let resolvedExtension = DefaultVideoProcessor.supportedSegmentExtensions.contains(ext) ? ext : "ts"
        return String(format: "segment_%06d.%@", index, resolvedExtension)
    }
    
    /// Writes `local_file_reformatted.m3u8` into the working directory.
    /// 
    /// Segment URIs are replaced by their local file names, and relative `URI="..."`
    /// attributes (keys, init sections) are made absolute so they still resolve after
    /// the playlist has been moved out of its original location.
    private func writeReformattedLocalPlaylist(
        _ content: String, segments: [ResolvedSegment], baseURL: URL?, in workDir: URL
    ) throws {
        let lines = M3U8Parser.normalizedLines(content)
        var output: [String] = []
        output.reserveCapacity(lines.count)
        var segmentIndex = 0
        var index = 0
        
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix(EXTINF.tag) {
                if index + 1 < lines.count,
                   !lines[index + 1].hasPrefix("#"),
                   (try? TagCreation.createTag(EXTINF.self, text: "\(line)\n\(lines[index + 1])")) != nil {
                    guard segmentIndex < segments.count else {
                        throw ProcessingError.noValidSegments()
                    }
                    output.append(line)
                    output.append(segments[segmentIndex].localName)
                    segmentIndex += 1
                    index += 2
                    continue
                }
                // Skip dangling or malformed #EXTINF lines (consistent with M3U8Parser)
                index += (index + 1 < lines.count && !lines[index + 1].hasPrefix("#")) ? 2 : 1
                continue
            } else if line.hasPrefix("#EXT-X-KEY:") {
                output.append(Self.absolutizingURIAttribute(in: line, baseURL: baseURL))
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let rewritten: String
                if segmentIndex < segments.count, let mapName = segments[segmentIndex].initializationLocalName {
                    rewritten = Self.replacingURIAttribute(in: line, with: mapName)
                } else {
                    rewritten = Self.absolutizingURIAttribute(in: line, baseURL: baseURL)
                }
                // Local init files are already sliced when MAP carried BYTERANGE.
                output.append(Self.removingAttribute("BYTERANGE", from: rewritten))
            } else if line.hasPrefix(EXT_X_BYTERANGE.tag) {
                // Local segment files are already sliced to the declared range.
                index += 1
                continue
            } else {
                output.append(line)
            }
            index += 1
        }
        
        guard segmentIndex == segments.count else {
            throw ProcessingError.noValidSegments()
        }
        
        let reformattedM3U8File = workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted)
        try output.joined(separator: "\n").appending("\n")
            .write(to: reformattedM3U8File, atomically: true, encoding: .utf8)
        logger.debug("Reformatted M3U8 content saved to \(reformattedM3U8File.path)", category: .fileSystem)
    }
    
    /// Writes an FFmpeg concat `file_list.txt` into the working directory for the resolved segments.
    private func writeConcatFileList(for segments: [ResolvedSegment], in workDir: URL) throws {
        let concatURL = workDir.appendingPathComponent(Constants.FileNames.fileList)
        var content = String()
        content.reserveCapacity(segments.count * 40)
        for segment in segments {
            content += "file '\(DefaultVideoProcessor.escapeConcatPath(segment.localName))'\n"
        }
        try content.write(to: concatURL, atomically: true, encoding: .utf8)
    }
    
    /// Saves resolved AES-128 decryption key(s) into the working directory (`decryption_key.key`, ...)
    /// and rewrites remote key URIs in `local_file_reformatted.m3u8` to point to the local key file(s).
    private func persistResolvedKeys(from keyStore: KeyStore, to workDir: URL) async {
        let resolved = await keyStore.resolvedKeys()
        guard !resolved.isEmpty else { return }

        var uriReplacements: [(remoteURI: String, localName: String)] = []
        for (index, entry) in resolved.enumerated() {
            let keyFileName = index == 0
                ? Constants.FileNames.decryptionKey
                : "decryption_key_\(index + 1).key"
            let keyFileURL = workDir.appendingPathComponent(keyFileName)
            do {
                try entry.data.write(to: keyFileURL, options: .atomic)
                logger.debug("Decryption key saved to \(keyFileURL.path)", category: .fileSystem)
                if case .remote(let remoteURL) = entry.source {
                    uriReplacements.append((remoteURL.absoluteString, keyFileName))
                }
            } catch {
                logger.warning(
                    "Failed to save decryption key \(keyFileURL.path): \(error.localizedDescription)",
                    category: .fileSystem)
            }
        }

        guard !uriReplacements.isEmpty else { return }
        let reformattedURL = workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted)
        guard var reformatted = try? String(contentsOf: reformattedURL, encoding: .utf8) else { return }
        for (remoteURI, localName) in uriReplacements {
            reformatted = reformatted.replacingOccurrences(
                of: "URI=\"\(remoteURI)\"",
                with: "URI=\"\(localName)\""
            )
        }
        try? reformatted.write(to: reformattedURL, atomically: true, encoding: .utf8)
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

    static func replacingURIAttribute(in line: String, with replacement: String) -> String {
        guard let start = line.range(of: "URI=\""),
              let end = line[start.upperBound...].firstIndex(of: "\"") else {
            return line
        }
        return line.replacingCharacters(in: start.upperBound..<end, with: replacement)
    }

    /// Drops a quoted attribute such as `BYTERANGE="720@0"` from a tag line.
    static func removingAttribute(_ name: String, from line: String) -> String {
        let token = "\(name)=\""
        guard let start = line.range(of: token),
              let end = line[start.upperBound...].firstIndex(of: "\"") else {
            return line
        }
        var from = start.lowerBound
        if from > line.startIndex, line[line.index(before: from)] == "," {
            from = line.index(before: from)
        }
        var until = line.index(after: end)
        if from == start.lowerBound, until < line.endIndex, line[until] == "," {
            until = line.index(after: until)
        }
        var result = line
        result.removeSubrange(from..<until)
        return result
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

        logger.debug("Custom key/iv are provided, will update reformatted local m3u8 file...", category: .processing)
        let m3u8Path = workDir.appendingPathComponent(Constants.FileNames.localM3U8Reformatted)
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

            let rewritten = m3u8Content
                .components(separatedBy: .newlines)
                .map { line -> String in
                    guard line.hasPrefix("#EXT-X-KEY:") else { return line }
                    let attributes = EXT_X_KEY.getAttributes(
                        from: String(line.dropFirst("#EXT-X-KEY:".count)),
                        seperatedBy: ",",
                        extrasToRemove: ["\""]
                    )
                    let method = (attributes["METHOD"] ?? "NONE").uppercased()
                    return method == "NONE" ? line : newKeyLine
                }
                .joined(separator: "\n")
            try rewritten.write(to: m3u8Path, atomically: true, encoding: .utf8)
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
        ffmpegKeys: [SegmentEncryption] = [],
        outputFileName: String,
        verbose: Bool = false
    ) async throws {
        taskInfo.metrics.segmentCount = segments.count
        
        // Download segments with progress tracking
        updateStatus(taskInfo.id, .downloading(progress: 0))
        taskInfo.metrics.totalBytes = try await downloadSegmentsWithProgress(
            segments, to: workDir, taskId: taskInfo.id, mode: taskInfo.mode,
            eventHandler: taskInfo.eventHandler,
            ffmpegKeys: ffmpegKeys,
            prependInitialization: !ffmpegDecrypts)
        try writeConcatFileList(for: segments, in: workDir)
        logger.debug(
            "Total processed: \(formatBytes(taskInfo.metrics.totalBytes)) data", category: .download
        )
        
        // Combine segments
        let outputPath = workDir.appendingPathComponent(outputFileName)
        let combineStartTime = Date()
        updateStatus(taskInfo.id, .processing)
        emit(.combining, to: taskInfo.eventHandler)
        if ffmpegDecrypts {
            if taskInfo.mode.combine == .natural {
                logger.debug("SAMPLE-AES decryption combines via local playlist order instead of directory .ts scan", category: .processing)
            }
            logger.debug("Decrypting video segments with FFmpeg, and combining...", category: .processing)
            try await processor.decryptAndCombineSegments(
                in: workDir,
                with: Constants.FileNames.localM3U8,
                outputFile: outputPath,
                mode: taskInfo.mode
            )
        } else {
            logger.debug("Combining video segments (mode: \(taskInfo.mode.code))...", category: .processing)
            let segmentOrder: [String]? = (taskInfo.mode.combine == .natural)
                ? nil
                : segments.map(\.localName)
            try await processor.combineSegments(
                in: workDir,
                outputFile: outputPath,
                segmentOrder: segmentOrder,
                mode: taskInfo.mode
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
        _ segments: [ResolvedSegment], to directory: URL, taskId: String,
        mode: DownloadMode, eventHandler: DownloadEventHandler?,
        ffmpegKeys: [SegmentEncryption] = [],
        prependInitialization: Bool = true
    ) async throws -> Int64 {
        let (totalSegments, downloadStartTime) = (segments.count, Date())
        var (completedSegments, totalDownloadedBytes) = (0, Int64(0))
        
        let maxConcurrency = max(1, min(configuration.maxConcurrentDownloads, totalSegments))
        let configuration = self.configuration
        let sanitizeSegments = (mode.download == .sanitized)
        // Keys are fetched once each, with the same headers and retries as playlists
        let downloader = self.downloader
        let keyStore = KeyStore { url in
            if url.isFileURL {
                return try Data(contentsOf: url)
            }
            return try await downloader.downloadRawData(from: url)
        }
        let resourceCache = ResourceCache()

        for key in ffmpegKeys {
            _ = try await keyStore.key(for: key.key)
        }

        try await downloadInitializationSections(
            for: segments, to: directory, keyStore: keyStore,
            resourceCache: resourceCache, sanitizeDisguisedHeader: sanitizeSegments)
        
        do {
            try await withThrowingTaskGroup(of: Int64.self) { group in
                var nextIndex = 0
                
                func addNext() {
                    let segment = segments[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await self.downloadSingleSegmentWithProgress(
                            segment: segment,
                            to: directory.appendingPathComponent(segment.localName),
                            directory: directory,
                            config: configuration,
                            keyStore: keyStore,
                            resourceCache: resourceCache,
                            sanitizeDisguisedHeader: sanitizeSegments,
                            prependInitialization: prependInitialization)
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
        } catch {
            await persistResolvedKeys(from: keyStore, to: directory)
            throw error
        }
        await persistResolvedKeys(from: keyStore, to: directory)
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
        segment: ResolvedSegment, to destinationURL: URL, directory: URL, config: DIConfiguration,
        keyStore: KeyStore, resourceCache: ResourceCache,
        sanitizeDisguisedHeader: Bool = false,
        prependInitialization: Bool = true
    ) async throws -> Int64 {
        try await fetchResource(
            url: segment.url, byteRange: segment.byteRange, to: destinationURL,
            config: config, resourceCache: resourceCache)

        if let encryption = segment.encryption {
            try await decryptFile(at: destinationURL, encryption: encryption, keyStore: keyStore, label: segment.url.lastPathComponent)
        }
        
        if sanitizeDisguisedHeader {
            let stripped = try SegmentSanitizer.sanitizeSegmentFileIfNeeded(at: destinationURL)
            if stripped > 0 && config.logLevel >= .verbose {
                Logger.verbose(
                    "Stripped \(stripped)-byte disguised header from \(destinationURL.lastPathComponent)",
                    category: .processing
                )
            }
        }

        if prependInitialization, let initName = segment.initializationLocalName {
            let initURL = directory.appendingPathComponent(initName)
            var combined = try Data(contentsOf: initURL)
            combined.append(try Data(contentsOf: destinationURL))
            try combined.write(to: destinationURL, options: .atomic)
        }
        
        let fileSize = (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return Int64(fileSize)
    }

    private func downloadInitializationSections(
        for segments: [ResolvedSegment], to directory: URL, keyStore: KeyStore,
        resourceCache: ResourceCache, sanitizeDisguisedHeader: Bool
    ) async throws {
        var seen: Set<String> = []
        for segment in segments {
            guard let name = segment.initializationLocalName,
                  let url = segment.initializationURL,
                  seen.insert(name).inserted else { continue }
            let destination = directory.appendingPathComponent(name)
            try await fetchResource(
                url: url, byteRange: segment.initializationByteRange, to: destination,
                config: configuration, resourceCache: resourceCache)
            if let initEncryption = segment.initializationEncryption {
                try await decryptFile(at: destination, encryption: initEncryption, keyStore: keyStore, label: name)
            }
            if sanitizeDisguisedHeader {
                _ = try SegmentSanitizer.sanitizeSegmentFileIfNeeded(at: destination)
            }
        }
    }

    private nonisolated func fetchResource(
        url: URL, byteRange: MediaByteRange?, to destinationURL: URL,
        config: DIConfiguration, resourceCache: ResourceCache
    ) async throws {
        if fileSystem.fileExists(at: destinationURL) {
            try fileSystem.removeItem(at: destinationURL)
        }

        if url.isFileURL {
            if let byteRange {
                let data = try Data(contentsOf: url)
                try Self.slice(data, range: byteRange, label: url.lastPathComponent).write(to: destinationURL, options: .atomic)
            } else {
                try fileSystem.copyItem(at: url, to: destinationURL)
            }
            return
        }

        if let byteRange {
            let data = try await resourceCache.data(for: url) {
                try await self.downloadRemoteData(from: url, config: config)
            }
            try Self.slice(data, range: byteRange, label: url.lastPathComponent).write(to: destinationURL, options: .atomic)
            return
        }

        var request = URLRequest(url: url, timeoutInterval: config.downloadTimeout)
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
        try fileSystem.copyItem(at: location, to: destinationURL)
        try? fileSystem.removeItem(at: location)
    }

    private nonisolated func downloadRemoteData(from url: URL, config: DIConfiguration) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: config.downloadTimeout)
        for (key, value) in config.defaultHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await networkClient.data(for: request)
        try NetworkError.validateHTTPResponse(response, url: url)
        return data
    }

    private nonisolated func decryptFile(
        at url: URL, encryption: SegmentEncryption, keyStore: KeyStore, label: String
    ) async throws {
        let key = try await keyStore.key(for: encryption.key)
        let ciphertext = try Data(contentsOf: url)
        do {
            let plaintext = try AES128CBC.decrypt(ciphertext, key: key, iv: encryption.iv)
            try plaintext.write(to: url, options: .atomic)
        } catch let error as ProcessingError where error.code == 4022 {
            throw ProcessingError.decryptionFailed("\(label): \(error.message)")
        }
    }

    private static func slice(_ data: Data, range: MediaByteRange, label: String) throws -> Data {
        let offset = range.offset ?? 0
        let end = offset + range.length
        guard offset >= 0, end <= data.count else {
            throw ProcessingError.corruptedSource("\(label) is shorter than BYTERANGE \(offset)+\(range.length)")
        }
        return data.subdata(in: offset..<end)
    }

    /// Downloads a separate audio rendition and muxes it with the combined video.
    private func downloadAndMuxSeparateAudio(
        audioPlaylistURL: URL, videoOutput: URL, taskInfo: inout TaskInfo, workDir: URL
    ) async throws {
        let audioContent: String
        if audioPlaylistURL.isFileURL {
            audioContent = try fileSystem.content(at: audioPlaylistURL)
        } else {
            audioContent = try await downloader.downloadContent(from: audioPlaylistURL)
        }
        guard !audioContent.isEmpty else { throw ProcessingError.emptyContent() }
        guard case .media(let audioPlaylist) = try parser.parseContent(
            audioContent, baseURL: audioPlaylistURL.deletingLastPathComponent(), type: .media) else {
            throw ProcessingError.noValidSegments()
        }

        let audioDir = workDir.appendingPathComponent("audio", isDirectory: true)
        try fileSystem.createDirectory(at: audioDir, withIntermediateDirectories: true)
        var segments = try Self.resolveSegments(of: audioPlaylist, content: audioContent, mode: taskInfo.mode)
        if taskInfo.mode.download == .original {
            let uniqueNames = Set(segments.map(\.localName))
            if uniqueNames.count < segments.count {
                throw ProcessingError.pipelineModeMismatch(
                    "Separate audio playlist contains \(segments.count) segments that collide into \(uniqueNames.count) local filename(s) under download strategy 1; use download strategy 2 or 3 (e.g. --mode 2\(taskInfo.mode.combine.rawValue) or --mode 3\(taskInfo.mode.combine.rawValue))."
                )
            }
        }
        let plan = try EncryptionPlan.make(
            content: audioContent, baseURL: audioPlaylist.baseUrl, strategy: taskInfo.decryptionStrategy)
        guard plan.segments.count == segments.count else { throw ProcessingError.noValidSegments() }
        try audioContent.write(
            to: audioDir.appendingPathComponent(Constants.FileNames.localM3U8), atomically: true, encoding: .utf8)
        try writeReformattedLocalPlaylist(
            audioContent, segments: segments, baseURL: audioPlaylist.baseUrl, in: audioDir)
        try processUpdateCustomKeyAndIV(audioPlaylist, taskInfo: taskInfo, in: audioDir)
        if !plan.requiresFFmpegDecryption {
            for index in segments.indices {
                segments[index].encryption = plan.segments[index]
                segments[index].initializationEncryption = plan.initializations[index]
            }
        }
        let audioOutputName = "audio_combined.mp4"
        try await processMediaPlaylistOptimized(
            audioPlaylist, segments: segments, taskInfo: &taskInfo, in: audioDir,
            ffmpegDecrypts: plan.requiresFFmpegDecryption, ffmpegKeys: plan.ffmpegKeys,
            outputFileName: audioOutputName)
        try await processor.mux(
            videoURL: videoOutput,
            audioURL: audioDir.appendingPathComponent(audioOutputName),
            outputFile: videoOutput
        )
    }
}

/// Caches full remote resources so BYTERANGE segments that share a URI are fetched once.
actor ResourceCache {
    private var tasks: [URL: Task<Data, Error>] = [:]

    func data(for url: URL, fetch: @escaping @Sendable () async throws -> Data) async throws -> Data {
        if let existing = tasks[url] {
            return try await existing.value
        }
        let task = Task { try await fetch() }
        tasks[url] = task
        do {
            return try await task.value
        } catch {
            tasks[url] = nil
            throw error
        }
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

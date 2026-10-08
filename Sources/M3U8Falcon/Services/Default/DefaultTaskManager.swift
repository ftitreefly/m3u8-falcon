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
    
    /// Active tasks indexed by task ID
    private var tasks: [String: TaskInfo] = [:]
    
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
    
    /// Creates and executes a new download task
    /// 
    /// This method creates a new task for downloading and processing an M3U8 video file.
    /// The task will download the playlist, parse it, download all segments, and combine
    /// them into a single video file.
    /// 
    /// - Parameter request: The task request containing all necessary parameters
    /// 
    /// - Throws: 
    ///   - `ProcessingError.operationCancelled` if maximum concurrent tasks reached
    ///   - `ProcessingError` with various codes for different failure scenarios
    ///   - `NetworkError` if network requests fail
    ///   - `FileSystemError` if file operations fail
    public func createTask(_ request: TaskRequest) async throws {
        guard activeTasksCount < maxConcurrentTasks else {
            throw ProcessingError.operationCancelled("Maximum concurrent tasks reached")
        }
        
        let taskId = generateTaskId(for: request.url)
        activeTasksCount += 1
        
        logger.debug(
            "Current active tasks: \(activeTasksCount)/\(maxConcurrentTasks)",
            category: .taskManager)
        defer {
            activeTasksCount -= 1
            logger.debug(
                "Task completed, current active tasks: \(activeTasksCount)/\(maxConcurrentTasks)",
                category: .taskManager)
        }
        
        var taskInfo = TaskInfo(
            id: taskId,
            url: request.url,
            baseUrl: request.baseUrl,
            savedDirectory: request.savedDirectory,
            fileName: request.fileName,
            method: request.method,
            decryptionStrategy: request.decryptionStrategy,
            quality: request.quality,
            status: TaskStatus.pending,
            startTime: Date(),
            metrics: TaskMetrics()
        )
        
        tasks[taskId] = taskInfo
        
        do {
            try await executeTaskWithMetrics(taskInfo: &taskInfo, verbose: request.verbose)
            taskInfo.status = TaskStatus.completed
            tasks[taskId] = taskInfo
            
            completedTasks += 1
            totalDownloadTime += taskInfo.metrics.downloadDuration
            totalProcessingTime += taskInfo.metrics.processingDuration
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
    
    /// Gets the current status of a task
    /// 
    /// - Parameter taskId: The unique identifier of the task
    /// 
    /// - Returns: The current status of the task, or `nil` if the task doesn't exist
    public func getTaskStatus(for taskId: String) async -> TaskStatus? {
        return tasks[taskId]?.status
    }
    
    /// Cancels a running task
    /// 
    /// - Parameter taskId: The unique identifier of the task to cancel
    /// 
    /// - Throws: `ProcessingError` with code 4005 if the task is not found
    public func cancelTask(taskId: String) async throws {
        guard tasks[taskId] != nil else {
            throw ProcessingError.taskNotFound(taskId)
        }
        
        tasks[taskId]?.status = TaskStatus.cancelled
        activeTasksCount = max(0, activeTasksCount - 1)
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
    
    /// Helper to format download progress display
    private func displayProgress(completed: Int, total: Int, speed: Double, startTime: Date) {
        let percentage = Double(completed) / Double(total) * 100
        let speedFormatted = formatBytes(Int64(speed))
        print(
            "\r⬇  \(completed)/\(total) segments (\(String(format: "%.1f", percentage))%) | Speed: \(speedFormatted)/s",
            terminator: "")
        fflush(nil)
        if completed == total { print("") }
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
    private func executeTaskWithMetrics(taskInfo: inout TaskInfo, verbose: Bool = false)
        async throws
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
                content, baseURL: effectiveBaseUrl, quality: taskInfo.quality, verbose: verbose)
        }
        
        // Step 2: Parse playlist
        let parseResult = try parser.parseContent(content, baseURL: effectiveBaseUrl, type: .media)
        
        taskInfo.metrics.downloadDuration = Date().timeIntervalSince(downloadStartTime)
        
        // Step 3: Process segments
        let processingStartTime = Date()
        
        switch parseResult {
        case .media(let mediaPlaylist):
            let segments = try Self.resolveSegments(of: mediaPlaylist)
            try writeLocalPlaylist(
                content, segments: segments, baseURL: mediaPlaylist.baseUrl, in: workDir)
            try processUpdateCustomKeyAndIV(mediaPlaylist, taskInfo: taskInfo, in: workDir)
            try await processMediaPlaylistOptimized(
                mediaPlaylist, segments: segments, taskInfo: &taskInfo, in: workDir, verbose: verbose)
        case .master:
            throw ProcessingError.masterPlaylistsNotSupported()
        case .cancelled:
            throw ProcessingError.operationCancelled("parsing")
        }
        
        taskInfo.metrics.processingDuration = Date().timeIntervalSince(processingStartTime)
        
        // Step 4: Copy file to destination
        try processCopyFile(taskInfo, from: workDir)
        logger.debug(
            "File saved to \(taskInfo.savedDirectory) | Size: \(formatBytes(taskInfo.metrics.totalBytes)) data",
            category: .fileSystem)
        
        // Step 5: Print timing summary
        printTimingSummary(taskInfo.metrics)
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
    ///   - verbose: Whether to print the selected variant
    /// - Returns: The variant's media playlist text and the base URL for its segments
    /// - Throws: `ProcessingError.noUsableVariant` if no variant can be resolved,
    ///   `ProcessingError.masterPlaylistsNotSupported` if the variant is itself a master playlist
    private func resolveMasterPlaylist(
        _ content: String, baseURL: URL, quality: DownloadQuality, verbose: Bool
    ) async throws -> (String, URL) {
        guard case .master(let master) = try parser.parseContent(content, baseURL: baseURL, type: .master),
              let variant = master.preferredVariant(for: quality),
              let variantURL = master.url(for: variant) else {
            throw ProcessingError.noUsableVariant()
        }
        
        logger.info(
            "Master playlist with \(master.tags.streamTags.count) variant(s); selected \(variant.summary)",
            category: .parsing)
        if verbose {
            print("▸ Selected variant \(variant.summary) (\(quality.rawValue) of \(master.tags.streamTags.count))")
        }
        if !master.separateAudioRenditions(for: variant).isEmpty {
            print("⚠  The selected variant uses a separate audio rendition (AUDIO=\"\(variant.audio ?? "")\"); "
                + "separate audio tracks are not downloaded yet, so the output may have no sound.")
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
        verbose: Bool = false
    ) async throws {
        taskInfo.metrics.segmentCount = segments.count
        
        // Download segments with progress tracking
        taskInfo.metrics.totalBytes = try await downloadSegmentsWithProgress(
            segments, to: workDir, verbose: verbose)
        logger.debug(
            "Total processed: \(formatBytes(taskInfo.metrics.totalBytes)) data", category: .download
        )
        
        // Combine segments
        let outputPath = workDir.appendingPathComponent(
            getOutputFileName(from: taskInfo.url, customName: nil))
        let combineStartTime = Date()
        // check if m3u8 file is encrypted
        if !playlist.tags.keySegments.isEmpty {
            logger.debug("Decrypting video segments, and combining...", category: .processing)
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
    private func processCopyFile(_ taskInfo: TaskInfo, from workDir: URL) throws {
        let outputFileName = getOutputFileName(from: taskInfo.url, customName: taskInfo.fileName)
        let sizeInfo = formatBytes(taskInfo.metrics.totalBytes)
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
        if suffix > 0 {
            print("✓ File already exists, saved as \(outputPath.path) | Size: \(sizeInfo) data")
        } else {
            print("✓ File saved as \(outputPath.path) | Size: \(sizeInfo) data")
        }
    }
    
    private func generateTaskId(for url: URL) -> String {
        String(url.absoluteString.hash, radix: 16)
    }
    
    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }
    
    private func formatDuration(_ seconds: TimeInterval) -> String {
        String(format: "%.2fs", seconds)
    }
    
    private func printTimingSummary(_ metrics: TaskMetrics) {
        let segmentDownload = metrics.processingDuration - metrics.combineDuration
        let total = metrics.downloadDuration + metrics.processingDuration
        guard total > 0 else { return }

        let downloadTotal = metrics.downloadDuration + segmentDownload
        let downloadPct  = Int((downloadTotal / total * 100).rounded())
        let combinePct   = Int((metrics.combineDuration / total * 100).rounded())

        print(
            "⏱  Download: \(formatDuration(downloadTotal)) (\(downloadPct)%)" +
            "  |  Combine: \(formatDuration(metrics.combineDuration)) (\(combinePct)%)" +
            "  |  Total: \(formatDuration(total))"
        )
    }
    
    /// Download segments with progress tracking and live throughput metrics.
    /// 
    /// Downloads with bounded concurrency and saves each segment under its
    /// index-based local name.
    /// 
    /// - Parameters:
    ///   - segments: Resolved segments, in playlist order
    ///   - directory: Destination directory
    ///   - verbose: Whether to print verbose progress lines
    /// - Returns: Total number of bytes downloaded
    private func downloadSegmentsWithProgress(
        _ segments: [ResolvedSegment], to directory: URL, verbose: Bool = false
    ) async throws -> Int64 {
        let (totalSegments, downloadStartTime) = (segments.count, Date())
        var (completedSegments, totalDownloadedBytes) = (0, Int64(0))
        
        let maxConcurrency = max(1, min(configuration.maxConcurrentDownloads, totalSegments))
        let configuration = self.configuration
        
        try await withThrowingTaskGroup(of: Int64.self) { group in
            var nextIndex = 0
            
            func addNext() {
                let segment = segments[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await self.downloadSingleSegmentWithProgress(
                        url: segment.url,
                        to: directory.appendingPathComponent(segment.localName),
                        config: configuration)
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
                
                displayProgress(
                    completed: completedSegments,
                    total: totalSegments,
                    speed: downloadSpeed,
                    startTime: downloadStartTime
                )
                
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
        url: URL, to destinationURL: URL, config: DIConfiguration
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

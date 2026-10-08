//
//  DefaultVideoProcessor.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation

// MARK: - Default Video Processor

/// High-performance video processor using Swift 6 features for M3U8 segment processing
/// 
/// This processor provides optimized video processing capabilities for M3U8 video segments,
/// including segment combination, decryption, and format conversion. It uses Swift 6
/// concurrency features and hardware acceleration when available.
/// 
/// Notes:
/// - Requires `DIConfiguration.ffmpegPath` to be set to a valid ffmpeg binary.
/// - The type is a lightweight, thread-safe value type and can be freely passed across tasks.
/// 
/// ## Features
/// - Concurrent segment processing
/// - Hardware acceleration support
/// - Optimized FFmpeg integration
/// - Memory-efficient file operations
/// - Automatic format detection and conversion
/// 
/// ## Usage Example
/// ```swift
/// let processor = DefaultVideoProcessor(
///     commandExecutor: commandExecutor,
///     configuration: configuration,
///     fileSystem: fileSystem
/// )
/// 
/// // Combine segments into a single video file
/// try await processor.combineSegments(
///     in: segmentsDirectory,
///     outputFile: outputVideoURL
/// )
/// 
/// // Decrypt a single segment
/// try await processor.decryptSegment(
///     at: encryptedSegmentURL,
///     to: decryptedSegmentURL,
///     keyURL: decryptionKeyURL
/// )
/// ```
public struct DefaultVideoProcessor: VideoProcessorProtocol {
    /// The command executor for running FFmpeg operations
    private let commandExecutor: CommandExecutorProtocol
    
    /// Configuration settings for video processing
    private let configuration: DIConfiguration
    
    /// File system service for file operations
    private let fileSystem: FileSystemServiceProtocol
    
    /// Initializes a new default video processor
    /// 
    /// - Parameters:
    ///   - commandExecutor: The command executor for running external commands
    ///   - configuration: Configuration settings for video processing
    ///   - fileSystem: File system service for file operations
    public init(commandExecutor: CommandExecutorProtocol, configuration: DIConfiguration, fileSystem: FileSystemServiceProtocol) {
        self.commandExecutor = commandExecutor
        self.configuration = configuration
        self.fileSystem = fileSystem
    }
    
    /// Combines multiple video segments into a single output file
    /// 
    /// This method finds all `.ts` segment files in the specified directory,
    /// creates a concat file for FFmpeg, and combines them into a single video file.
    /// The process is optimized for performance and memory efficiency.
    /// 
    /// Preconditions:
    /// - FFmpeg is available at `configuration.ffmpegPath`
    /// - `directory` contains `.ts` segments in concatenation order (natural sort)
    /// 
    /// - Parameters:
    ///   - directory: The directory containing the video segments
    ///   - outputFile: The URL where the combined video file will be saved
    ///   - segmentOrder: Optional segment basenames in playlist order
    /// 
    /// - Throws: 
    ///   - `ProcessingError.ffmpegNotFound` if FFmpeg is not available
    ///   - `ProcessingError.noValidSegments` if no segment files are found
    ///   - `FileSystemError` if file operations fail
    ///   - `ProcessingError` if FFmpeg execution fails
    public func combineSegments(
        in directory: URL,
        outputFile: URL,
        segmentOrder: [String]? = nil
    ) async throws {
        guard let ffmpegCommand = configuration.ffmpegPath else {
            throw ProcessingError.ffmpegNotFound()
        }
        
        let segmentFiles: [URL]
        if let segmentOrder, !segmentOrder.isEmpty {
            segmentFiles = try segmentOrder.map { name in
                let file = directory.appendingPathComponent(name)
                guard fileSystem.fileExists(at: file) else {
                    throw ProcessingError.noValidSegments()
                }
                return file
            }
        } else {
            segmentFiles = try await findSegmentFiles(in: directory)
        }
        
        guard !segmentFiles.isEmpty else {
            throw ProcessingError.noValidSegments()
        }
        
        // Create concat file with optimized I/O
        let concatFile = try await createConcatFile(segments: segmentFiles, in: directory)
        
        // Use FFmpeg with optimized parameters
        let arguments = buildConcatSegmentsFFmpegArguments(concatFile: concatFile, outputFile: outputFile)

        try await executeFFmpeg(
            command: ffmpegCommand,
            arguments: arguments,
            workingDirectory: directory.path,
            retryTransientFailures: false
        )
    }
    
    /// Decrypts a single video segment using the provided key
    /// 
    /// This method decrypts an encrypted video segment and saves it to the specified
    /// output location. It supports various encryption methods and automatically
    /// detects hardware acceleration capabilities.
    /// 
    /// - Parameters:
    ///   - url: The URL of the encrypted segment file
    ///   - outputURL: The URL where the decrypted segment will be saved
    ///   - keyURL: Optional URL to the decryption key file
    /// 
    /// - Throws: 
    ///   - `ProcessingError.ffmpegNotFound` if FFmpeg is not available
    ///   - `ProcessingError` if FFmpeg execution fails or decryption fails
    public func decryptSegment(at url: URL, to outputURL: URL, keyURL: URL?) async throws {
        guard let ffmpegCommand = configuration.ffmpegPath else {
            throw ProcessingError.ffmpegNotFound()
        }
        
        // Global options must precede the first input; `-c copy` does no decoding,
        // so hardware acceleration has no effect and is not requested.
        let arguments = globalFFmpegArguments() + [
            "-y", // Overwrite output file
            "-protocol_whitelist", "file,http,https,tcp,tls,crypto",
            "-allowed_extensions", "ALL",
            "-i", url.path,
            "-c", "copy",
            outputURL.path
        ]
        
        try await executeFFmpeg(
            command: ffmpegCommand,
            arguments: arguments,
            workingDirectory: outputURL.deletingLastPathComponent().path,
            retryTransientFailures: false
        )
    }
    
    /// Decrypts and combines video segments into a single output file
    /// 
    /// This method uses FFmpeg to decrypt encrypted video segments referenced in an M3U8
    /// playlist file and combines them into a single output video file. It automatically
    /// detects hardware acceleration capabilities and uses them when available.
    /// 
    /// - Parameters:
    ///   - directory: The directory containing the video segments and M3U8 file
    ///   - localM3U8FileName: The name of the local M3U8 file that references the segments
    ///   - outputFile: The URL where the combined video file will be saved
    /// 
    /// - Throws: 
    ///   - `ProcessingError.ffmpegNotFound` if FFmpeg is not available
    ///   - `ProcessingError` if FFmpeg execution fails
    public func decryptAndCombineSegments(in directory: URL, with localM3U8FileName: String, outputFile: URL) async throws {
        guard let ffmpegCommand = configuration.ffmpegPath else {
            throw ProcessingError.ffmpegNotFound()
        }
        
        let m3u8File = directory.appendingPathComponent(localM3U8FileName)
        let formatM3U8File = try formatDecryptLocalM3U8File(url: m3u8File)

        do {
            // Method 1 - playlist rewritten to reference the local segment files
            let arguments = buildDecryptAndCombineSegmentsFFmpegArguments(m3u8File: formatM3U8File, outputFile: outputFile)
            try await executeFFmpeg(
                command: ffmpegCommand,
                arguments: arguments,
                workingDirectory: directory.path,
                retryTransientFailures: true // key URIs may be fetched over the network
            )
        } catch let primaryError {
            // Method 2 - let FFmpeg resolve the original playlist itself
            Logger.debug(
                "Decrypt with local playlist failed, retrying with original playlist: \(primaryError.localizedDescription)",
                category: .processing
            )
            let arguments = buildDecryptAndCombineSegmentsFFmpegArguments(m3u8File: m3u8File, outputFile: outputFile)
            do {
                try await executeFFmpeg(
                    command: ffmpegCommand,
                    arguments: arguments,
                    workingDirectory: directory.path,
                    retryTransientFailures: true
                )
            } catch {
                Logger.debug("Fallback decrypt also failed: \(error.localizedDescription)", category: .processing)
                // The local-playlist attempt is the authoritative one; report its error.
                throw primaryError
            }
        }
    }

    /// Rewrites segment URIs in a local decrypted M3U8 playlist.
    ///
    /// This method scans media playlist entries and converts each segment URI line
    /// (typically the line after `#EXTINF`) into a local file basename so FFmpeg can
    /// resolve sibling segment files from disk.
    ///
    /// - Parameter url: The source decrypted M3U8 file URL.
    /// - Returns: The URL of the rewritten local M3U8 file.
    ///
    /// - Throws:
    ///   - Any file read/write error when loading or saving playlist content.
    private func formatDecryptLocalM3U8File(url: URL) throws -> URL {
        let m3u8Content = try String(contentsOf: url, encoding: .utf8)
        var lines = m3u8Content.components(separatedBy: .newlines)
        var expectSegmentURI = false

        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.hasPrefix("#EXTINF:") {
                expectSegmentURI = true
                continue
            }

            if expectSegmentURI {
                if trimmed.isEmpty {
                    continue
                }
                if trimmed.hasPrefix("#") {
                    expectSegmentURI = false
                    continue
                }

                lines[index] = URL(string: trimmed)?.lastPathComponent ?? URL(fileURLWithPath: trimmed).lastPathComponent
                expectSegmentURI = false
            }
        }

        let updatedContent = lines.joined(separator: "\n")
        let reformattedM3U8Path = url.deletingLastPathComponent().appendingPathComponent(Constants.FileNames.localM3U8Reformatted)
        try updatedContent.write(to: reformattedM3U8Path, atomically: true, encoding: .utf8)
        return reformattedM3U8Path
    }
    
    // MARK: - Private Optimized Methods
    
    /// Executes an FFmpeg command, optionally retrying transient (network) failures.
    /// 
    /// Deterministic failures (bad arguments, corrupt input, missing files) are not
    /// retried. When the command ultimately fails, the thrown error carries FFmpeg's
    /// real exit code and stderr instead of a generic message.
    /// 
    /// - Parameters:
    ///   - command: The FFmpeg command path
    ///   - arguments: Command arguments
    ///   - workingDirectory: Working directory for the command
    ///   - retryTransientFailures: Whether to retry failures that look network-related
    ///   - maxRetries: Maximum number of retry attempts for transient failures (default: 2)
    /// 
    /// - Throws: `ProcessingError.commandFailed` with FFmpeg's stderr, or the executor's
    ///   own error if the process could not be launched
    private func executeFFmpeg(
        command: String,
        arguments: [String],
        workingDirectory: String?,
        retryTransientFailures: Bool,
        maxRetries: Int = 2
    ) async throws {
        let useVerboseLogging = configuration.logLevel >= .verbose
        var attempt = 0
        
        while true {
            let result = try await commandExecutor.executeWithResult(
                command: command,
                arguments: arguments,
                workingDirectory: workingDirectory
            )
            
            if result.isSuccess {
                if !result.stderr.isEmpty && useVerboseLogging {
                    Logger.verbose("FFmpeg output:\n\(result.stderr)", category: .processing)
                }
                if attempt > 0 {
                    Logger.info(
                        "FFmpeg command succeeded after \(attempt) retry attempt(s)",
                        category: .processing
                    )
                }
                return
            }
            
            if !result.stderr.isEmpty && useVerboseLogging {
                Logger.verbose("FFmpeg error:\n\(result.stderr)", category: .processing)
            }
            let failure = ProcessingError.commandFailed(
                command: command,
                exitCode: result.exitCode,
                output: result.stdout,
                error: result.stderr
            )
            
            guard retryTransientFailures,
                  attempt < maxRetries,
                  Self.isTransientFFmpegFailure(stderr: result.stderr) else {
                throw failure
            }
            
            let delay = min(0.5 * pow(2.0, Double(attempt)), 5.0)
            attempt += 1
            Logger.debug(
                "FFmpeg transient failure (attempt \(attempt)/\(maxRetries + 1)), retrying in \(String(format: "%.1f", delay))s",
                category: .processing
            )
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }
    
    /// Heuristically decides whether an FFmpeg failure is caused by a transient network problem.
    static func isTransientFFmpegFailure(stderr: String) -> Bool {
        let text = stderr.lowercased()
        let markers = [
            "connection timed out",
            "operation timed out",
            "connection reset",
            "connection refused",
            "network is unreachable",
            "temporarily unavailable",
            "temporary failure in name resolution",
            "server returned 5",
            "server returned 429",
            "i/o timeout",
        ]
        return markers.contains { text.contains($0) }
    }
    
    /// Finds all video segment files in the specified directory
    /// 
    /// This method efficiently scans a directory for `.ts` segment files and returns
    /// them sorted in the correct order for concatenation.
    /// 
    /// - Parameter directory: The directory to search for segment files
    /// 
    /// - Returns: An array of URLs to segment files, sorted by filename
    /// 
    /// - Throws: `FileSystemError` if directory access fails
    private func findSegmentFiles(in directory: URL) async throws -> [URL] {
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let contents = try self.fileSystem.contentsOfDirectory(at: directory)
                    
                    // Filter and sort segments efficiently
                    let segmentFiles = contents
                        .filter { $0.pathExtension.lowercased() == "ts" }
                        .sorted { url1, url2 in
                            // Natural sort by filename
                            url1.lastPathComponent.localizedStandardCompare(url2.lastPathComponent) == .orderedAscending
                        }
                    
                    continuation.resume(returning: segmentFiles)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    /// Creates a concat file for FFmpeg segment combination
    /// 
    /// This method creates a text file that FFmpeg can use to concatenate multiple
    /// video segments. The file is optimized for efficient I/O operations.
    /// 
    /// - Parameters:
    ///   - segments: Array of segment file URLs
    ///   - directory: The directory where the concat file will be created
    /// 
    /// - Returns: The URL of the created concat file
    /// 
    /// - Throws: `FileSystemError` if file creation fails
    private func createConcatFile(segments: [URL], in directory: URL) async throws -> URL {
        let concatURL = directory.appendingPathComponent(Constants.FileNames.fileList)
        
        // Use efficient string building
        let capacity = segments.count * 50 // Estimate capacity
        var fileListContent = String()
        fileListContent.reserveCapacity(capacity)
        
        for segment in segments {
            fileListContent += "file '\(Self.escapeConcatPath(segment.lastPathComponent))'\n"
        }
        
        try fileListContent.write(to: concatURL, atomically: true, encoding: .utf8)
        return concatURL
    }
    
    /// Escapes a path for FFmpeg's concat demuxer (`file '...'` lines).
    /// 
    /// Inside single quotes nothing can be escaped, so a literal `'` is written as `'\''`
    /// (close quote, escaped quote, reopen quote).
    static func escapeConcatPath(_ path: String) -> String {
        path.replacingOccurrences(of: "'", with: "'\\''")
    }
    
    /// Global FFmpeg options; they must appear before the first `-i`.
    /// 
    /// `-nostdin` prevents FFmpeg from consuming the parent's stdin (e.g. when the
    /// CLI itself was fed a URL through a pipe).
    func globalFFmpegArguments() -> [String] {
        let level = configuration.logLevel >= .verbose ? "verbose" : "error"
        return ["-hide_banner", "-nostdin", "-loglevel", level]
    }
    
    /// Builds optimized FFmpeg arguments for segment combination
    /// 
    /// This method creates an array of FFmpeg command-line arguments optimized
    /// for fast and efficient video segment combination.
    /// 
    /// - Parameters:
    ///   - concatFile: The URL of the concat file
    ///   - outputFile: The URL of the output video file
    /// 
    /// - Returns: An array of FFmpeg command-line arguments
    private func buildConcatSegmentsFFmpegArguments(concatFile: URL, outputFile: URL) -> [String] {
        globalFFmpegArguments() + [
            "-y", // Overwrite output file
            "-fflags", "+genpts", // input option: must precede -i
            "-f", "concat",
            "-safe", "0",
            "-i", concatFile.path,
            "-c", "copy",
            "-avoid_negative_ts", "make_zero",
            "-movflags", "+faststart",
            outputFile.path
        ]
    }

    /// Builds optimized FFmpeg arguments for decrypting and combining video segments
    /// 
    /// This method creates an array of FFmpeg command-line arguments optimized
    /// for fast and efficient video segment decryption and combination.
    /// 
    /// - Parameters:
    ///   - m3u8File: The URL of the M3U8 file
    ///   - outputFile: The URL of the output video file
    /// 
    /// - Returns: An array of FFmpeg command-line arguments
    func buildDecryptAndCombineSegmentsFFmpegArguments(m3u8File: URL, outputFile: URL) -> [String] {
        globalFFmpegArguments() + [
            "-y", // Overwrite output file
            "-protocol_whitelist", "file,http,https,tcp,tls,crypto",
            "-allowed_extensions", "ALL",
            "-i", m3u8File.path,
            "-c", "copy",
            outputFile.path
        ]
    }
}

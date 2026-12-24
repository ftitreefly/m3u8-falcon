//
//  DownloadCommand.swift
//  M3U8FalconCLI
//
//  Created by tree_fly on 2025/7/13.
//

import ArgumentParser
import Foundation
import M3U8Falcon

/// Command for downloading M3U8 video files from URLs
/// 
/// This command downloads M3U8 playlist files and all their associated video segments
/// to the user's Downloads directory. It supports both HTTP and HTTPS URLs.
/// 
/// ## Usage Examples
/// `download` is the default subcommand; the examples below omit it.
/// ```bash
/// # Download with default settings
/// m3u8-falcon https://example.com/video.m3u8
///
/// # Download from stdin (pipeline)
/// echo 'https://example.com/video.m3u8' | m3u8-falcon
/// 
/// # Download with custom filename
/// m3u8-falcon https://example.com/video.m3u8 --name my-video
/// 
/// # Download to custom directory
/// m3u8-falcon https://example.com/video.m3u8 --output /path/to/videos
/// 
/// # Download with verbose output
/// m3u8-falcon https://example.com/video.m3u8 -v
/// 
/// # Download encrypted content with custom decryption key
/// m3u8-falcon https://example.com/video.m3u8 --key 0123456789abcdef0123456789abcdef
/// 
/// # Presets (1 = 1a, 2 = 2b, 3 = 3c) or free combinations ([1|2|3][a|b|c|d], e.g. 1b, 2c, 3b, 3d)
/// m3u8-falcon https://example.com/video.m3u8 --mode 2
/// m3u8-falcon https://example.com/video.m3u8 --mode 3
/// m3u8-falcon https://example.com/video.m3u8 -m 3d --keep-temp
///
/// # Download encrypted content with both key and IV
/// m3u8-falcon https://example.com/video.m3u8 --key 0123456789abcdef0123456789abcdef --iv 0123456789abcdef0123456789abcdef
/// ```
/// 
/// ## Output
/// Downloaded files will be saved to the user's Downloads directory by default,
/// or to a custom directory if specified with the `--output` option.
struct DownloadCommand: AsyncParsableCommand {
    /// Command configuration including name and description
    static let configuration = CommandConfiguration(
        commandName: "download",
        abstract: "Download M3U8 Video Files",
        discussion: """
        Download M3U8 playlist files and all their associated video segments.
        
        Supported features:
        - Automatically download all video segments in the playlist
        - Support for HTTP and HTTPS URLs
        - Customizable output filename and directory
        - Detailed download progress information
        - Error handling and retry mechanisms
        - Support for encrypted M3U8 files with custom AES-128 decryption (key and IV)
        - Master playlists: the highest (or --quality lowest) variant is downloaded
        
        Downloaded files will be saved to the user's Downloads directory by default,
        or to a custom directory if specified with the --output option.
        """,
        version: CLI.version
    )
    
    /// The URL of the M3U8 file to download
    ///
    /// When omitted, reads a single URL from stdin (for pipeline usage).
    /// This must be a valid HTTP or HTTPS URL pointing to an M3U8 playlist file.
    @Argument(help: "URL of the M3U8 file (or pipe URL via stdin)")
    var url: String?

    /// Optional custom name for the output file
    /// 
    /// If provided, this name will be used for the downloaded M3U8 file.
    /// If not provided, the original filename from the URL will be used.
    /// 
    /// Example: `--name my-video` will save the file as `my-video.mp4`
    @Option(name: [.short, .long], help: "Output filename (saved as .mp4)")
    var name: String?
    
    /// Optional custom directory to save downloaded files
    /// 
    /// If provided, files will be saved to this directory instead of the default Downloads folder.
    /// The directory will be created if it doesn't exist.
    /// 
    /// Example: `--output /path/to/videos` will save files to `/path/to/videos`
    @Option(name: [.short, .long], help: "Output directory for downloaded files (defaults to Downloads folder)")
    var output: String?

    /// Enable verbose output for detailed download information
    /// 
    /// When enabled, provides detailed information about the download process,
    /// including progress updates, file sizes, and timing information.
    @Flag(name: [.short, .long], help: "Show verbose output")
    var verbose: Bool = false
    
    /// Variant to download when the URL is a master playlist
    /// 
    /// Example: `--quality lowest`
    @Option(name: [.short, .long], help: "Variant to pick from a master playlist: highest or lowest")
    var quality: DownloadQuality = .highest
    
    /// Download (`1|2|3`) and combine (`a|b|c|d`) pipeline mode
    ///
    /// Supports shorthand presets (`1`/`default` = `1a`, `2`/`sequential` = `2b`, `3`/`smart` = `3c`, `transcode` = `3d`)
    /// or any explicit combination `[1-3][a-d]` (e.g. `1b`, `2c`, `3b`, `3d`).
    @Option(name: [.short, .long], help: "Pipeline mode: presets 1 (1a), 2 (2b), 3 (3c), or any [1-3][a-d] combo (download: 1=original, 2=sequential, 3=sanitized; combine: a=natural, b=playlist, c=smart, d=transcode)")
    var mode: DownloadMode = .default
    
    /// Keep the temporary working directory containing downloaded segment files
    @Flag(name: .long, help: "Keep temporary segment directory after completion or failure")
    var keepTemp: Bool = false
    
    /// Extra HTTP headers (repeatable), e.g. a Referer or Cookie required by the site
    /// 
    /// Applied to playlist, segment and decryption-key requests.
    /// Example: `-H "Referer: https://example.com/" -H "Cookie: session=abc"`
    @Option(name: [.customShort("H"), .long], help: "Extra HTTP header 'Name: value' for all requests, incl. keys (repeatable)")
    var header: [String] = []
    
    /// Custom AES-128 decryption key (hex string)
    /// 
    /// When provided, this key will be used to decrypt encrypted video segments,
    /// overriding any KEY URL specified in the M3U8 playlist.
    /// 
    /// Example: `--key 0123456789abcdef0123456789abcdef`
    @Option(name: [.customLong("key")], help: "Custom AES-128 decryption key (16-byte KEY, in hex string)")
    var key: String?
    
    /// Custom AES-128 initialization vector (hex string)
    /// 
    /// When provided, this IV will be used along with the decryption KEY,
    /// overriding any IV specified in the M3U8 playlist.
    /// 
    /// Example: `--iv 0123456789abcdef0123456789abcdef`
    @Option(name: [.customLong("iv")], help: "Custom AES-128 initialization vector (16-byte IV, in hex string)")
    var iv: String?
    
    /// Executes the download command
    /// 
    /// This method performs the following steps:
    /// 1. Initializes the dependency injection container
    /// 2. Validates the provided URL
    /// 3. Downloads the M3U8 file and all associated segments
    /// 4. Saves files to the specified output directory (or Downloads directory by default)
    /// 5. Provides status updates and error handling
    /// 
    /// - Throws: 
    ///   - `ExitCode.failure` if URL is invalid or download fails
    ///   - Various network and file system errors during download
    mutating func run() async throws {
        let extraHeaders = try Self.parseHeaders(header)
        await M3U8Falcon.initialize(
            with: DIConfiguration.performanceOptimized().addingHeaders(extraHeaders),
            verbose: verbose)
        
        try await validateFFmpegAvailability()

        // Validate Key/IV if provided
        if let key = key {
            try validateHexString(key, name: "Decryption key")
        }
        if let iv = iv {
            try validateHexString(iv, name: "Initialization vector")
        }

        let urlString = try resolveURLString()
        let downloadURL: URL
        let isWeb = urlString.lowercased().hasPrefix("http://") || urlString.lowercased().hasPrefix("https://")
        
        if isWeb {
            guard let url = URL(string: urlString) else {
                OutputFormatter.printError("Invalid URL format")
                throw ExitCode.failure
            }
            downloadURL = url
        } else {
            // Treat as local file path or file URL
            let cleanedString = urlString.hasPrefix("file://") ? String(urlString.dropFirst(7)) : urlString
            let expandedPath = NSString(string: cleanedString).expandingTildeInPath
            downloadURL = URL(fileURLWithPath: expandedPath)
        }
     
        do {
            if verbose { 
                OutputFormatter.printInfo("Starting m3u8 file download (mode: \(mode.rawValue))...")
                if keepTemp {
                    OutputFormatter.printInfo("Temporary segment directory will be retained (--keep-temp)")
                }
                if key != nil {
                    OutputFormatter.printInfo("Using custom decryption key")
                }
                if iv != nil {
                    OutputFormatter.printInfo("Using custom initialization vector")
                }
            }
            
            // Build decryption strategy if key is provided
            let strategy: DecryptionStrategy?
            if let key = key {
                strategy = .customAES128(key: key, iv: iv)
            } else {
                strategy = nil
            }
            
            // Resolve output directory
            let outputDirectory: URL?
            if let outputPath = output {
                outputDirectory = URL(fileURLWithPath: outputPath, isDirectory: true)
            } else {
                outputDirectory = nil // Uses default Downloads directory
            }
            
            try await M3U8Falcon.download(
                isWeb ? .web : .local,
                url: downloadURL,
                savedDirectory: outputDirectory,
                name: name,
                strategy: strategy,
                verbose: verbose,
                quality: quality,
                mode: mode,
                keepTempFiles: keepTemp,
                onEvent: ConsoleEventPrinter(verbose: verbose).handler
            )
            if verbose { 
                OutputFormatter.printSuccess("Download completed!")
                await printPerformanceMetrics()
            }
        } catch {
            if let tfErr = error as? (any M3U8FalconError) {
                let suggestion = tfErr.recoverySuggestion ?? ""
                var errorMessage = "Download failed [\(tfErr.code)]: \(tfErr.localizedDescription)"
                
                // Include underlying error details if available
                if let underlying = tfErr.underlyingError {
                    errorMessage += " | Cause: \(underlying.localizedDescription)"
                }
                
                if !suggestion.isEmpty {
                    errorMessage += " | Suggestion: \(suggestion)"
                }
                
                OutputFormatter.printError(errorMessage)
            } else {
                OutputFormatter.printError("Download failed: \(error.localizedDescription)")
            }
            throw ExitCode.failure
        }
    }
}

// MARK: - Argument Parsing

extension DownloadQuality: ExpressibleByArgument {
    public init?(argument: String) {
        switch argument.lowercased() {
        case "highest", "best", "high":
            self = .highest
        case "lowest", "worst", "low":
            self = .lowest
        default:
            return nil
        }
    }

    public static var allValueStrings: [String] { ["highest", "lowest"] }
}

extension DownloadMode: ExpressibleByArgument {
    public init?(argument: String) {
        self.init(code: argument)
    }

    public static var allValueStrings: [String] {
        ["1", "2", "3", "default", "sequential", "smart", "transcode"]
            + allCombinations.map(\.code)
    }
}

// MARK: - Output Helpers

struct OutputFormatter {
    static func printSuccess(_ message: String) {
        Console.out("✅ \(message)\n")
    }
    
    /// Errors go to standard error so they are visible even when stdout is redirected
    static func printError(_ message: String) {
        Console.err("❌ \(message)\n")
    }
    
    static func printInfo(_ message: String) {
        Console.out("ℹ️  \(message)\n")
    }
    
    static func printWarning(_ message: String) {
        Console.err("⚠️  \(message)\n")
    }
    
    /// Prints formatted performance metrics
    static func printPerformanceMetrics(_ metrics: PerformanceMetrics) {
        Console.out("\n")
        Console.out("📊 Performance Metrics:\n")
        Console.out("  • Completed Tasks: \(metrics.completedTasks)\n")
        Console.out("  • Active Tasks: \(metrics.activeTasks)\n")
        
        if metrics.completedTasks > 0 {
            Console.out("  • Average Download Time: \(String(format: "%.2f", metrics.averageDownloadTime))s\n")
            Console.out("  • Average Processing Time: \(String(format: "%.2f", metrics.averageProcessingTime))s\n")
            Console.out("  • Cumulative Task Time: \(String(format: "%.2f", metrics.cumulativeTaskTime))s\n")
        } else {
            Console.out("  • No completed tasks yet\n")
        }
        Console.out("\n")
    }
}

// MARK: - Private Helpers

private extension DownloadCommand {
    /// Resolves the M3U8 URL from the positional argument or stdin.
    func resolveURLString() throws -> String {
        if let url,
           !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return url.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let pipedURL = Self.readURLFromStandardInputIfAvailable() {
            return pipedURL
        }
        OutputFormatter.printError(
            "Missing URL. use '--help' for more help information."
        )
        throw ExitCode.failure
    }

    /// Reads a URL from stdin when input is piped (non-TTY).
    static func readURLFromStandardInputIfAvailable() -> String? {
        guard isatty(STDIN_FILENO) == 0 else { return nil }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard !data.isEmpty,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let firstLine = trimmed.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).first
        return firstLine.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Ensures FFmpeg is available before starting downloads
    func validateFFmpegAvailability() async throws {
        let configuration = try await GlobalDependencies.shared.resolve(DIConfiguration.self)
        guard let ffmpegPath = configuration.ffmpegPath else {
            OutputFormatter.printError("FFmpeg executable not found. Please install FFmpeg (https://ffmpeg.org/download.html) or provide a DI configuration with a valid ffmpegPath.")
            throw ExitCode.failure
        }
        
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: ffmpegPath), fileManager.isExecutableFile(atPath: ffmpegPath) else {
            OutputFormatter.printError("FFmpeg executable is not accessible at \(ffmpegPath). Verify the path or install FFmpeg.")
            throw ExitCode.failure
        }
    }

    /// Prints performance metrics if available
    func printPerformanceMetrics() async {
        do {
            let taskManager = try await GlobalDependencies.shared.resolve(TaskManagerProtocol.self)
            
            // Check if it's DefaultTaskManager to access getPerformanceMetrics
            if let defaultTaskManager = taskManager as? DefaultTaskManager {
                let metrics = await defaultTaskManager.getPerformanceMetrics()
                OutputFormatter.printPerformanceMetrics(metrics)
            }
        } catch {
            // Silently fail if metrics are not available
        }
    }

    /// Parses `Name: value` header arguments
    static func parseHeaders(_ values: [String]) throws -> [String: String] {
        var headers: [String: String] = [:]
        for value in values {
            guard let colon = value.firstIndex(of: ":") else {
                OutputFormatter.printError("Invalid header '\(value)'. Use the form 'Name: value'.")
                throw ExitCode.failure
            }
            let name = value[..<colon].trimmingCharacters(in: .whitespaces)
            let content = value[value.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else {
                OutputFormatter.printError("Invalid header name in '\(value)'.")
                throw ExitCode.failure
            }
            headers[name] = content
        }
        return headers
    }

    /// Validates that a string is a valid hex string of exactly 32 characters (16 bytes)
    func validateHexString(_ hexString: String, name: String) throws {
        let trimmed = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 32 else {
            OutputFormatter.printError("\(name) must be exactly 32 hex characters (16 bytes).")
            throw ExitCode.failure
        }
        let hexSet = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        guard trimmed.unicodeScalars.allSatisfy({ hexSet.contains($0) }) else {
            OutputFormatter.printError("\(name) must contain only hexadecimal characters (0-9, a-f, A-F).")
            throw ExitCode.failure
        }
    }
}

//
//  ProcessingError.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation

// MARK: - Processing Error

/// Download and processing related errors
/// 
/// ## Error Codes
/// - 4001: Required external tool not found
/// - 4002: Conversion/processing failed
/// - 4003: Corrupted source file
/// - 4004: Operation cancelled
/// - 4005: Nested master playlists not supported
/// - 4007: Empty content
/// - 4008: No valid segments
/// - 4009: FFmpeg not found
/// - 4010: Task not found
/// - 4011: No M3U8 links found
/// - 4012: Invalid URL
/// - 4013: Maximum retry attempts exceeded
/// - 4014: Invalid hex string
/// - 4015: Process execution timeout
/// - 4016: Command execution failed
/// - 4017: Invalid command
/// - 4018: Platform-specific error
/// - 4019: Master playlist has no usable variant
/// - 4020: Unsupported encryption method
/// - 4021: Invalid decryption key
/// - 4022: Decryption failed
public struct ProcessingError: M3U8FalconError {
    public let domain = "M3U8Falcon.Processing"
    public let code: Int
    public let underlyingError: Error?
    public let message: String
    public let operation: String?
    
    public var recoverySuggestion: String? {
        switch code {
        case 4001: return "Check if required tools are installed and accessible in PATH."
        case 4002:
            if message.lowercased().contains("disguised header")
                || message.lowercased().contains("download strategy")
                || message.lowercased().contains("collide") {
                return message + " Retry with --mode 2 or --mode 3 so each segment is saved under a unique local name."
            }
            return "Verify FFmpeg is installed and supports the required codecs."
        case 4003: return "Ensure the source files are not corrupted."
        case 4004: return "Check if the process was interrupted and retry."
        case 4005: return "Pass the URL of a media playlist (one that lists segments) instead."
        case 4007: return "The downloaded content is empty."
        case 4008: return "No valid segments were found. If segment URLs lack a .ts extension or sequence numbers, retry with --mode 2b (--mode sequential), --mode 1b, or --mode 3c (--mode 3)."
        case 4009: return "FFmpeg command was not found."
        case 4010: return "The task was not found."
        case 4011: return "No M3U8 links were found in the content."
        case 4012: return "The URL is invalid."
        case 4013: return "The maximum retry attempts were exceeded."
        case 4014: return "The KEY or IV hex string is invalid."
        case 4015: return "The process execution exceeded the timeout limit. Try increasing the timeout or check system resources."
        case 4016:
            let lower = message.lowercased()
            if lower.contains("codec not currently supported in container")
                || lower.contains("could not write header")
                || lower.contains("video: bmp")
                || lower.contains("video: png")
                || lower.contains("video: gif")
                || lower.contains("video: webp") {
                return "Segments appear to contain disguised image headers or incompatible stream metadata. Retry with --mode 3 (or mode: .smart)."
            }
            return "Check the command arguments and ensure the executable exists and is accessible."
        case 4017: return "Verify the command path and ensure it is executable."
        case 4018: return "Check system resources and permissions."
        case 4019: return "The master playlist does not list any usable variant stream; check the URL."
        case 4020: return "Only AES-128 (and SAMPLE-AES via FFmpeg) with the identity key format can be decrypted; DRM-protected streams are not supported."
        case 4021: return "The key must be 16 bytes (32 hex digits). If the key URL needs cookies or a referer, add them to DIConfiguration.defaultHeaders, or pass the key with --key."
        case 4022: return "Check the key and IV (--key / --iv); a wrong key usually shows up as invalid padding."
        default: return "Verify external tools are installed and retry the operation."
        }
    }
    
    public var userInfo: [String: Any] {
        var info: [String: Any] = ["message": message]
        if let operation = operation { info["operation"] = operation }
        if let underlying = underlyingError { info["underlyingError"] = underlying }
        return info
    }
    
    public var errorDescription: String? {
        return message
    }
    
    public var failureReason: String? {
        return underlyingError?.localizedDescription
    }
    
    // MARK: - Common factory methods
    public static func toolNotFound(_ tool: String) -> ProcessingError {
        ProcessingError(
            code: 4001,
            underlyingError: nil,
            message: "Required tool not found: \(tool)",
            operation: "tool check"
        )
    }
    
    public static func conversionFailed(_ reason: String) -> ProcessingError {
        ProcessingError(
            code: 4002,
            underlyingError: nil,
            message: "Video conversion failed",
            operation: reason
        )
    }

    public static func pipelineModeMismatch(_ details: String) -> ProcessingError {
        ProcessingError(
            code: 4002,
            underlyingError: nil,
            message: details,
            operation: "pipeline validation"
        )
    }
    
    public static func corruptedSource(_ path: String) -> ProcessingError {
        ProcessingError(
            code: 4003,
            underlyingError: nil,
            message: "Source file is corrupted: \(path)",
            operation: "validation"
        )
    }
    
    public static func operationCancelled(_ operation: String) -> ProcessingError {
        ProcessingError(
            code: 4004,
            underlyingError: nil,
            message: "Operation was cancelled",
            operation: operation
        )
    }

    public static func masterPlaylistsNotSupported() -> ProcessingError {
        ProcessingError(
            code: 4005,
            underlyingError: nil,
            message: "Nested master playlists are not supported (a variant points to another master playlist)",
            operation: "download"
        )
    }

    public static func noUsableVariant() -> ProcessingError {
        ProcessingError(
            code: 4019,
            underlyingError: nil,
            message: "Master playlist contains no usable variant stream",
            operation: "variant selection"
        )
    }

    public static func unsupportedEncryption(_ method: String) -> ProcessingError {
        ProcessingError(
            code: 4020,
            underlyingError: nil,
            message: "Unsupported encryption: \(method)",
            operation: "decryption"
        )
    }

    public static func invalidDecryptionKey(_ reason: String) -> ProcessingError {
        ProcessingError(
            code: 4021,
            underlyingError: nil,
            message: "Invalid decryption key: \(reason)",
            operation: "decryption"
        )
    }

    public static func decryptionFailed(_ reason: String) -> ProcessingError {
        ProcessingError(
            code: 4022,
            underlyingError: nil,
            message: "Decryption failed: \(reason)",
            operation: "decryption"
        )
    }

    public static func emptyContent() -> ProcessingError {
        ProcessingError(
            code: 4007,
            underlyingError: nil,
            message: "Downloaded content is empty",
            operation: "download"
        )
    }

    public static func noValidSegments() -> ProcessingError {
        ProcessingError(
            code: 4008,
            underlyingError: nil,
            message: "No valid segments found",
            operation: "segment extraction"
        )
    }

    public static func ffmpegNotFound() -> ProcessingError {
        ProcessingError(
            code: 4009,
            underlyingError: nil,
            message: "FFmpeg command not found",
            operation: "decrypt"
        )
    }

    public static func taskNotFound(_ taskId: String) -> ProcessingError {
        ProcessingError(
            code: 4010,
            underlyingError: nil,
            message: "Task not found: \(taskId)",
            operation: "cancel"
        )
    }
    
    public static func noM3U8LinksFound(_ url: String) -> ProcessingError {
        ProcessingError(
            code: 4011,
            underlyingError: nil,
            message: "No M3U8 links found in: \(url)",
            operation: "extraction"
        )
    }
    
    public static func invalidURL(_ url: String) -> ProcessingError {
        ProcessingError(
            code: 4012,
            underlyingError: nil,
            message: "Invalid URL: \(url)",
            operation: "validation"
        )
    }
    
    public static func maxRetriesExceeded() -> ProcessingError {
        ProcessingError(
            code: 4013,
            underlyingError: nil,
            message: "Maximum retry attempts exceeded",
            operation: "extraction"
        )
    }

    public static func invalidHexString(_ hexString: String) -> ProcessingError {
        ProcessingError(
            code: 4014,
            underlyingError: nil,
            message: "Invalid hex string: \(hexString)",
            operation: "hex string validation"
        )
    }

    public static func timeout(duration: TimeInterval) -> ProcessingError {
        ProcessingError(
            code: 4015,
            underlyingError: nil,
            message: "Process execution timed out after \(duration) seconds",
            operation: "process execution"
        )
    }

    public static func commandFailed(
        command: String,
        exitCode: Int32,
        output: String,
        error: String
    ) -> ProcessingError {
        // Keep the tail: tools like FFmpeg print the actual failure reason last,
        // and verbose stderr can be very large.
        let maxLength = 4000
        let trimmed = error.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = trimmed.count > maxLength ? "…" + trimmed.suffix(maxLength) : trimmed
        return ProcessingError(
            code: 4016,
            underlyingError: nil,
            message: "Command '\(command)' failed with exit code \(exitCode): \(details.isEmpty ? "No error output" : details)",
            operation: "command execution"
        )
    }

    public static func invalidCommand(command: String, reason: String) -> ProcessingError {
        ProcessingError(
            code: 4017,
            underlyingError: nil,
            message: "Invalid command '\(command)': \(reason)",
            operation: "command validation"
        )
    }

    public static func platformError(underlying: Error, context: String) -> ProcessingError {
        ProcessingError(
            code: 4018,
            underlyingError: underlying,
            message: "Platform error in \(context): \(underlying.localizedDescription)",
            operation: context
        )
    }

    /// Creates a ProcessingError from a command execution result
    public static func fromCommandResult(
        _ result: ProcessResult,
        command: String
    ) -> ProcessingError {
        return commandFailed(
            command: command,
            exitCode: result.exitCode,
            output: result.outputString,
            error: result.errorString
        )
    }

    public init(code: Int, underlyingError: Error?, message: String, operation: String?) {
        self.code = code
        self.underlyingError = underlyingError
        self.message = message
        self.operation = operation
    }
}

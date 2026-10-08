//
//  DefaultCommandExecutor.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/7/13.
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Default Command Executor

/// Default implementation of command execution for external tools
/// 
/// This executor provides a robust implementation for running external commands
/// like FFmpeg. It delegates platform-specific execution to ProcessExecutorProtocol.
/// 
/// ## Features
/// - Platform-abstracted command execution
/// - Automatic platform selection (Darwin/Linux)
/// - Working directory support
/// - Comprehensive error reporting
/// 
/// ## Usage Example
/// ```swift
/// let executor = DefaultCommandExecutor()
/// 
/// // Execute FFmpeg command
/// let output = try await executor.execute(
///     command: "/usr/local/bin/ffmpeg",
///     arguments: ["-i", "input.mp4", "-c", "copy", "output.mp4"],
///     workingDirectory: "/path/to/working/dir"
/// )
/// ```
public struct DefaultCommandExecutor: CommandExecutorProtocol {
  /// Platform-specific process executor
  private let processExecutor: ProcessExecutorProtocol
  
  /// Maximum run time per command; the process is terminated when exceeded (`nil` = no limit)
  private let timeout: TimeInterval?
  
  /// Initializes a new command executor
  /// - Parameters:
  ///   - processExecutor: Platform-specific executor (auto-selected if nil)
  ///   - timeout: Maximum run time per command in seconds; `nil` disables the limit
  public init(processExecutor: ProcessExecutorProtocol? = nil, timeout: TimeInterval? = nil) {
    if let executor = processExecutor {
      self.processExecutor = executor
    } else {
      // Auto-select based on platform using typealias
      self.processExecutor = DefaultProcessExecutor()
    }
    self.timeout = timeout
  }
  
  /// Executes a shell command with arguments
  /// 
  /// This method delegates to the platform-specific process executor.
  /// 
  /// - Parameters:
  ///   - command: The full path to the executable
  ///   - arguments: Array of command-line arguments
  ///   - workingDirectory: Optional working directory for the command
  /// 
  /// - Returns: The command output as a string
  /// 
  /// - Throws: 
  ///   - `ProcessingError.commandFailed` if the process fails with non-zero exit code
  ///   - `ProcessingError.platformError` for other platform-specific errors
  /// 
  /// ## Usage Example
  /// ```swift
  /// let output = try await executor.execute(
  ///     command: "/usr/local/bin/ffmpeg",
  ///     arguments: ["-version"],
  ///     workingDirectory: nil
  /// )
  /// print("FFmpeg version: \(output)")
  /// ```
  public func execute(command: String, arguments: [String], workingDirectory: String?) async throws -> String {
    do {
      let result = try await processExecutor.execute(
        executable: command,
        arguments: arguments,
        input: nil,
        timeout: timeout,
        workingDirectory: workingDirectory
      )
      
      guard result.isSuccess else {
        throw ProcessingError.fromCommandResult(result, command: command)
      }
      
      return result.outputString
      
    } catch let error as ProcessingError {
      // Re-throw ProcessingError as-is
      throw error
    } catch is CancellationError {
      // Cancellation must stay recognizable for callers
      throw CancellationError()
    } catch {
      // Wrap other errors
      throw ProcessingError.platformError(
        underlying: error,
        context: "command execution"
      )
    }
  }
  
  /// Executes a shell command with arguments and returns detailed execution result
  /// 
  /// This method executes an external command and returns both stdout and stderr
  /// along with the exit code in a `CommandExecutionResult`.
  /// 
  /// - Parameters:
  ///   - command: The command to execute (full path)
  ///   - arguments: Array of command-line arguments
  ///   - workingDirectory: Optional working directory for the command
  /// 
  /// - Returns: A `CommandExecutionResult` containing stdout, stderr, and exit code
  /// 
  /// - Throws: `ProcessingError` if the command fails to execute
  public func executeWithResult(command: String, arguments: [String], workingDirectory: String?) async throws -> CommandExecutionResult {
    do {
      let result = try await processExecutor.execute(
        executable: command,
        arguments: arguments,
        input: nil,
        timeout: timeout,
        workingDirectory: workingDirectory
      )
      
      return CommandExecutionResult(
        stdout: result.outputString,
        stderr: result.errorString,
        exitCode: result.exitCode
      )
      
    } catch let error as ProcessingError {
      // Re-throw ProcessingError as-is
      throw error
    } catch is CancellationError {
      // Cancellation must stay recognizable for callers
      throw CancellationError()
    } catch {
      // Wrap other errors
      throw ProcessingError.platformError(
        underlying: error,
        context: "command execution"
      )
    }
  }
}


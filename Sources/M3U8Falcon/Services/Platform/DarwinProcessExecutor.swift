//
//  DarwinProcessExecutor.swift
//  M3U8Falcon
//
//  Created by tree_fly on 2025/11/14.
//

#if canImport(Darwin)
import Foundation

/// Darwin-specific process executor using readabilityHandler
final class DarwinProcessExecutor: ProcessExecutorProtocol, @unchecked Sendable {
    
    func execute(
        executable: String,
        arguments: [String],
        input: Data?,
        timeout: TimeInterval?,
        workingDirectory: String?
    ) async throws -> ProcessResult {
        try Task.checkCancellation()
        let terminable = TerminableProcess()
        
        return try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            let inputPipe = Pipe()
            
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = outputPipe
            process.standardError = errorPipe
            process.standardInput = inputPipe
            
            // Set working directory if provided
            if let workingDir = workingDirectory {
                process.currentDirectoryURL = URL(fileURLWithPath: workingDir)
            }
            
            // Thread-safe data accumulators
            let outputData = ThreadSafeData()
            let errorData = ThreadSafeData()
            let hasResumed = ThreadSafeFlag()
            
            @Sendable func safeResume(_ result: Result<ProcessResult, Error>) {
                guard !hasResumed.getAndSet(true) else { return }
                continuation.resume(with: result)
            }
            
            // Set up output handlers using readabilityHandler
            outputPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty {
                    outputData.append(data)
                }
            }
            
            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if !data.isEmpty {
                    errorData.append(data)
                }
            }
            
            // Termination handler
            process.terminationHandler = { process in
                // Clean up handlers
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                
                // Read any remaining data
                let remainingOutput = outputPipe.fileHandleForReading.readDataToEndOfFile()
                let remainingError = errorPipe.fileHandleForReading.readDataToEndOfFile()
                
                outputData.append(remainingOutput)
                errorData.append(remainingError)
                
                // Stopped by us (cancellation/timeout): report that, not the signal status
                if let stopError = terminable.stopError {
                    safeResume(.failure(stopError))
                    return
                }
                
                let result = ProcessResult(
                    exitCode: process.terminationStatus,
                    output: outputData.get(),
                    error: errorData.get()
                )
                
                safeResume(.success(result))
            }
            
            // Set up timeout if specified
            var timeoutWorkItem: DispatchWorkItem?
            if let timeout = timeout {
                let workItem = DispatchWorkItem {
                    terminable.stop(.timedOut(timeout))
                }
                timeoutWorkItem = workItem
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: workItem)
            }
            
            do {
                try process.run()
                terminable.attach(process)
                
                // Write input if provided
                if let input = input {
                    try? inputPipe.fileHandleForWriting.write(contentsOf: input)
                }
                try? inputPipe.fileHandleForWriting.close()
                
            } catch {
                timeoutWorkItem?.cancel()
                safeResume(.failure(error))
            }
          }
        } onCancel: {
            terminable.stop(.cancelled)
        }
    }
}

#endif


//
//  ProcessLifecycleTests.swift
//  M3U8FalconTests
//
//  Real-process tests for timeout and cancellation handling of external
//  commands (FFmpeg in production). Uses /bin/sleep and /bin/sh, which exist
//  on both macOS and Linux.
//

import Foundation
@testable import M3U8Falcon
import Testing

private func elapsed(since start: Date) -> TimeInterval {
    Date().timeIntervalSince(start)
}

private func isAlive(_ pid: Int32) -> Bool {
    kill(pid, 0) == 0
}

/// Starts `/bin/sh -c script` where the script first writes its PID to `pidFile`.
private func shellWritingPID(_ body: String, pidFile: URL) -> [String] {
    ["-c", "echo $$ > '\(pidFile.path)'; \(body)"]
}

private func readPID(_ file: URL) throws -> Int32 {
    let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    return try #require(Int32(text))
}

@Suite("Process lifecycle", .serialized)
struct ProcessLifecycleTests {
    let executor = DefaultProcessExecutor()

    @Test("Normal command output is captured")
    func normalRun() async throws {
        let result = try await executor.execute(
            executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2"],
            input: nil, timeout: 10, workingDirectory: nil)
        #expect(result.exitCode == 0)
        #expect(result.outputString == "out\n")
        #expect(result.errorString == "err\n")
    }

    @Test("Timeout terminates the process and reports a timeout error")
    func timeoutKillsProcess() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let start = Date()
        do {
            _ = try await executor.execute(
                executable: "/bin/sh", arguments: shellWritingPID("exec sleep 30", pidFile: pidFile),
                input: nil, timeout: 0.5, workingDirectory: nil)
            Issue.record("expected timeout")
        } catch let error as ProcessingError {
            #expect(error.code == 4015)
        }
        // 0.5s timeout + prompt SIGTERM handling; staying well below the 2s SIGKILL
        // grace period proves SIGTERM reached the child (it must not inherit a mask
        // that blocks SIGTERM from the spawning thread).
        #expect(elapsed(since: start) < 1.5)
        #expect(!isAlive(try readPID(pidFile)), "process must be gone after timeout")
    }

    @Test("A process ignoring SIGTERM is killed after the grace period")
    func sigtermIgnored() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let start = Date()
        await #expect(throws: ProcessingError.self) {
            // SIG_IGN survives exec, so `sleep` itself ignores SIGTERM
            _ = try await executor.execute(
                executable: "/bin/sh",
                arguments: shellWritingPID("trap '' TERM; exec sleep 30", pidFile: pidFile),
                input: nil, timeout: 0.3, workingDirectory: nil)
        }
        #expect(elapsed(since: start) < 8, "SIGKILL escalation must not wait for the process")
        #expect(!isAlive(try readPID(pidFile)))
    }

    @Test("Cancelling the task terminates the process and throws CancellationError")
    func cancellationKillsProcess() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let executor = self.executor
        let task = Task {
            try await executor.execute(
                executable: "/bin/sh", arguments: shellWritingPID("exec sleep 30", pidFile: pidFile),
                input: nil, timeout: nil, workingDirectory: nil)
        }
        // wait until the process has started
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let start = Date()
        task.cancel()
        let result = await task.result
        #expect(elapsed(since: start) < 1.5, "SIGTERM must stop the child without waiting for SIGKILL")
        guard case .failure(let error) = result else {
            Issue.record("expected cancellation, got success")
            return
        }
        #expect(error is CancellationError, "got \(error)")
        #expect(!isAlive(try readPID(pidFile)))
    }

    @Test("An already-cancelled task does not launch the process")
    func alreadyCancelled() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let executor = self.executor
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await executor.execute(
                executable: "/bin/sh", arguments: ["-c", "touch '\(marker.path)'"],
                input: nil, timeout: nil, workingDirectory: nil)
        }
        let result = await task.result
        guard case .failure(let error) = result else {
            Issue.record("expected cancellation")
            return
        }
        #expect(error is CancellationError)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("Command executor applies its timeout")
    func commandExecutorTimeout() async throws {
        let commandExecutor = DefaultCommandExecutor(timeout: 0.5)
        do {
            _ = try await commandExecutor.executeWithResult(
                command: "/bin/sleep", arguments: ["30"], workingDirectory: nil)
            Issue.record("expected timeout")
        } catch let error as ProcessingError {
            #expect(error.code == 4015)
        }
    }

    @Test("Command executor keeps CancellationError recognizable")
    func commandExecutorCancellation() async throws {
        let task = Task {
            try await DefaultCommandExecutor().executeWithResult(
                command: "/bin/sleep", arguments: ["30"], workingDirectory: nil)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        let result = await task.result
        guard case .failure(let error) = result else {
            Issue.record("expected cancellation")
            return
        }
        #expect(error is CancellationError, "got \(error)")
    }

    @Test("DI wires the configured process timeout")
    func diTimeout() async throws {
        let container = DependencyContainer()
        container.configure(with: DIConfiguration(logLevel: .none, processTimeout: 0.5))
        let commandExecutor = try container.resolve(CommandExecutorProtocol.self)
        await #expect(throws: ProcessingError.self) {
            _ = try await commandExecutor.executeWithResult(
                command: "/bin/sleep", arguments: ["30"], workingDirectory: nil)
        }
        #expect(DIConfiguration().processTimeout == 3600)
        #expect(DIConfiguration(processTimeout: nil).processTimeout == nil)
    }
}

//
//  ProcessExecutorConcurrencyHelpers.swift
//  M3U8Falcon
//
//  Shared thread-safe utilities for process executors.
//

import Foundation

/// Thread-safe data accumulator shared by process executors
final class ThreadSafeData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    
    func append(_ newData: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(newData)
    }
    
    func get() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

/// Thread-safe boolean flag utility shared by process executors
final class ThreadSafeFlag: @unchecked Sendable {
    private var value: Bool
    private let lock = NSLock()
    
    init(initialValue: Bool = false) {
        self.value = initialValue
    }
    
    func set(_ newValue: Bool) {
        lock.lock()
        defer { lock.unlock() }
        value = newValue
    }
    
    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    
    /// Atomically gets the current value and sets a new value
    func getAndSet(_ newValue: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let oldValue = value
        value = newValue
        return oldValue
    }
}



/// Owns a running `Process` so it can be stopped from timeout handlers and
/// task-cancellation handlers (which run on arbitrary threads).
///
/// Stopping sends SIGTERM first and escalates to SIGKILL if the process is
/// still alive after `gracePeriod`, so a child that ignores SIGTERM cannot
/// keep a cancelled or timed-out task alive. The first stop reason wins and is
/// used by the executor to report `CancellationError` or a timeout error
/// instead of the raw signal exit status.
final class TerminableProcess: @unchecked Sendable {
    enum StopReason: Sendable {
        case cancelled
        case timedOut(TimeInterval)
    }

    private let lock = NSLock()
    private var process: Process?
    private var reason: StopReason?
    private let gracePeriod: TimeInterval

    init(gracePeriod: TimeInterval = 2) {
        self.gracePeriod = gracePeriod
    }

    /// Why the process was stopped, if it was.
    var stopReason: StopReason? {
        lock.lock()
        defer { lock.unlock() }
        return reason
    }

    /// The error to report for a stopped process, if it was stopped by us.
    var stopError: Error? {
        switch stopReason {
        case .cancelled: return CancellationError()
        case .timedOut(let duration): return ProcessingError.timeout(duration: duration)
        case nil: return nil
        }
    }

    /// Registers the launched process. If a stop was requested before launch
    /// completed (e.g. the task was already cancelled), it is stopped immediately.
    func attach(_ process: Process) {
        lock.lock()
        self.process = process
        let alreadyStopped = reason != nil
        lock.unlock()
        if alreadyStopped {
            terminate(process)
        }
    }

    /// Requests the process to stop (idempotent, safe to call before launch).
    func stop(_ stopReason: StopReason) {
        lock.lock()
        if reason == nil { reason = stopReason }
        let current = process
        lock.unlock()
        if let current {
            terminate(current)
        }
    }

    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate() // SIGTERM
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + gracePeriod) {
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }
}

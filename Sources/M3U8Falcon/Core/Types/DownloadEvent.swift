//
//  DownloadEvent.swift
//  M3U8Falcon
//
//  Events reported while a download task runs. The library never prints;
//  callers (such as the CLI) decide how to present these events.
//

import Foundation

/// Something noteworthy that happened while a download task was running.
///
/// Pass a handler via `M3U8Falcon.download(..., onEvent:)` or
/// `TaskRequest(eventHandler:)` to receive these events. Handlers are called
/// synchronously from the task's execution context, so they should return
/// quickly (e.g. update UI state or print a line) and must not block.
public enum DownloadEvent: Sendable {
    /// A variant stream was chosen from a master playlist.
    case variantSelected(VariantSelection)
    /// One more segment finished downloading. `totalBytes` and
    /// `estimatedTimeRemaining` are extrapolated from the segments completed so far.
    case progress(DownloadProgress)
    /// All segments are downloaded; combining (and decrypting) has started.
    case combining
    /// The output file has been written.
    case completed(DownloadSummary)
    /// A non-fatal problem the user should know about.
    case warning(String)
}

/// Details about the variant picked from a master playlist.
public struct VariantSelection: Sendable, Equatable {
    /// Human-readable description, e.g. `1920x1080 @ 5.00 Mbps`
    public let summary: String
    /// Declared `BANDWIDTH` in bits per second
    public let bandwidth: Int
    /// Declared `RESOLUTION` (e.g. `1920x1080`), if any
    public let resolution: String?
    /// The quality preference that led to this choice
    public let quality: DownloadQuality
    /// Number of variants offered by the master playlist
    public let availableVariants: Int

    public init(summary: String, bandwidth: Int, resolution: String?, quality: DownloadQuality, availableVariants: Int) {
        self.summary = summary
        self.bandwidth = bandwidth
        self.resolution = resolution
        self.quality = quality
        self.availableVariants = availableVariants
    }
}

/// Result of a completed download.
public struct DownloadSummary: Sendable, Equatable {
    /// Where the video was saved
    public let outputURL: URL
    /// `true` when the requested name was taken and a suffix (`_1`, `_2`, ...) was added
    public let renamedBecauseExisting: Bool
    /// Total bytes of all downloaded segments
    public let totalBytes: Int64
    /// Number of segments
    public let segmentCount: Int
    /// Time spent fetching the playlist(s) and segments
    public let downloadDuration: TimeInterval
    /// Time spent combining/decrypting segments
    public let combineDuration: TimeInterval
    /// Retained temporary working directory when `keepTempFiles` (`--keep-temp`) is enabled; `nil` when cleaned up
    public let tempDirectoryURL: URL?
    /// End-to-end duration
    public var totalDuration: TimeInterval { downloadDuration + combineDuration }

    public init(
        outputURL: URL,
        renamedBecauseExisting: Bool,
        totalBytes: Int64,
        segmentCount: Int,
        downloadDuration: TimeInterval,
        combineDuration: TimeInterval,
        tempDirectoryURL: URL? = nil
    ) {
        self.outputURL = outputURL
        self.renamedBecauseExisting = renamedBecauseExisting
        self.totalBytes = totalBytes
        self.segmentCount = segmentCount
        self.downloadDuration = downloadDuration
        self.combineDuration = combineDuration
        self.tempDirectoryURL = tempDirectoryURL
    }
}

/// Receives `DownloadEvent`s.
public typealias DownloadEventHandler = @Sendable (DownloadEvent) -> Void
